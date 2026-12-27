// SPDX-License-Identifier: BSD-2-Clause
//
// M18: a driver for AMD's RDNA2 cards, for a real machine: QEMU has none.
//   Step 1, finding it: the card's place on the PCI bus, its registers, the size of
//   its memory, and the table in which it describes itself (discovery.zig).
//
// Step 1 writes nothing to the card, not even to size its BARs, but for one thing: if the
// table, at the end of the card's memory, is not seen through BAR 0, it writes to two registers
// which word it wants to read (card.zig), and says so before. The registers are mapped
// for reading until then.
//
// Without a card it says so and is done. Marker ZEL4-AMDGPU-OK, and
// ZEL4-AMDGPU-CARD-OK if there was one. The last lines sum up, for a photo of the screen;
// tools/amd-parts prints the list and its digest as Linux has them. Built with `paged` it
// waits after each page of output; with `pretend` it takes QEMU's shared memory device for
// a card, so that all but the card itself is tried there.

const std = @import("std");
const sel4 = @import("sel4");
const cast = sel4.cast;
const rt = @import("rt");
const mem = @import("mem");
const acpi = @import("acpi");
const pci = @import("pci");
const card = @import("card.zig");
const discovery = @import("discovery.zig");
const pretend = @import("pretend.zig");
const state = @import("state.zig");
const options = @import("options");
const caps = sel4.caps;
const t = sel4.types;
const Word = caps.Word;

pub const panic = rt.panic;

comptime {
    _ = rt;
}

const page_lines = 30;
var lines: usize = 0;
/// Ticks of the time stamp counter in a second.
var second: u64 = 0;

fn print(comptime fmt: []const u8, args: anytype) void {
    rt.print(fmt, args);
    if (!options.paged) return;
    lines += comptime std.mem.count(u8, fmt, "\n");
    if (lines < page_lines) return;
    lines = 0;
    rt.print("---- more in 15 seconds ----\n", .{});
    pause(15 * second);
}

fn pause(ticks: u64) void {
    const start = rdtsc();
    while (rdtsc() - start < ticks) asm volatile ("pause");
}

fn rdtsc() u64 {
    var hi: u32 = undefined;
    const lo = asm volatile ("rdtsc"
        : [lo] "={eax}" (-> u32),
          [hi] "={edx}" (hi),
    );
    return @as(u64, hi) << 32 | lo;
}

var failures: u32 = 0;

fn fail(comptime fmt: []const u8, args: anytype) void {
    print("  FAIL: " ++ fmt ++ "\n", args);
    failures += 1;
}

var slot_bits: [62]u64 = undefined;
var entries: [64]mem.Objects.Entry = undefined;
var pieces: [1024]mem.Device.Pieces.Piece = undefined;

fn extra(bi: *const t.seL4_BootInfo, id: Word) ?[]const u8 {
    const base: [*]const u8 = @ptrFromInt(@intFromPtr(bi) + t.seL4_BootInfoFrameSize);
    var at: usize = 0;
    while (at < bi.extraLen) {
        const h: *align(1) const t.seL4_BootInfoHeader = @ptrCast(base + at);
        if (h.id == id) return base[at + @sizeOf(t.seL4_BootInfoHeader) .. at + h.len];
        at += h.len;
    }
    return null;
}

const AcpiMapper = struct {
    dev: *mem.Device,
    pub const Error = mem.Device.Error;
    pub fn map(m: AcpiMapper, paddr: u64, len: u64) mem.Device.Error![]const u8 {
        const p = try m.dev.map(paddr, len, t.seL4_CanRead, t.seL4_X86_WriteBack);
        return @volatileCast(p[0..len]);
    }
};

/// Configuration space, for reading: nothing here writes to it.
const PciMapper = struct {
    dev: *mem.Device,
    pub const Error = mem.Device.Error;
    pub fn map(m: PciMapper, paddr: u64, len: u64) mem.Device.Error![*]volatile u8 {
        return m.dev.map(paddr, len, t.seL4_CanRead, t.seL4_X86_Uncacheable);
    }
};
const Ecam = pci.Ecam(PciMapper);
const Bus = pci.Bus(Ecam);

const amd = 0x1002;

/// The cards it is written for, by device number.
fn cardName(device: u16) ?[]const u8 {
    return switch (device) {
        0x743f => "Navi 24",
        0x73df => "Navi 22",
        else => null,
    };
}

/// The card's registers and memory, for card.zig.
const Io = struct {
    dev: *mem.Device,
    registers_at: u64,
    registers: [*]const volatile u32,
    /// Mapped when the first is written.
    writable: ?[*]volatile u32 = null,
    memory_at: u64,
    /// Of BAR 0; 0 if that is not known.
    memory_len: u64,
    not_mapped: ?mem.Device.Error = null,

    fn init(dev: *mem.Device, config: *Ecam, f: pci.Function) !Io {
        var header: [64]u8 = undefined;
        for (0..16) |i| std.mem.writeInt(u32, header[4 * i ..][0..4], try config.read(u32, f.address, @intCast(4 * i)), .little);
        for (0..2) |i| {
            for (0..8) |j| print(" {x:0>8}", .{std.mem.readInt(u32, header[32 * i + 4 * j ..][0..4], .little)});
            print("\n", .{});
        }
        const place: card.Place = try .of(&header);
        return mapped(dev, place.registers, place.memory, try Bus.resizableSize(config, f, 0) orelse 0);
    }

    fn mapped(dev: *mem.Device, registers_at: u64, memory_at: u64, memory_len: u64) !Io {
        return .{
            .dev = dev,
            .registers_at = registers_at,
            .registers = @ptrCast(@alignCast(try dev.map(registers_at, card.register.len, t.seL4_CanRead, t.seL4_X86_Uncacheable))),
            .memory_at = memory_at,
            .memory_len = memory_len,
        };
    }

    /// Not a card: QEMU's shared memory device, whose BAR 2 is a file that
    /// tools/amd-parts wrote, first the registers, then the memory.
    fn pretended(dev: *mem.Device, config: *Ecam, f: pci.Function) !Io {
        const low = try config.read(u32, f.address, pci.reg.bar0 + 4 * 2);
        const high = try config.read(u32, f.address, pci.reg.bar0 + 4 * 3);
        const base = @as(u64, high) << 32 | (low & ~@as(u32, 0xf));
        // The index registers are only memory there, so nothing is found by them.
        return mapped(dev, base, base + pretend.memory_at, if (options.pretend == .direct) pretend.memory_len else 1 << 20);
    }

    pub fn read(io: *Io, register: u32) u32 {
        return io.registers[register];
    }

    pub fn write(io: *Io, register: u32, v: u32) !void {
        if (io.writable == null) {
            print("writing to the card: which word of its memory to read\n", .{});
            // The first page has all that step 1 writes to.
            io.writable = @ptrCast(@alignCast(try io.dev.map(io.registers_at, 4096, t.seL4_AllRights, t.seL4_X86_Uncacheable)));
        }
        if (1024 <= register) return error.NotForWriting;
        io.writable.?[register] = v;
    }

    pub fn memory(io: *Io, at: u64, len: usize) ?[*]const volatile u32 {
        if (io.memory_len < len or io.memory_len - len < at) return null;
        const p = io.dev.map(io.memory_at + at, len, t.seL4_CanRead, t.seL4_X86_Uncacheable) catch |e| {
            io.not_mapped = e;
            return null;
        };
        return @ptrCast(@alignCast(p));
    }

    pub fn wait(_: *Io) void {
        pause(second / 1000);
    }
};

var table_room: [discovery.max_len]u8 align(4) = undefined;

/// Find out what the card is, and print it.
fn identify(card_io: Io) !void {
    var io = card_io;
    print("registers at 0x{x}, memory at 0x{x}, BAR 0 of ", .{ io.registers_at, io.memory_at });
    if (io.memory_len == 0) print("unknown size\n", .{}) else print("{d} MiB\n", .{io.memory_len >> 20});
    const state_of: card.State = .read(&io);
    print("ready 0x{x} after {d} ms, memory {d} MiB, scratch 0x{x} 0x{x} 0x{x}\n", .{ state_of.ready, state_of.waited, state_of.memory_size, state_of.scratch[0], state_of.scratch[1], state_of.scratch[2] });
    if (state_of.ready & 1 << 31 == 0) print("its firmware is not done; going on\n", .{});
    const found = try card.readTable(&io, state_of, &table_room);
    if (io.not_mapped) |e| print("BAR 0 can't be mapped: error.{s}\n", .{@errorName(e)});
    var room: [128]discovery.Part = undefined;
    const parts = discovery.parse(found.bytes, &room) catch |e| {
        // What is there instead, for the photo.
        for (0..4) |i| {
            for (0..8) |j| print(" {x:0>8}", .{std.mem.readInt(u32, found.bytes[32 * i + 4 * j ..][0..4], .little)});
            print("\n", .{});
        }
        return e;
    };
    for (parts) |p| {
        var buf: [4096]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try p.write(&w);
        // One line; the count is of those in the format.
        print("{s}\n", .{std.mem.trimEnd(u8, w.buffered(), "\n")});
    }
    for (parts) |p| if (p.harvested) print("marked as not there: {d} {d}\n", .{ p.id, p.instance });
    print("memory: {d} MiB, BAR 0: {d} MiB\n", .{ state_of.memory_size, io.memory_len >> 20 });
    print("the table: at 0x{x}, {s} place, read {s}\n", .{
        found.at,
        if (found.usual) "the usual" else "another",
        if (found.direct) "through BAR 0" else "by the index registers",
    });
    const gc = discovery.find(parts, discovery.gc) orelse return error.NoGraphics;
    print("graphics {d}.{d}.{d}; {d} parts, digest 0x{x:0>8}\n", .{ gc.version[0], gc.version[1], gc.version[2], parts.len, discovery.digest(parts) });
    if (gc.version[0] != 10 or gc.version[1] != 3) return error.NotRdna2;
    return look(&io, parts, @as(u64, state_of.memory_size) << 20);
}

/// The screen that the boot loader handed over, if there is one.
var handed: ?state.Handed = null;

/// Step 3: what state the card is in. Every value is printed before anything is made of it.
fn look(io: *Io, parts: []const discovery.Part, size: u64) !void {
    const s: state.State = try .read(io, parts);
    // Five to a line.
    const names = comptime std.enums.values(state.Name);
    for (names, 0..) |n, i| {
        rt.print(" {s} {x:0>8}", .{ @tagName(n), s.values.get(n) });
        if (i % 5 == 4 or i + 1 == names.len) print("\n", .{});
    }
    print("security processor, after {d} ms: {s}\n", .{ s.waited, switch (s.psp()) {
        .waits => "its boot loader waits",
        .runs => "its system runs already",
        .silent => "neither its boot loader nor its system answers",
    } });
    const m = try s.memory(size);
    print("the memory is at 0x{x} to 0x{x} in the card's addresses\n", .{ m.base, m.end });
    const screen = try s.screen(m, size);
    if (screen) |x| print("the screen shows {d}x{d} from 0x{x} on in it (fetched by {d})\n", .{ x.width, x.height, x.at, x.from }) else print("the screen shows no picture from it\n", .{});
    const h = handed orelse {
        print("the boot loader handed over no screen\n", .{});
        return;
    };
    print("the boot loader handed over {d}x{d}, {d} bytes a line, at 0x{x}\n", .{ h.width, h.height, h.pitch, h.address });
    // Without the size of BAR 0: no more than the memory.
    const at = h.in(io.memory_at, if (io.memory_len == 0) size else io.memory_len) orelse {
        print("that is not in this card's BAR 0\n", .{});
        return;
    };
    try state.shows(screen, at);
    print("that is the same place\n", .{});
}

fn run(bi: *const t.seL4_BootInfo) !usize {
    var slots: mem.Slots = .init(0x1000, &slot_bits);
    var objects: mem.Objects = .{ .cnode = .from(t.seL4_CapInitThreadCNode), .slots = &slots, .untypeds = &.{} };
    var vspace: mem.VSpace = .{ .root = .from(t.seL4_CapInitThreadVSpace), .objects = &objects };
    var dev: mem.Device = .{
        .vspace = &vspace,
        .pieces = .{ .backend = .{ .objects = &objects }, .list = &pieces },
        .next = 0x6000_0000_0000,
        .end = 0x6001_0000_0000,
    };
    var n: usize = 0;
    for (bi.untypedList[0 .. bi.untyped.end - bi.untyped.start], 0..) |u, i| {
        const cap = bi.untyped.start + i;
        const bits = cast(u6, u.sizeBits);
        if (u.isDevice != 0) {
            try dev.pieces.add(cap, u.paddr, bits);
        } else if (0x1000000 <= u.paddr and n < entries.len) {
            entries[n] = .{ .cap = .from(cap), .ut = .{ .paddr = u.paddr, .size_bits = bits } };
            n += 1;
        }
    }
    objects.untypeds = entries[0..n];

    const tables: acpi.Tables(AcpiMapper) = try .init(.{ .dev = &dev }, extra(bi, t.SEL4_BOOTINFO_HEADER_X86_ACPI_RSDP) orelse return error.NoRsdp);
    const mcfg: acpi.Mcfg = try .parse(try tables.find("MCFG") orelse return error.NoMcfg);
    const window = for (0..mcfg.count()) |i| {
        const e = try mcfg.get(i);
        if (e.segment == 0 and e.first_bus == 0) break e;
    } else return error.NoSegment0;
    var config: Ecam = .{ .mapper = .{ .dev = &dev }, .base = window.base, .first_bus = window.first_bus, .last_bus = window.last_bus };

    var cards: usize = 0;
    var others: usize = 0;
    var walk: Bus.Walk = .init(&config);
    while (true) {
        const f = walk.next() catch |e| {
            fail("a bus: error.{s}", .{@errorName(e)});
            continue;
        } orelse break;
        if (options.pretend != .no and f.vendor == 0x1af4 and f.device == 0x1110) {
            print("instead of a card:\n", .{});
            cards += 1;
            if (Io.pretended(&dev, &config, f)) |io| {
                identify(io) catch |e| fail("error.{s}", .{@errorName(e)});
            } else |e| fail("error.{s}", .{@errorName(e)});
            continue;
        }
        if (f.vendor != amd or f.class >> 16 != 0x03) continue;
        const a = f.address;
        print("{x:0>2}:{x:0>2}.{d} {x:0>4}:{x:0>4} revision {x:0>2}: ", .{ a.bus, a.dev, a.func, f.vendor, f.device, f.revision });
        const name = cardName(f.device) orelse {
            print("not a card for this driver\n", .{});
            others += 1;
            continue;
        };
        print("{s}\n", .{name});
        cards += 1;
        if (Io.init(&dev, &config, f)) |io| {
            identify(io) catch |e| fail("error.{s}", .{@errorName(e)});
        } else |e| fail("error.{s}", .{@errorName(e)});
    }
    print("cards: {d}, others of AMD's: {d}\n", .{ cards, others });
    return cards;
}

pub fn main(bi: *const t.seL4_BootInfo) void {
    const mhz: u64 = if (extra(bi, t.SEL4_BOOTINFO_HEADER_X86_TSC_FREQ)) |b| std.mem.readInt(u32, b[0..4], .little) else 3000;
    second = mhz * 1_000_000;
    print("ZEL4-AMDGPU-BEGIN\n", .{});
    if (extra(bi, t.SEL4_BOOTINFO_HEADER_X86_FRAMEBUFFER)) |b| handed = .of(b);
    const cards = run(bi) catch |e| blk: {
        fail("error.{s}", .{@errorName(e)});
        break :blk 0;
    };
    print("ZEL4-AMDGPU-END failures={d}\n", .{failures});
    if (failures != 0) return;
    if (cards != 0) print("ZEL4-AMDGPU-CARD-OK\n", .{});
    print("ZEL4-AMDGPU-OK\n", .{});
}

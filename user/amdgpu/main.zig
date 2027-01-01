// SPDX-License-Identifier: BSD-2-Clause
//
// M18: a driver for AMD's RDNA2 cards, for a real machine: QEMU has none.
//   Step 1, finding it: the card's place on the PCI bus, its registers, the size of
//   its memory, and the table in which it describes itself (discovery.zig).
//
//   Step 3, what state it is in (state.zig).
//   Step 4, if it is built with `start`: its security processor is started with AMD's firmware
//   (psp.zig, vbios.zig, firmware.zig). The first that writes to the card. Then its copy engine
//   (sdma.zig), and of M19 its page tables (paging.zig), its compute engine (compute.zig), programs of ours on that (program.zig), and
//   work for all of its units and a picture (work.zig).
//
// Steps 1 and 3 write nothing to the card, not even to size its BARs, but for one thing: if the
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
const compute = @import("compute.zig");
const discovery = @import("discovery.zig");
const firmware = @import("firmware.zig");
const pretend = @import("pretend.zig");
const program = @import("program.zig");
const psp = @import("psp.zig");
const paging = @import("paging.zig");
const sdma = @import("sdma.zig");
const state = @import("state.zig");
const vbios = @import("vbios.zig");
const work = @import("work.zig");
const options = @import("options");
const caps = sel4.caps;
const t = sel4.types;
const Word = caps.Word;

pub const panic = rt.panic;
/// Calls go deep here, and have much on the stack; past its end is a fault (user/rt).
pub const rt_stack_size: usize = 1024 * 1024;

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
    /// Mapped when the first is written: the first page, or all of them for step 4.
    writable: ?[*]volatile u32 = null,
    writable_count: u32 = 0,
    card: vbios.Card = .{ .bus = 0, .dev = 0, .func = 0, .vendor = 0, .device = 0 },
    memory_at: u64,
    /// Of BAR 0; 0 if that is not known.
    memory_len: u64,
    not_mapped: ?mem.Device.Error = null,
    /// Where the doorbells are, and once one is rung, the first page of them.
    doorbells_at: u64 = 0,
    doorbells: ?[*]volatile u64 = null,

    fn init(dev: *mem.Device, config: *Ecam, f: pci.Function) !Io {
        var header: [64]u8 = undefined;
        for (0..16) |i| std.mem.writeInt(u32, header[4 * i ..][0..4], try config.read(u32, f.address, @intCast(4 * i)), .little);
        for (0..2) |i| {
            for (0..8) |j| print(" {x:0>8}", .{std.mem.readInt(u32, header[32 * i + 4 * j ..][0..4], .little)});
            print("\n", .{});
        }
        const place: card.Place = try .of(&header);
        var io = try mapped(dev, place.registers, place.memory, try Bus.resizableSize(config, f, 0) orelse 0);
        io.doorbells_at = place.doorbells;
        io.card = .{ .bus = f.address.bus, .dev = f.address.dev, .func = f.address.func, .vendor = f.vendor, .device = f.device };
        return io;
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
        return mapped(dev, base, base + pretend.memory_at, if (options.pretend == .index) 1 << 20 else pretend.memory_len);
    }

    pub fn read(io: *Io, register: u32) u32 {
        return io.registers[register];
    }

    pub fn write(io: *Io, register: u32, v: u32) !void {
        if (io.writable == null) {
            print("writing to the card: which word of its memory to read\n", .{});
            // The first page has all that step 1 writes to.
            try io.open(4096);
        }
        if (io.writable_count <= register) return error.NotForWriting;
        io.writable.?[register] = v;
    }

    /// Make the registers in the first `len` bytes writable.
    fn open(io: *Io, len: u32) !void {
        io.writable = @ptrCast(@alignCast(try io.dev.map(io.registers_at, len, t.seL4_AllRights, t.seL4_X86_Uncacheable)));
        io.writable_count = len / 4;
    }

    /// Tell the card how far a queue is written. Each doorbell has two words, of which `bell` is the first.
    pub fn ring(io: *Io, bell: u32, v: u64) !void {
        const all = io.doorbells orelse all: {
            if (io.doorbells_at == 0) return error.NoDoorbells;
            const p: [*]volatile u64 = @ptrCast(@alignCast(try io.dev.map(io.doorbells_at, 4096, t.seL4_AllRights, t.seL4_X86_Uncacheable)));
            io.doorbells = p;
            break :all p;
        };
        std.debug.assert(bell % 2 == 0 and bell < 1024);
        all[bell / 2] = v;
    }

    /// The card's memory, for reading and writing.
    pub fn area(io: *Io, at: u64, len: usize) ![*]align(4096) volatile u8 {
        if (io.memory_len < len or io.memory_len - len < at) return error.NotInBar0;
        return @alignCast(try io.dev.map(io.memory_at + at, len, t.seL4_AllRights, t.seL4_X86_Uncacheable));
    }

    pub fn say(_: *Io, comptime fmt: []const u8, args: anytype) void {
        print(fmt, args);
    }

    /// Time to read what the screen says, or to photograph it.
    pub fn settle(_: *Io) void {
        if (options.paged) pause(5 * second);
    }

    /// Time to look at the picture.
    pub fn hold(_: *Io) void {
        pause(10 * second);
    }

    pub fn micros(_: *Io) u64 {
        return rdtsc() / (second / 1_000_000);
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
    const size = @as(u64, state_of.memory_size) << 20;
    const m = try look(&io, parts, size);
    if (options.start) return startIt(&io, parts, m, size);
}

/// The screen that the boot loader handed over, if there is one.
var handed: ?state.Handed = null;

/// Step 3: what state the card is in. Every value is printed before anything is made of it.
fn look(io: *Io, parts: []const discovery.Part, size: u64) !state.Memory {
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
        return m;
    };
    print("the boot loader handed over {d}x{d}, {d} bytes a line, at 0x{x}\n", .{ h.width, h.height, h.pitch, h.address });
    // Without the size of BAR 0: no more than the memory.
    const at = h.in(io.memory_at, if (io.memory_len == 0) size else io.memory_len) orelse {
        print("that is not in this card's BAR 0\n", .{});
        return m;
    };
    try state.shows(screen, at);
    print("that is the same place\n", .{});
    return m;
}

/// The ACPI table with the card's BIOS, if there is one.
var vfct: ?[]const u8 = null;

/// Not on the stack, which it would fill.
var notes_room: [vbios.notes_len]u8 align(4) = undefined;

/// Steps 4 and 5. All that can be found out without writing to the card comes first.
fn startIt(io: *Io, parts: []const discovery.Part, m: state.Memory, size: u64) !void {
    // The firmware is for one kind of card. Linux too chooses it by this part's version.
    const mp0 = discovery.find(parts, state.mp0) orelse return error.NoSecurityProcessor;
    if (!std.mem.eql(u8, &mp0.version, &.{ 11, 0, 13 })) return error.NoFirmwareForIt;
    const numbers = try psp.numbers(parts);
    const copy_numbers = try sdma.numbers(parts);
    const paging_numbers = try paging.numbers(parts);
    const compute_numbers = try compute.numbers(parts);
    const program_numbers = try program.numbers(parts);
    const programs = [_]program.Program{ try .parse(@embedFile("first_program"), "first"), try .parse(@embedFile("numbers_program"), "numbers") };
    const work_programs = [_]program.Program{ try .parse(@embedFile("mix_program"), "mix"), try .parse(@embedFile("picture_program"), "picture") };
    var room: [firmware.max_pieces]firmware.Piece = undefined;
    var engines: [psp.engines.len][]const u8 = undefined;
    const handover: psp.Pieces = if (options.pretend == .no) found: {
        const f = try firmware.parse(.sos, @embedFile("sos"), &room);
        print("AMD's firmware, version 0x{x}\n", .{f.version});
        var others: [firmware.max_pieces]firmware.Piece = undefined;
        inline for (psp.engines, &engines) |e, *bytes| {
            const g = try firmware.parse(e.file, @embedFile(@tagName(e.file)), &others);
            bytes.* = g.find(e.name) orelse return error.Missing;
        }
        const power = try firmware.parse(.smc, @embedFile("smc"), &others);
        print("for its power controller, version 0x{x}\n", .{power.version});
        break :found .{
            .kdb = f.find(.kdb) orelse return error.Missing,
            .spl = f.find(.spl) orelse return error.Missing,
            .sys = f.find(.sys) orelse return error.Missing,
            .sos = f.find(.sos) orelse return error.Missing,
            .toc = f.find(.toc) orelse return error.Missing,
            .smc = power.find(.smc) orelse return error.Missing,
            .engines = &engines,
        };
    } else .{ .kdb = "none", .spl = "of", .sys = "it", .sos = "is", .toc = "AMD's", .smc = "", .engines = &.{} };
    var needs: vbios.Needs = if (options.pretend == .no)
        try vbios.needs(try vbios.find(vfct orelse return error.NoVfct, io.card))
    else
        .{ .training = options.pretend == .train, .reserved = 3 << 20 };
    if (needs.training) {
        const notes = io.memory(size - vbios.notes_from_end, vbios.notes_len) orelse return error.NotInBar0;
        const words: *[notes_room.len / 4]u32 = @ptrCast(&notes_room);
        for (words, 0..) |*w, i| w.* = notes[i];
        print("the card's notes begin {x:0>8} {x:0>8}\n", .{ words[0], words[1] });
        if (try vbios.forbidsTraining(&notes_room)) needs.training = false;
    }
    print("its BIOS keeps {d} KiB; the memory is {s}to be trained\n", .{ needs.reserved >> 10, if (needs.training) "" else "not " });
    // On the card of `weak-agent` the picture does not come back after it (PLAN.md, M18), and the
    // security processor starts without it.
    if (needs.training and options.pretend != .train) {
        print("that is left out: it takes the picture away\n", .{});
        needs.training = false;
    }
    const plan: psp.Plan = try .of(size, needs, psp.Plan.usual_trampled, psp.Plan.usual_tail);
    const saved: []align(32) u8 = if (plan.training == null) &.{} else try ram(io.dev.vspace, plan.trampled);

    try io.open(card.register.len);
    var r: psp.Report = .{};
    const result = psp.start(io, &numbers, plan, m, handover, saved, &r);
    // For the photo, whatever happened.
    print("last: {s}; trained: ", .{r.stage});
    if (r.trained) |ms| print("{d} ms\n", .{ms}) else print("no\n", .{});
    print("pieces taken: {d} of 4; the boot loader said {x:0>8} {x:0>8} {x:0>8} {x:0>8}\n", .{ r.taken, r.said[0], r.said[1], r.said[2], r.said[3] });
    print("alive {x:0>8}, ring {x:0>8}, fence {x}, status {x:0>8}, fault {x:0>8} {x:0>8}\n", .{ r.alive, r.ring, r.fence, r.status, r.fault, r.gc_fault });
    print("commands: {d}; firmware loaded: {d}, with a complaint: {d}\n", .{ r.sent, r.loaded, r.complaints });
    print("the engines: ", .{});
    if (r.engines) |ms| print("have theirs, after {d} ms", .{ms}) else print("don't have theirs", .{});
    print("; busy {x:0>8}, booted {x:0>8}\n", .{ r.busy, r.booted });
    print("before anything else uses the card, switch the machine off: a restart may not reset it\n", .{});
    if (r.wants != 0) {
        print("the security processor runs, and wants 0x{x} bytes\n", .{r.wants});
        print("ZEL4-AMDGPU-STARTED-OK\n", .{});
    }
    try result;
    print("ZEL4-AMDGPU-ENGINES-OK\n", .{});
    try copyIt(io, &copy_numbers, &paging_numbers, &compute_numbers, &program_numbers, programs, work_programs, m, plan);
}

/// M18 step 6, and with the engine that it starts M19 step 1. The engines have their firmware; the memory behind what that was handed over in is free.
fn copyIt(io: *Io, numbers: *const sdma.Numbers, paging_numbers: *const paging.Numbers, compute_numbers: *const compute.Numbers, program_numbers: *const program.Numbers, programs: [2]program.Program, work_programs: [2]program.Program, m: state.Memory, plan: psp.Plan) !void {
    const at = plan.work + psp.Plan.work_len;
    if (plan.protected < at + sdma.area_len + paging.area_len + compute.area_len + program.area_len + work.most_len) return error.NoRoom;
    var r: sdma.Report = .{};
    var by_tables: paging.Report = .{};
    const then: paging.Paging(*Io) = .{ .io = io, .n = paging_numbers, .at = at + sdma.area_len, .r = &by_tables, .keep = true };
    const result = sdma.start(io, numbers, m, plan.size, at, &r, then);
    print("last: {s}; the word: ", .{r.stage});
    for ([_]?u32{ r.word, r.copied[0], r.copied[1] }, [_][]const u8{ "; the copies: ", ", ", "\n" }) |ms, after| {
        if (ms) |x| print("{d} ms{s}", .{ x, after }) else print("no{s}", .{after});
    }
    print("the ring: read {d} of {d} bytes, by its register {d}; fence {x}, status {x:0>8} {x:0>8}, utcl1 {x:0>8} {x:0>8}, fault {x:0>8}\n", .{ r.read, r.written, r.read_by_register, r.fence, r.status[0], r.status[1], r.utcl1[0], r.utcl1[1], r.fault });
    print("compared: {d} words, wrong {d}", .{ r.compared, r.wrong });
    if (r.wrong != 0) print(", the first at 0x{x}", .{r.first});
    print("\n", .{});
    if (!r.done) return result;
    print("ZEL4-AMDGPU-COPY-OK\n", .{});

    const p = &by_tables;
    print("by page tables ({d} of them), last: {s}; nothing: ", .{ p.tables, p.stage });
    if (p.nothing) |ms| print("{d} ms", .{ms}) else print("no", .{});
    print("; the copies:", .{});
    for (p.copied) |ms| if (ms) |x| print(" {d} ms", .{x}) else print(" no", .{});
    print("\n", .{});
    for (p.faults, [_][]const u8{ "no page", "only for reading" }) |f, what| {
        if (!f.tried) {
            print("{s}: not tried\n", .{what});
            continue;
        }
        print("{s}: {x:0>8} at 0x{x}", .{ what, f.status, f.at });
        if (f.ms) |ms| print(", the engine went on after {d} ms", .{ms}) else print(", the engine did not go on", .{});
        print("{s}\n", .{if (f.late) ", with the interrupts on" else ""});
    }
    print("compared: {d} words, wrong {d}", .{ p.compared, p.wrong });
    if (p.wrong != 0) print(", the first at 0x{x}", .{p.first});
    print("; changed in the spare page: {d}\n", .{p.spare});
    try result;
    print("ZEL4-AMDGPU-PAGES-OK\n", .{});
    // The space is still on.
    const computed = computeIt(io, compute_numbers, program_numbers, programs, work_programs, .{ .p = then }, m, at + sdma.area_len + paging.area_len);
    try then.close();
    try computed;
}

/// The words that the CPU makes to compare the card's with.
var made: [work.made_len]u32 = @splat(0);

const Space = paging.Paging(*Io).Space;
const Programs = program.Programs(*Io, Space);
const Work = work.Work(*Io, Space);

/// Steps 3 and 4, one after the other.
const Both = struct {
    programs: Programs,
    work: Work,

    pub fn run(b: Both, queue: anytype) !void {
        try b.programs.run(queue);
        try b.work.run(queue);
    }
};

/// The screen that the boot loader handed over, if it is in this card's memory. `look` has found that the card shows it.
fn screenOf(io: *Io) ?work.Screen {
    const h = handed orelse return null;
    const at = h.in(io.memory_at, io.memory_len) orelse return null;
    const s: work.Screen = .{ .at = at, .width = h.width, .height = h.height, .pitch = h.pitch };
    _ = s.size() catch |e| {
        print("no picture for this screen: error.{s}\n", .{@errorName(e)});
        return null;
    };
    return s;
}

/// M19 step 2: the compute engine, with the space of step 1, and on its queue steps 3 and 4. The copy engine is stopped.
fn computeIt(io: *Io, numbers: *const compute.Numbers, program_numbers: *const program.Numbers, programs: [2]program.Program, work_programs: [2]program.Program, tables: Space, m: state.Memory, at: u64) !void {
    var r: compute.Report = .{};
    var ran: program.Report = .{};
    const programs_at = at + compute.area_len;
    const work_at = programs_at + program.area_len;
    const first: Programs = .{ .io = io, .n = program_numbers, .tables = tables, .at = programs_at, .r = &ran, .area = try io.area(programs_at, program.area_len), .programs = programs };
    var screen = screenOf(io);
    var shown: ?[*]align(4096) volatile u8 = null;
    if (screen) |s| {
        // In whole blocks of 2 MiB, so that few frames are needed. What was tried before the screen is not to fail with it.
        const block = 2 << 20;
        const from = s.at & ~@as(u64, block - 1);
        const seen = std.mem.alignForward(u64, s.at + @as(u64, s.pitch) * s.height, block) - from;
        if (io.area(from, seen)) |p| shown = @alignCast(p + @as(usize, @intCast((s.at - from) & ~@as(u64, 4095)))) else |e| {
            print("the screen can't be seen here, so it gets no picture: error.{s}\n", .{@errorName(e)});
            screen = null;
        }
    }
    const len = try work.areaLen(screen);
    var worked: work.Report = .{};
    const then: Both = .{ .programs = first, .work = .{ .io = io, .n = program_numbers, .tables = tables, .at = work_at, .r = &worked, .area = (try io.area(work_at, len))[0..len], .programs = work_programs, .screen = screen, .shown = shown, .made = &made } };
    const c: compute.Compute(*Io, Space, Both) = .{ .io = io, .n = numbers, .tables = tables, .base = m.base, .at = at, .r = &r, .area = try io.area(at, compute.area_len), .then = then };
    const result = c.run();
    print("the compute engine, last: {s}; status {x:0>8} {x:0>8} {x:0>8}, fault {x:0>8}\n", .{ r.stage, r.engine_status, r.stalled, r.fetcher_status, r.fault });
    for (r.queues, [_][]const u8{ "the driver's queue", "the programs' queue" }) |q, name| {
        if (!q.loaded) {
            print("{s}: not made\n", .{name});
            continue;
        }
        if (q.way) |w| print("{s}: told by the {s}; done:", .{ name, @tagName(w) }) else print("{s}: no way of telling it worked; done:", .{name});
        for (q.done) |ms| if (ms) |x| print(" {d} ms", .{x}) else print(" no", .{});
        print("; read {d} of {d} words, says {d}; ", .{ q.read, q.written, q.said });
        if (q.ended) |ms| print("ended after {d} ms\n", .{ms}) else print("did not end\n", .{});
        print("  its bell {x:0>8}, control {x:0>8}, active {x}\n", .{ q.bell, q.control, q.active });
    }
    print("compared: {d} words, wrong {d}", .{ r.compared, r.wrong });
    if (r.wrong != 0) print(", the first at 0x{x}", .{r.first});
    print("\n", .{});
    if (!r.done) return result;
    print("ZEL4-AMDGPU-QUEUE-OK\n", .{});

    print("programs, last: {s}; done:", .{ran.stage});
    for (ran.runs) |x| if (x.ms) |ms| print(" {d} ms", .{ms}) else print(" no", .{});
    print("; fault {x:0>8} {x:0>8}\ncompared: {d} words, wrong {d}", .{ ran.runs[0].fault, ran.runs[1].fault, ran.compared, ran.wrong });
    if (ran.wrong != 0) print(", the first at 0x{x}: {x:0>8} instead of {x:0>8}", .{ ran.first, ran.is, ran.wanted });
    if (ran.left != 0) print("; left: {d} times 32 threads", .{ran.left});
    print("\n", .{});
    if (!std.mem.eql(u8, ran.stage, "all done")) return result;
    print("ZEL4-AMDGPU-PROGRAM-OK\n", .{});

    print("work, last: {s}; the card:", .{worked.stage});
    for (worked.runs) |x| if (x.ms) |ms| print(" {d} ms", .{ms}) else print(" no", .{});
    print("; the CPU: {d} ms\n", .{worked.cpu_ms});
    print("on {d} pairs of units, {d} parts of them; a picture of {d}x{d}, {s}\n", .{ worked.pairs, worked.parts, worked.size[0], worked.size[1], if (worked.shown) "shown" else "not shown" });
    print("compared: {d} words, wrong {d}", .{ worked.compared, worked.wrong });
    if (worked.wrong != 0) print(", the first at 0x{x}: {x:0>8} instead of {x:0>8}", .{ worked.first, worked.is, worked.wanted });
    if (worked.left != 0) print("; left: {d} times 32 threads", .{worked.left});
    print("\n", .{});
    try result;
    print("ZEL4-AMDGPU-WORK-OK\n", .{});
}

/// Memory of the machine's, zeroed; `len` is a multiple of 2 MiB. For good.
fn ram(vspace: *mem.VSpace, len: usize) ![]align(32) u8 {
    const base = 0x5000_0000_0000;
    const large = 2 << 20;
    for (0..len / large) |i| {
        const frame = try vspace.objects.alloc(t.seL4_X86_LargePageObject, 0);
        try vspace.map(.from(frame), base + large * i, t.seL4_AllRights, t.seL4_X86_Default_VMAttributes);
    }
    const p: [*]align(32) u8 = @ptrFromInt(base);
    return p[0..len];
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
    if (options.start and options.pretend == .no) vfct = tables.find("VFCT") catch |e| bad: {
        print("the table with the card's BIOS: error.{s}\n", .{@errorName(e)});
        break :bad null;
    };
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

// SPDX-License-Identifier: BSD-2-Clause
//
// M11: what the machine has, found from user level.
//   Step 1, device memory (mem.Device): it maps the first pages of PCI
//   configuration space and checks where frames are by the kernel's word
//   (GetAddress) and what is in them by the same registers read through I/O
//   ports.
//   Step 2, ACPI (user/acpi): from the RSDP in the bootinfo it lists the
//   tables, and the interrupt controllers and configuration space they
//   describe.
//
// Physical addresses are printed: the machine decides them, not the kernel.
// Marker ZEL4-DEVICES-OK.

const std = @import("std");
const sel4 = @import("sel4");
const cast = sel4.cast;
const rt = @import("rt");
const mem = @import("mem");
const acpi = @import("acpi");
const caps = sel4.caps;
const t = sel4.types;
const Word = caps.Word;

pub const panic = rt.panic;
const print = rt.print;

comptime {
    _ = rt;
}

var failures: u32 = 0;

fn fail(comptime fmt: []const u8, args: anytype) void {
    print("  FAIL: " ++ fmt ++ "\n", args);
    failures += 1;
}

fn expectEq(what: []const u8, got: u64, want: u64) void {
    print("{s}: 0x{x}\n", .{ what, got });
    if (got != want) fail("expected 0x{x}", .{want});
}

fn expectErr(what: []const u8, got: anytype, want: anyerror) void {
    if (got) |_| {
        print("{s}: ok\n", .{what});
        fail("expected error.{s}", .{@errorName(want)});
    } else |e| {
        print("{s}: error.{s}\n", .{ what, @errorName(e) });
        if (e != want) fail("expected error.{s}", .{@errorName(want)});
    }
}

const root: caps.CNode = .from(t.seL4_CapInitThreadCNode);

var slot_bits: [64]u64 = undefined; // 4096 slots from 0x1000
var entries: [64]mem.Objects.Entry = undefined;
var pieces: [1024]mem.Device.Pieces.Piece = undefined;

/// A chunk of the extra bootinfo, without its header.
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

/// Tables are memory nobody writes, not registers.
const AcpiMapper = struct {
    dev: *mem.Device,
    pub const Error = mem.Device.Error;
    pub fn map(m: AcpiMapper, paddr: u64, len: u64) mem.Device.Error![]const u8 {
        const p = try m.dev.map(paddr, len, t.seL4_CanRead, t.seL4_X86_WriteBack);
        return @volatileCast(p[0..len]);
    }
};

/// List the tables and what MADT says; returns where PCI configuration
/// space is.
fn listAcpi(dev: *mem.Device, rsdp: []const u8) !acpi.Ecam {
    const tables: acpi.Tables(AcpiMapper) = try .init(.{ .dev = dev }, rsdp);
    print("{s}: {d} tables\n", .{ if (tables.entry_size == 8) "XSDT" else "RSDT", tables.count() });
    for (0..tables.count()) |i| {
        print("0x{x}: ", .{tables.address(i)});
        const h = tables.header(i) catch |e| {
            print("error.{s}\n", .{@errorName(e)});
            continue;
        };
        for (h.signature) |ch| print("{c}", .{if (std.ascii.isPrint(ch)) ch else '?'});
        print(" revision {d}, {d} bytes, {s}\n", .{ h.revision, h.len, if (tables.load(i)) |_| "good" else |e| @errorName(e) });
    }

    const madt: acpi.Madt = try .parse(try tables.find("APIC") orelse return error.NoMadt);
    print("local APIC at 0x{x}\n", .{madt.local_apic});
    var cpus: usize = 0;
    var it = madt.iterator();
    while (try it.next()) |entry| switch (entry) {
        .local_apic => |a| cpus += a.flags & 1,
        .local_x2apic => |a| cpus += a.flags & 1,
        .io_apic => |a| print("I/O APIC {d} at 0x{x}, from interrupt {d}\n", .{ a.id, a.address, a.gsi_base }),
        .isa_override => |a| print("ISA interrupt {d} is {d}, flags 0x{x}\n", .{ a.source, a.gsi, a.flags }),
        .local_apic_address => |a| print("local APIC at 0x{x} instead\n", .{a}),
        .other => {},
    };
    print("processors: {d}\n", .{cpus});
    if (cpus == 0) fail("none", .{});

    const mcfg: acpi.Mcfg = try .parse(try tables.find("MCFG") orelse return error.NoMcfg);
    var found: ?acpi.Ecam = null;
    for (0..mcfg.count()) |i| {
        const e = try mcfg.get(i);
        print("PCI segment {d}, buses {d} to {d}: configuration space at 0x{x}\n", .{ e.segment, e.first_bus, e.last_bus, e.base });
        if (e.segment == 0 and e.first_bus == 0 and found == null) found = e;
    }
    return found orelse error.NoSegment0;
}

fn reg32(p: [*]volatile u8) u32 {
    return @as(*volatile u32, @ptrCast(@alignCast(p))).*;
}

/// Configuration space through ports 0xcf8 and 0xcfc.
fn portRead(ports: caps.X86_IOPort, bus: u32, dev: u32, reg: u32) u32 {
    ports.out32(0xcf8, 0x80000000 | bus << 16 | dev << 11 | reg) catch |e| fail("out32: {s}", .{@errorName(e)});
    return ports.in32(0xcfc) catch |e| {
        fail("in32: {s}", .{@errorName(e)});
        return 0;
    };
}

fn run(bi: *const t.seL4_BootInfo) !void {
    var slots: mem.Slots = .init(0x1000, &slot_bits);
    var n: usize = 0;
    const count = bi.untyped.end - bi.untyped.start;
    var dev: mem.Device = undefined;
    var objects: mem.Objects = .{ .cnode = root, .slots = &slots, .untypeds = &.{} };
    var vspace: mem.VSpace = .{ .root = .from(t.seL4_CapInitThreadVSpace), .objects = &objects };
    dev = .{
        .vspace = &vspace,
        .pieces = .{ .backend = .{ .objects = &objects }, .list = &pieces },
        .next = 0x6000_0000_0000,
        .end = 0x6001_0000_0000,
    };
    for (bi.untypedList[0..count], 0..) |u, i| {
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

    const rsdp = extra(bi, t.SEL4_BOOTINFO_HEADER_X86_ACPI_RSDP) orelse return error.NoRsdp;
    const cfg = (try listAcpi(&dev, rsdp)).base;

    // ---- PCI configuration space ----
    const port_slot = slots.alloc().?;
    try caps.X86_IOPortControl.from(t.seL4_CapIOPortControl).issue(0xcf8, 0xcff, root, port_slot, 64);
    const ports: caps.X86_IOPort = .from(port_slot);
    const uc = t.seL4_X86_Uncacheable;

    // Two buses: 2 MiB, one frame.
    const made = slots.used;
    const two = try dev.map(cfg, 2 << 20, t.seL4_CanRead, uc);
    var frames: usize = 0;
    for (dev.pieces.list[0..dev.pieces.n]) |p| {
        if (p.state == .shared and p.attr == uc) frames += 1;
    }
    expectEq("frames for two buses", frames, 1);
    if (slots.used == made) fail("no slots used", .{});
    expectEq("device 0", @intFromBool(reg32(two) == portRead(ports, 0, 0, 0) and reg32(two) != 0xffffffff), 1);
    var same: usize = 0;
    var present: usize = 0;
    for (0..64) |d| {
        const id = reg32(two + (d << 15));
        if (id != 0xffffffff) present += 1;
        if (id == portRead(ports, cast(u32, d / 32), cast(u32, d % 32), 0)) same += 1;
    }
    expectEq("devices whose IDs agree with the ports", same, 64);
    if (present < 2) fail("only {d} devices", .{present});
    // One page of it again, at another address, by its large frame.
    const last_dev = try dev.map(cfg + (31 << 15) + 8, 4, t.seL4_CanRead, uc);
    expectEq("a second mapping reads the same", @intFromBool(reg32(last_dev) == portRead(ports, 0, 31, 8)), 1);
    if (last_dev == two + (31 << 15) + 8) fail("not another address", .{});
    expectErr("with other attributes", dev.map(cfg, 4, t.seL4_CanRead, t.seL4_X86_WriteBack), error.OtherAttributes);

    // ---- frames for one owner, from the top down and from the bottom up ----
    for ([_]struct { off: u64, bits: u6 }{
        .{ .off = 0x7ff000, .bits = 12 },
        .{ .off = 0x400000, .bits = 12 },
        .{ .off = 0x405000, .bits = 12 },
        .{ .off = 0x800000, .bits = 21 },
        .{ .off = 0x200000, .bits = 21 },
        .{ .off = 0x404000, .bits = 12 },
    }) |x| {
        const f = try dev.pieces.take(cfg + x.off, x.bits);
        expectEq("frame at", try caps.X86_Page.from(f).getAddress(), cfg + x.off);
    }
    expectErr("the same again", dev.pieces.take(cfg + 0x405000, 12), error.Taken);
    expectErr("a mapped one", dev.pieces.take(cfg, 21), error.Taken);
    expectErr("a large one around pages", dev.pieces.take(cfg + 0x600000, 21), error.TooSmall);
    // A free page, then one that has an owner: refused before anything is made.
    const before = [_]u64{ slots.used, dev.pieces.n, dev.next };
    expectErr("mapping up to one that has an owner", dev.map(cfg + 0x403fff, 2, t.seL4_CanRead, uc), error.Taken);
    const after = [_]u64{ slots.used, dev.pieces.n, dev.next };
    expectEq("and nothing changed", @intFromBool(std.mem.eql(u64, &before, &after)), 1);
    expectErr("RAM", dev.pieces.take(0x1000000, 12), error.NoUntyped);
    expectErr("mapping past the last address", dev.map(~@as(Word, 0), 2, t.seL4_CanRead, uc), error.InvalidArgument);
    expectErr("mapping nothing", dev.map(cfg, 0, t.seL4_CanRead, uc), error.InvalidArgument);

    // ---- out of slots in the middle of a split ----
    {
        var bits = [_]u64{0};
        var few: mem.Slots = .init(0x1f80, &bits);
        // Three left: one split, and half of the next.
        for (0..61) |_| _ = few.alloc();
        var tight: mem.Objects = .{ .cnode = root, .slots = &few, .untypeds = &.{} };
        dev.pieces.backend.objects = &tight;
        expectErr("a frame with three slots", dev.pieces.take(cfg + 0x2000000, 12), error.OutOfSlots);
        dev.pieces.backend.objects = &objects;
        expectEq("slots used by then", few.used, 63);
        const f = try dev.pieces.take(cfg + 0x2000000, 12);
        expectEq("frame at", try caps.X86_Page.from(f).getAddress(), cfg + 0x2000000);
    }

    var small = dev;
    small.end = small.next + (2 << 20);
    expectErr("a range larger than the window", small.map(cfg + 0xa00000, (2 << 20) + 1, t.seL4_CanRead, uc), error.OutOfWindow);
}

pub fn main(bi: *const t.seL4_BootInfo) void {
    print("ZEL4-DEVICES-BEGIN\n", .{});
    run(bi) catch |e| fail("error.{s}", .{@errorName(e)});
    print("ZEL4-DEVICES-END failures={d}\n", .{failures});
    if (failures == 0) print("ZEL4-DEVICES-OK\n", .{});
}

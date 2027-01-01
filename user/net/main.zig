// SPDX-License-Identifier: BSD-2-Clause
//
// M14 step 4: a network card's driver in a process (driver.zig), twice. Two
// of QEMU's `e1000e` are on one hub, and send each other frames (talk.zig):
// the shortest and the longest there are, and many more than a ring holds. Each
// has to arrive once, in order, with its contents.
//
// Whether there is a second card on the wire, and nobody else, only the one who
// starts it knows: it is for QEMU, and never goes on the USB stick. Marker
// ZEL4-NET-OK.

const std = @import("std");
const sel4 = @import("sel4");
const cast = sel4.cast;
const rt = @import("rt");
const mem = @import("mem");
const acpi = @import("acpi");
const pci = @import("pci");
const dma = @import("dma");
const irq = @import("irq");
const proc = @import("proc");
const e1000e = @import("e1000e");
const msgs = @import("protocol.zig");
const talk = @import("talk.zig");
const caps = sel4.caps;
const t = sel4.types;
const Word = caps.Word;

pub const panic = rt.panic;
/// Calls go deep here, and have much on the stack; past its end is a fault (user/rt).
pub const rt_stack_size: usize = 1024 * 1024;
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
    print("{s}: {d}\n", .{ what, got });
    if (got != want) fail("expected {d}", .{want});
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

const PciMapper = struct {
    dev: *mem.Device,
    pub const Error = mem.Device.Error;
    pub fn map(m: PciMapper, paddr: u64, len: u64) mem.Device.Error![*]volatile u8 {
        return m.dev.map(paddr, len, t.seL4_AllRights, t.seL4_X86_Uncacheable);
    }
};
const Ecam = pci.Ecam(PciMapper);
const Bus = pci.Bus(Ecam);

/// The MSI-X table, which no driver gets.
fn mapTable(dev: *mem.Device, bars: []const pci.Bar, m: pci.Msix) !pci.MsixTable {
    const uc = t.seL4_X86_Uncacheable;
    return .{
        .entries = m.entries,
        .table = @ptrCast(@alignCast(try dev.map(place(bars, m.table), m.tableLen(), t.seL4_AllRights, uc))),
        .pending = @ptrCast(@alignCast(try dev.map(place(bars, m.pending), m.pendingLen(), t.seL4_CanRead, uc))),
    };
}

fn place(bars: []const pci.Bar, p: pci.Msix.Place) u64 {
    for (bars) |b| if (b.index == p.bar) return b.address + p.offset;
    unreachable; // Bus.msix looked
}

const driver_image = @embedFile("net_driver_elf");
/// Where children's frames are filled (proc.Spawner).
const scratch = 0x5000_4000_0000;
const memory_pages = (e1000e.bytes + dma.page - 1) / dma.page;

/// The next message from this driver, which must be this one. Each driver has an
/// endpoint of its own, so who is faster does not matter.
fn hear(ep: caps.Endpoint, label: Word) !void {
    const m = ep.recv();
    if (m.info.get_label() == label) return;
    print("expected label 0x{x}, got 0x{x}: 0x{x} 0x{x}\n", .{ label, m.info.get_label(), caps.getMR(0), caps.getMR(1) });
    return error.WrongMessage;
}

const Card = struct {
    function: pci.Function,
    registers: u64,
    msix: pci.Msix,
    table: pci.MsixTable,
    process: proc.Process,
    ep: caps.Endpoint,
    notification: caps.Notification,
    interrupt: irq.Interrupt,
    space: ?dma.Space,
    memory: dma.Buffer,
    shared: [memory_pages]Word,
    /// The first byte lowest.
    address: u64,
    /// Whether it was on before its reset, and after.
    on: [2]Word,
    io_bits: [1]u64,
    io_frames: [64]Word,
    io_tables: [8]Word,

    /// The card's registers and interrupt go to a new process.
    fn start(c: *Card, dev: *mem.Device, vspace: *mem.VSpace, config: *Ecam, irqs: *irq.Interrupts, f: pci.Function) !void {
        const objects = vspace.objects;
        var room: [6]pci.Bar = undefined;
        const bars = try Bus.bars(config, f, &room);
        c.function = f;
        c.msix = try Bus.msix(config, f, bars) orelse return error.NoMsix;
        c.registers = for (bars) |b| {
            if (b.index == 0) break try b.grant(0, e1000e.registers_len, c.msix);
        } else return error.NoRegisters;
        c.table = try mapTable(dev, bars, c.msix);

        // Whatever the firmware had it do, not into anyone's memory from now on.
        _ = try Bus.setCommand(config, f, 0, pci.command.bus_master);
        c.ep = .from(try objects.alloc(t.seL4_EndpointObject, 0));
        var spawner: proc.Spawner = .{ .objects = objects, .vspace = vspace, .scratch = scratch };
        c.process = try .create(&spawner, .{ .image = driver_image, .endpoint = c.ep, .badge = 1, .fault_badge = 2, .priority = 100 });
        try c.process.mapDevice(dev, c.registers, e1000e.registers_len, msgs.registers);
        c.notification = .from(try c.process.make(t.seL4_NotificationObject, 0));
        c.interrupt = try irqs.msi(f.address, irq.thisCore(), c.notification, 1);
        try c.process.give(&spawner, c.notification.any(), msgs.slot_interrupt, t.seL4_CanRead, 0);
        try c.process.start();
        try hear(c.ep, msgs.label_quiet);
        c.address = caps.getMR(0);
        c.on = .{ caps.getMR(1), caps.getMR(2) };
    }

    /// It was reset, and has no address of anyone's: it may use memory.
    fn allow(c: *Card, config: *Ecam, pool: *dma.Pool, iommu: ?*dma.Iommu) !void {
        const f = c.function;
        c.space = if (iommu) |x| try .init(x, f.requester, 0x10_0000, &c.io_bits, &c.io_frames, &c.io_tables) else null;
        c.memory = try pool.alloc(e1000e.bytes, .{ .space = if (c.space) |*s| s else null }, .both);
        try pool.share(c.memory, &c.process.vspace, msgs.memory, &c.shared);
        try Bus.setMsix(config, f, c.msix, .masked);
        c.table.maskAll();
        c.table.set(0, c.interrupt.message);
        c.table.mask(0, false);
        try Bus.setMsix(config, f, c.msix, .on);
        _ = if (c.space) |*s| try s.allow(config, f) else try Bus.allowAllMemory(config, f);
        caps.reply(caps.message(0, 0, 0));
    }

    fn stop(c: *Card, dev: *mem.Device, config: *Ecam, pool: *dma.Pool, irqs: *irq.Interrupts) !void {
        const objects = pool.vspace.objects;
        try c.process.stop();
        // It has no function level reset. It stays off until its next driver has
        // reset it.
        try Bus.stop(config, c.function, .{ c.msix, c.table });
        try irqs.release(c.interrupt);
        try objects.cnode.revoke(c.notification.cptr(), 64);
        try dev.pieces.giveBack(c.registers, e1000e.registers_len);
        try pool.unshare(&c.shared);
        try pool.free(c.memory);
        try c.process.deinit();
        if (c.space) |*s| try s.deinit();
    }
};

fn cards(dev: *mem.Device, vspace: *mem.VSpace, config: *Ecam, functions: [2]pci.Function, iommu: ?*dma.Iommu, were_on: bool) !void {
    var bits: [2]u64 = undefined;
    var frames: [128]Word = undefined;
    var pool: dma.Pool = try .init(vspace, 19, 0x5000_2000_0000, &bits, &frames);
    var irqs: irq.Interrupts = .{ .objects = vspace.objects };
    const S = struct {
        var two: [2]Card = undefined;
    };
    const two = &S.two;
    for (two, functions) |*c, f| {
        try c.start(dev, vspace, config, &irqs, f);
        try c.allow(config, &pool, iommu);
        const a = std.mem.toBytes(c.address);
        print("a card, reset: {x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}\n", .{ a[0], a[1], a[2], a[3], a[4], a[5] });
        expectEq("  it was on before", c.on[0], @intFromBool(were_on));
        expectEq("  and after", c.on[1], 0);
    }
    for (two, 0..) |*c, i| {
        try hear(c.ep, msgs.label_ready);
        caps.setMR(0, c.memory.device);
        caps.setMR(1, two[1 - i].address);
        caps.reply(caps.message(0, 2, 0));
        try hear(c.ep, msgs.label_up);
        caps.reply(caps.message(0, 0, 0));
    }
    // Both receive.
    for (two) |*c| {
        try hear(c.ep, msgs.label_go);
        caps.reply(caps.message(0, 0, 0));
    }
    // They stay in this call until they are stopped, and their cards go on.
    for (two, 0..) |*c, i| {
        try hear(c.ep, msgs.label_done);
        const words = [4]Word{ caps.getMR(0), caps.getMR(1), caps.getMR(2), caps.getMR(3) };
        print("card {d}\n", .{i});
        expectEq("  frames that arrived, once, in order, as they were sent", words[0], talk.total);
        expectEq("  the shortest", words[1], talk.shortest);
        expectEq("  the longest", words[2], talk.longest);
        expectEq("  lost for want of a buffer", words[3], 0);
    }
    for (two) |*c| try c.stop(dev, config, &pool, &irqs);
    expectEq("both stopped: pages still in use", pool.range.used, 0);
    expectEq("  registers someone still has", dev.pieces.countTaken(), 0);
    if (iommu) |x| expectEq("  requester IDs still taken", x.ids.count(), 0);
    pool.deinit();
}

fn run(bi: *const t.seL4_BootInfo) !void {
    var slots: mem.Slots = .init(0x1000, &slot_bits);
    var n: usize = 0;
    var objects: mem.Objects = .{ .cnode = .from(t.seL4_CapInitThreadCNode), .slots = &slots, .untypeds = &.{} };
    var vspace: mem.VSpace = .{ .root = .from(t.seL4_CapInitThreadVSpace), .objects = &objects };
    var dev: mem.Device = .{
        .vspace = &vspace,
        .pieces = .{ .backend = .{ .objects = &objects }, .list = &pieces },
        .next = 0x6000_0000_0000,
        .end = 0x6001_0000_0000,
    };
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

    const rsdp = extra(bi, t.SEL4_BOOTINFO_HEADER_X86_ACPI_RSDP) orelse return error.NoRsdp;
    const tables: acpi.Tables(AcpiMapper) = try .init(.{ .dev = &dev }, rsdp);
    const mcfg: acpi.Mcfg = try .parse(try tables.find("MCFG") orelse return error.NoMcfg);
    const window = for (0..mcfg.count()) |i| {
        const e = try mcfg.get(i);
        if (e.segment == 0 and e.first_bus == 0) break e;
    } else return error.NoSegment0;
    var config: Ecam = .{ .mapper = .{ .dev = &dev }, .base = window.base, .first_bus = window.first_bus, .last_bus = window.last_bus };

    var found: [2]pci.Function = undefined;
    var many: usize = 0;
    var walk: Bus.Walk = .init(&config);
    while (try walk.next()) |f| {
        if (f.vendor != e1000e.vendor or f.device != e1000e.device) continue;
        if (many < 2) found[many] = f;
        many += 1;
    }
    if (many != 2) return error.NotTwoCards;
    var iommus: ?dma.Iommu = .init(&objects, bi);
    print("two network cards, {s} an IOMMU\n", .{if (iommus == null) "without" else "behind"});
    const iommu = if (iommus) |*x| x else null;
    try cards(&dev, &vspace, &config, found, iommu, false);
    // The cards were left receiving, with rings in memory that is no longer
    // theirs. New drivers take them over.
    print("two other drivers\n", .{});
    try cards(&dev, &vspace, &config, found, iommu, true);
}

pub fn main(bi: *const t.seL4_BootInfo) void {
    print("ZEL4-NET-BEGIN\n", .{});
    run(bi) catch |e| fail("error.{s}", .{@errorName(e)});
    print("ZEL4-NET-END failures={d}\n", .{failures});
    if (failures == 0) print("ZEL4-NET-OK\n", .{});
}

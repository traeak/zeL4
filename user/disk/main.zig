// SPDX-License-Identifier: BSD-2-Clause
//
// M14: drivers for disks.
//   Step 1, virtio (user/virtio): it reads QEMU's virtio-blk, whose image
//   tools/diskimg writes, by polling, and has it answer what it can't do.
//   Where there is an IOMMU, the disk reaches the buffers it was given only.
//
// It takes the first virtio disk there is and will write to it: it is for
// QEMU, with an image that nobody needs, and never goes on the USB stick.
// Marker ZEL4-DISK-OK.

const std = @import("std");
const sel4 = @import("sel4");
const cast = sel4.cast;
const rt = @import("rt");
const mem = @import("mem");
const acpi = @import("acpi");
const pci = @import("pci");
const dma = @import("dma");
const virtio = @import("virtio");
const pattern = @import("pattern.zig");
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
    print("{s}: {d}\n", .{ what, got });
    if (got != want) fail("expected {d}", .{want});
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

/// Ask for one thing with nothing else under way, and see what the disk says.
fn expectSays(what: []const u8, d: *Disk, token: u16, want: virtio.blk.Status) !void {
    const a = try answer(d);
    if (a.token != token) return error.OtherToken;
    print("{s}: {s}\n", .{ what, @tagName(a.status) });
    if (a.status != want) fail("expected {s}", .{@tagName(want)});
}

var slot_bits: [62]u64 = undefined;
var entries: [64]mem.Objects.Entry = undefined;
var pieces: [1024]mem.Device.Pieces.Piece = undefined;
/// Ticks of the time stamp counter in a second.
var second: u64 = 0;

fn rdtsc() u64 {
    var hi: u32 = undefined;
    const lo = asm volatile ("rdtsc"
        : [lo] "={eax}" (-> u32),
          [hi] "={edx}" (hi),
    );
    return @as(u64, hi) << 32 | lo;
}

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

const Disk = virtio.blk.Disk(16);
const queue_size = 16;

/// The first virtio disk.
fn findDisk(config: *Ecam) !?pci.Function {
    var walk: Bus.Walk = .init(config);
    while (try walk.next()) |f| {
        if (f.vendor == virtio.vendor and (f.device == 0x1042 or f.device == 0x1001)) return f;
    }
    return null;
}

fn region(dev: *mem.Device, bars: []const pci.Bar, r: virtio.Region) ![]volatile u8 {
    const p = try dev.map(virtio.Regions.address(r, bars), r.len, t.seL4_AllRights, t.seL4_X86_Uncacheable);
    return p[0..r.len];
}

/// The next answer. A disk that says nothing for ten seconds has failed.
fn answer(d: *Disk) !virtio.blk.Answer {
    const start = rdtsc();
    while (rdtsc() - start < 10 * second) {
        if (try d.take()) |a| return a;
        asm volatile ("pause");
    }
    return error.NoAnswer;
}

fn reading(d: *Disk, pool: *dma.Pool, to: dma.Device) !void {
    const sector = virtio.blk.sector;
    expectEq("sectors", d.capacity, pattern.sectors);
    const b = try pool.alloc(4 * dma.page, to, .write);
    defer pool.free(b) catch |e| fail("free: error.{s}", .{@errorName(e)});

    @memset(b.cpu, 0xaa);
    try expectSays("the first sector", d, try d.read(0, 1, b.device), .ok);
    expectEq("  is what the image has", @intFromBool(pattern.holds(b.cpu[0..sector], 0)), 1);
    expectEq("  nothing was written behind it", std.mem.count(u8, @volatileCast(b.cpu[sector..]), "\xaa"), b.cpu.len - sector);
    // To a place that is not a page's start, over a page's end.
    try expectSays("three, over the end of a page", d, try d.read(1000, 3, b.device + dma.page - sector), .ok);
    expectEq("  are what the image has", @intFromBool(pattern.holds(b.cpu[dma.page - sector ..][0 .. 3 * sector], 1000)), 1);
    try expectSays("the last sector", d, try d.read(d.capacity - 1, 1, b.device), .ok);
    expectEq("  is what the image has", @intFromBool(pattern.holds(b.cpu[0..sector], d.capacity - 1)), 1);

    expectErr("one behind it", d.read(d.capacity, 1, b.device), error.OutsideDisk);
    expectErr("two from it", d.read(d.capacity - 1, 2, b.device), error.OutsideDisk);
    expectErr("none", d.read(0, 0, b.device), error.OutsideDisk);
    expectErr("so far behind it that the sum wraps", d.read(std.math.maxInt(u64), 2, b.device), error.OutsideDisk);
    // Asked all the same, the disk itself refuses.
    @memset(b.cpu, 0xaa);
    try expectSays("the disk says to one behind it", d, try d.ask(.read, d.capacity, sector, b.device), .io_error);
    try expectSays("and to a request of no known kind", d, try d.ask(@fromBackingInt(@intCast(99)), 0, sector, b.device), .unsupported);
    expectEq("nothing was written", std.mem.count(u8, @volatileCast(b.cpu), "\xaa"), b.cpu.len);
}

/// All of the disk, with as many requests under way as fit in the queue.
fn all(d: *Disk, pool: *dma.Pool, to: dma.Device) !void {
    const each = 8;
    // A request has three entries.
    const most = queue_size / 3;
    var buffers: [most]dma.Buffer = undefined;
    for (&buffers) |*b| b.* = try pool.alloc(each * virtio.blk.sector, to, .write);
    const Request = struct { first: u64, count: u32, buffer: usize };
    var under_way: [queue_size]?Request = @splat(null);
    var idle: std.StaticBitSet(most) = .full;
    var next: u64 = 0;
    var good: u64 = 0;
    var requests: usize = 0;
    var deepest: usize = 0;
    while (true) {
        while (next < d.capacity) {
            const i = idle.findFirstSet() orelse break;
            const count = cast(u32, @min(each, d.capacity - next));
            @memset(buffers[i].cpu, 0xaa);
            const token = try d.read(next, count, buffers[i].device);
            if (under_way[token] != null) return error.TokenTwice;
            under_way[token] = .{ .first = next, .count = count, .buffer = i };
            idle.unset(i);
            next += count;
            requests += 1;
        }
        if (idle.count() == 0) expectFull(d, buffers[0].device);
        deepest = @max(deepest, most - idle.count());
        if (idle.count() == most) break;
        const a = try answer(d);
        const r = under_way[a.token] orelse return error.OtherToken;
        under_way[a.token] = null;
        idle.set(r.buffer);
        if (a.status == .ok and pattern.holds(buffers[r.buffer].cpu[0 .. r.count * virtio.blk.sector], r.first)) good += r.count;
    }
    for (buffers) |b| try pool.free(b);
    expectEq("all of it: requests", requests, (pattern.sectors + each - 1) / each);
    expectEq("  most at once", deepest, most);
    expectEq("  sectors that are what the image has", good, pattern.sectors);
}

fn expectFull(d: *Disk, data: u64) void {
    if (d.read(0, 1, data)) |_| fail("room for one more", .{}) else |e| if (e != error.Full) fail("error.{s}", .{@errorName(e)});
}

fn disk(dev: *mem.Device, vspace: *mem.VSpace, config: *Ecam, f: pci.Function, iommu: ?*dma.Iommu) !void {
    var room: [6]pci.Bar = undefined;
    const bars = try Bus.bars(config, f, &room);
    const regs = try virtio.find(config, f, bars) orelse return error.NotVirtio;
    const device: virtio.Device = .{
        .common = @ptrCast(@alignCast(try region(dev, bars, regs.common))),
        .notify = try region(dev, bars, regs.notify),
        .notify_step = regs.notify_step,
    };
    const own = try region(dev, bars, regs.device orelse return error.NoRegisters);

    var io_bits: [1]u64 = undefined;
    var io_frames: [64]Word = undefined;
    var io_tables: [8]Word = undefined;
    var space: ?dma.Space = if (iommu) |x| try .init(x, f.requester, 0x10_0000, &io_bits, &io_frames, &io_tables) else null;
    // One that does not offer this would take physical addresses.
    const confined = device.offers() & virtio.feature.access_platform != 0;
    if (space != null and !confined) return error.PastTheIommu;
    const to: dma.Device = .{ .space = if (space) |*s| s else null };
    var bits: [1]u64 = undefined;
    var frames: [64]Word = undefined;
    var pool: dma.Pool = try .init(vspace, 18, 0x5000_2000_0000, &bits, &frames);

    const memory = try pool.alloc(virtio.blk.bytes(queue_size), to, .both);
    // Whatever the firmware had it do, before it may.
    try device.reset();
    _ = if (space) |*s| try s.allow(config, f) else try Bus.allowAllMemory(config, f);
    var d: Disk = try .init(device, own, memory.cpu, memory.device, queue_size, virtio.no_vector);
    try reading(&d, &pool, to);
    try all(&d, &pool, to);

    // Once more from the start, with a request under way.
    const b = try pool.alloc(dma.page, to, .write);
    _ = try d.read(0, 8, b.device);
    d = try .init(device, own, memory.cpu, memory.device, queue_size, virtio.no_vector);
    @memset(b.cpu, 0xaa);
    try expectSays("after a reset, a sector", &d, try d.read(5, 1, b.device), .ok);
    expectEq("  is what the image has", @intFromBool(pattern.holds(b.cpu[0..512], 5)), 1);
    if (space != null) try blocked(&d, &pool, b);

    try device.reset();
    _ = try Bus.setCommand(config, f, 0, pci.command.bus_master);
    try pool.free(b);
    try pool.free(memory);
    if (space) |*s| try s.deinit();
}

/// Data to where the disk may not write. It is the memory that tells.
fn blocked(d: *Disk, pool: *dma.Pool, b: dma.Buffer) !void {
    @memset(b.cpu, 0xaa);
    _ = try d.read(5, 1, pool.range.address(b.first));
    const start = rdtsc();
    while (rdtsc() - start < second / 4) asm volatile ("pause");
    expectEq("a sector to a physical address: bytes that arrived", b.cpu.len - std.mem.count(u8, @volatileCast(b.cpu), "\xaa"), 0);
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

    const f = try findDisk(&config) orelse return error.NoDisk;
    var iommus: ?dma.Iommu = .init(&objects, bi);
    print("a virtio disk, {s} an IOMMU\n", .{if (iommus == null) "without" else "behind"});
    try disk(&dev, &vspace, &config, f, if (iommus) |*x| x else null);
}

pub fn main(bi: *const t.seL4_BootInfo) void {
    const mhz: u64 = if (extra(bi, t.SEL4_BOOTINFO_HEADER_X86_TSC_FREQ)) |b| std.mem.readInt(u32, b[0..4], .little) else 3000;
    second = mhz * 1_000_000;
    print("ZEL4-DISK-BEGIN\n", .{});
    run(bi) catch |e| fail("error.{s}", .{@errorName(e)});
    print("ZEL4-DISK-END failures={d}\n", .{failures});
    if (failures == 0) print("ZEL4-DISK-OK\n", .{});
}

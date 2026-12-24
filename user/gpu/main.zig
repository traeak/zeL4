// SPDX-License-Identifier: BSD-2-Clause
//
// M15: a display. It drives QEMU's virtio-gpu (user/virtio) in 2D: a picture
// (picture.zig) on all of the screen, then another one in a rectangle of it, and
// commands the device has to refuse. The picture stays on the screen when the
// machine halts, and tools/screen-check looks at it: that the device says ok does
// not mean that it could read the memory. For QEMU only. Marker ZEL4-GPU-OK.

const std = @import("std");
const sel4 = @import("sel4");
const cast = sel4.cast;
const rt = @import("rt");
const mem = @import("mem");
const acpi = @import("acpi");
const pci = @import("pci");
const dma = @import("dma");
const virtio = @import("virtio");
const picture = @import("picture.zig");
const caps = sel4.caps;
const t = sel4.types;
const Word = caps.Word;
const gpu = virtio.gpu;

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

/// Some of the device's registers, whole pages that nobody else has.
const Registers = struct {
    paddr: u64,
    data: []volatile u8,

    /// Map them here, at vaddr. The parent of a driver looks at them first, and
    /// gives them back before the driver gets them.
    fn map(dev: *mem.Device, paddr: u64, len: u64, vaddr: usize) !Registers {
        var at: u64 = 0;
        while (at < len) : (at += 4096) {
            const frame = try dev.pieces.take(paddr + at, 12);
            try dev.vspace.map(.from(frame), vaddr + at, t.seL4_AllRights, t.seL4_X86_Uncacheable);
        }
        return .{ .paddr = paddr, .data = @as([*]volatile u8, @ptrFromInt(vaddr))[0..len] };
    }

    fn giveBack(r: Registers, dev: *mem.Device) !void {
        try dev.pieces.giveBack(r.paddr, r.data.len);
    }
};

/// The regions of a virtio device that a driver needs, and where they are.
const Found = struct {
    function: pci.Function,
    regions: virtio.Regions,
    common: u64,
    notify: u64,
    own: u64,
    own_len: u32,
    msix: pci.Msix,
    table: pci.MsixTable,

    /// Refuses a device that would go past the IOMMU, if there is one. Its driver
    /// can't be asked.
    fn get(dev: *mem.Device, config: *Ecam, f: pci.Function, iommu: bool) !Found {
        var room: [6]pci.Bar = undefined;
        const bars = try Bus.bars(config, f, &room);
        const r = try virtio.find(config, f, bars) orelse return error.NotVirtio;
        const own = r.device orelse return error.NoRegisters;
        const m = try Bus.msix(config, f, bars) orelse return error.NoMsix;
        const common = try grant(bars, r.common, m);
        const look = try Registers.map(dev, common, r.common.len, 0x5000_1000_0000);
        const offered = (virtio.Device{ .common = @ptrCast(@alignCast(look.data)), .notify = &.{}, .notify_step = 0 }).offers();
        try look.giveBack(dev);
        if (iommu and offered & virtio.feature.access_platform == 0) return error.PastTheIommu;
        return .{
            .function = f,
            .regions = r,
            .common = common,
            .notify = try grant(bars, r.notify, m),
            .own = try grant(bars, own, m),
            .own_len = own.len,
            .msix = m,
            .table = try mapTable(dev, bars, m),
        };
    }

    fn grant(bars: []const pci.Bar, r: virtio.Region, m: pci.Msix) !u64 {
        for (bars) |b| if (b.index == r.bar) return b.grant(r.offset, r.len, m);
        unreachable; // virtio.find looked
    }
};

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

const queue_size = 16;
const Gpu = gpu.Gpu(queue_size);

/// Ask for one thing with nothing else under way. A device that says nothing for
/// ten seconds has failed.
fn status(g: *Gpu, c: gpu.Command) !gpu.Status {
    const token = try g.ask(c);
    const start = rdtsc();
    while (rdtsc() - start < 10 * second) {
        if (try g.take()) |a| return if (a.token == token) a.status else error.OtherToken;
        asm volatile ("pause");
    }
    return error.NoAnswer;
}

fn expectSays(what: []const u8, g: *Gpu, c: gpu.Command, want: gpu.Status) !void {
    const s = try status(g, c);
    print("{s}: {s}\n", .{ what, @tagName(s) });
    if (s != want) fail("expected {s}", .{@tagName(want)});
}

/// Bigger than a page's worth of frames: not on the stack.
const Room = struct {
    var io_frames: [2048]Word = undefined;
    var frames: [2048]Word = undefined;
};

fn display(dev: *mem.Device, vspace: *mem.VSpace, config: *Ecam, found: *const Found, iommu: ?*dma.Iommu) !void {
    const f = found.function;
    const common = try Registers.map(dev, found.common, found.regions.common.len, 0x5000_1000_0000);
    const notify = try Registers.map(dev, found.notify, found.regions.notify.len, 0x5000_1100_0000);
    const device: virtio.Device = .{
        .common = @ptrCast(@alignCast(common.data)),
        .notify = notify.data,
        .notify_step = found.regions.notify_step,
    };

    var io_bits: [32]u64 = undefined;
    var io_tables: [16]Word = undefined;
    var space: ?dma.Space = if (iommu) |x| try .init(x, f.requester, 0x10_0000, &io_bits, &Room.io_frames, &io_tables) else null;
    const to: dma.Device = .{ .space = if (space) |*s| s else null };
    var bits: [32]u64 = undefined;
    var pool: dma.Pool = try .init(vspace, 23, 0x5000_2000_0000, &bits, &Room.frames);

    const memory = try pool.alloc(gpu.bytes(queue_size), to, .both);
    // Whatever the firmware had it do, before it may.
    try device.reset();
    _ = if (space) |*s| try s.allow(config, f) else try Bus.allowAllMemory(config, f);
    var g: Gpu = try .init(device, memory.cpu, memory.device, queue_size, virtio.no_vector);

    try expectSays("its screens", &g, .screens, .ok);
    const all = g.screen(0) orelse return error.NoScreen;
    print("  the first: {d}x{d}\n", .{ all.width, all.height });
    if (g.screen(1) != null) fail("a second one", .{});
    const width: usize = all.width;
    const height: usize = all.height;
    if (2048 < width or 1200 < height) return error.TooLarge;

    const b = try pool.alloc(width * height * gpu.pixel_bytes, to, .read);
    const pixels: [*]volatile u32 = @ptrCast(@alignCast(b.cpu.ptr));
    for (0..height) |y| for (0..width) |x| {
        pixels[y * width + x] = @bitCast(picture.first(x, y));
    };
    const len = cast(u32, b.cpu.len);
    const whole: gpu.Rectangle = .{ .width = all.width, .height = all.height };
    try expectSays("a resource of that size", &g, .{ .create = .{ .resource = 1, .width = all.width, .height = all.height } }, .ok);
    try expectSays("copying, without memory", &g, .{ .copy = .{ .resource = 1, .part = whole, .offset = 0 } }, .failed);
    try expectSays("memory for it", &g, .{ .attach = .{ .resource = 1, .address = b.device, .len = len } }, .ok);
    try expectSays("on the screen", &g, .{ .show = .{ .screen = 0, .resource = 1, .part = whole } }, .ok);
    try expectSays("copied", &g, .{ .copy = .{ .resource = 1, .part = whole, .offset = 0 } }, .ok);
    try expectSays("and to be seen", &g, .{ .flush = .{ .resource = 1, .part = whole } }, .ok);

    // Another picture in all of the memory, of which one rectangle is copied.
    for (0..height) |y| for (0..width) |x| {
        pixels[y * width + x] = @bitCast(picture.second(x, y));
    };
    const r = picture.changed(width, height);
    const part: gpu.Rectangle = .{ .x = cast(u32, r.x), .y = cast(u32, r.y), .width = cast(u32, r.width), .height = cast(u32, r.height) };
    try expectSays("a rectangle of another picture", &g, .{ .copy = .{ .resource = 1, .part = part, .offset = (r.y * width + r.x) * gpu.pixel_bytes } }, .ok);
    try expectSays("  to be seen", &g, .{ .flush = .{ .resource = 1, .part = part } }, .ok);

    // None of these changes what is on the screen.
    try expectSays("a command there isn't", &g, .{ .other = 0x1ff }, .failed);
    try expectSays("the same resource again", &g, .{ .create = .{ .resource = 1, .width = 16, .height = 16 } }, .bad_resource);
    try expectSays("resource 0", &g, .{ .create = .{ .resource = 0, .width = 16, .height = 16 } }, .bad_resource);
    try expectSays("copying one there isn't", &g, .{ .copy = .{ .resource = 9, .part = whole, .offset = 0 } }, .bad_resource);
    try expectSays("a rectangle past the right edge", &g, .{ .copy = .{ .resource = 1, .part = .{ .x = 1, .width = all.width, .height = 1 }, .offset = 0 } }, .bad_parameter);
    try expectSays("  past the lower one", &g, .{ .flush = .{ .resource = 1, .part = .{ .y = all.height, .width = 1, .height = 1 } } }, .bad_parameter);
    try expectSays("a screen there isn't", &g, .{ .show = .{ .screen = 9, .resource = 1, .part = whole } }, .no_such_screen);
    try expectSays("memory a second time", &g, .{ .attach = .{ .resource = 1, .address = b.device, .len = len } }, .failed);
    // From here on it reads no memory of ours, and shows what it has.
    try expectSays("the memory taken from it", &g, .{ .detach = .{ .resource = 1 } }, .ok);
    try expectSays("copying after that", &g, .{ .copy = .{ .resource = 1, .part = whole, .offset = 0 } }, .failed);
    try expectSays("to be seen, all of it", &g, .{ .flush = .{ .resource = 1, .part = whole } }, .ok);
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

    var walk: Bus.Walk = .init(&config);
    const f = while (try walk.next()) |f| {
        if (f.vendor == virtio.vendor and f.device == gpu.device_id) break f;
    } else return error.NoGpu;
    var iommus: ?dma.Iommu = .init(&objects, bi);
    print("a virtio GPU, {s} an IOMMU\n", .{if (iommus == null) "without" else "behind"});
    const iommu = if (iommus) |*x| x else null;
    const found: Found = try .get(&dev, &config, f, iommu != null);
    try display(&dev, &vspace, &config, &found, iommu);
}

pub fn main(bi: *const t.seL4_BootInfo) void {
    const mhz: u64 = if (extra(bi, t.SEL4_BOOTINFO_HEADER_X86_TSC_FREQ)) |b| std.mem.readInt(u32, b[0..4], .little) else 3000;
    second = mhz * 1_000_000;
    print("ZEL4-GPU-BEGIN\n", .{});
    run(bi) catch |e| fail("error.{s}", .{@errorName(e)});
    print("ZEL4-GPU-END failures={d}\n", .{failures});
    if (failures == 0) print("ZEL4-GPU-OK\n", .{});
}

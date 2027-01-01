// SPDX-License-Identifier: BSD-2-Clause
//
// M15: a display. It drives QEMU's virtio-gpu (user/virtio) in 2D: a picture
// (picture.zig) on all of the screen, then another one in a rectangle of it, and
// commands the device has to refuse. Then a driver in a process of its own
// (driver.zig) does that for a client, another process (client.zig): the driver is
// stopped, the memory reused, and all of it done again, with a driver that crashes
// in the middle and one that goes on. The client's picture stays on the screen when
// the machine halts, and tools/screen-check looks at it: that the device says ok
// does not mean that it could read the memory. With
// options.text the client is a terminal instead (text.zig). For QEMU only. Marker
// ZEL4-GPU-OK.

const std = @import("std");
const sel4 = @import("sel4");
const cast = sel4.cast;
const rt = @import("rt");
const mem = @import("mem");
const acpi = @import("acpi");
const pci = @import("pci");
const dma = @import("dma");
const virtio = @import("virtio");
const irq = @import("irq");
const proc = @import("proc");
const picture = @import("picture.zig");
const msgs = @import("protocol.zig");
const options = @import("options");
const caps = sel4.caps;
const t = sel4.types;
const Word = caps.Word;
const gpu = virtio.gpu;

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

/// Copying from memory that a resource doesn't have. QEMU before 11.2 doesn't say why it
/// can't, and since then that the resource is a bad one.
fn expectRefused(what: []const u8, g: *Gpu, c: gpu.Command) !void {
    const s = try status(g, c);
    const refused = s == .failed or s == .bad_resource;
    print("{s}: {s}\n", .{ what, if (refused) "refused" else @tagName(s) });
    if (!refused) fail("expected refused", .{});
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
    var client: [2048]Word = undefined;
};

fn display(dev: *mem.Device, vspace: *mem.VSpace, config: *Ecam, found: *const Found, iommu: ?*dma.Iommu) !gpu.Rectangle {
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
    try expectRefused("copying, without memory", &g, .{ .copy = .{ .resource = 1, .part = whole, .offset = 0 } });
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
    // It shows what it has.
    try expectSays("the memory taken from it", &g, .{ .detach = .{ .resource = 1 } }, .ok);
    try expectRefused("copying after that", &g, .{ .copy = .{ .resource = 1, .part = whole, .offset = 0 } });
    try expectSays("to be seen, all of it", &g, .{ .flush = .{ .resource = 1, .part = whole } }, .ok);

    try device.reset();
    _ = try Bus.setCommand(config, f, 0, pci.command.bus_master);
    try pool.free(b);
    try pool.free(memory);
    if (space) |*s| try s.deinit();
    pool.deinit();
    for ([_]Registers{ common, notify }) |r2| try r2.giveBack(dev);
    return all;
}

const driver_image = @embedFile("gpu_driver_elf");
const client_image = @embedFile("gpu_client_elf");
const text_image = @embedFile("gpu_text_elf");

const badge_driver = 1;
const badge_driver_fault = 2;
const badge_client = 3;
const badge_client_fault = 4;

/// Where children's frames are filled (proc.Spawner).
const scratch = 0x5000_4000_0000;

const Clock = struct {
    pub fn ms(_: Clock, n: u64) void {
        pause(n * (second / 1000));
    }
};

fn pause(ticks: u64) void {
    const start = rdtsc();
    while (rdtsc() - start < ticks) asm volatile ("pause");
}

fn hear(ep: caps.Endpoint, badge: Word, label: Word) !void {
    const m = ep.recv();
    if (m.badge == badge and m.info.get_label() == label) return;
    print("expected badge {d} label 0x{x}, got badge {d} label 0x{x}: 0x{x} 0x{x}\n", .{ badge, label, m.badge, m.info.get_label(), caps.getMR(0), caps.getMR(1) });
    return error.WrongMessage;
}

fn expectStatus(what: []const u8, got: Word, want: msgs.Status) void {
    const s: msgs.Status = @fromBackingInt(@intCast(got));
    print("{s}: {s}\n", .{ what, std.enums.tagName(msgs.Status, s) orelse "?" });
    if (s != want) fail("expected {s}", .{@tagName(want)});
}

fn pagesFor(len: usize) usize {
    return (len + dma.page - 1) / dma.page;
}

const Driver = struct {
    process: proc.Process,
    /// Slots with what it was given; once it was stopped, how many of them are
    /// still in use.
    slots: usize,
    memory: dma.Buffer,
    /// The caps by which that is mapped into it.
    memory_pages: [pagesFor(gpu.bytes(msgs.queue_size))]Word,
    notification: caps.Notification,
    interrupt: irq.Interrupt,
};

/// What drivers of the display are made with, one after the other.
const Host = struct {
    dev: *mem.Device,
    vspace: *mem.VSpace,
    config: *Ecam,
    found: *const Found,
    irqs: *irq.Interrupts,
    space: ?*dma.Space,
    pool: *dma.Pool,
    /// The parent's endpoint, and the one the client calls.
    ep: caps.Endpoint,
    service: caps.Endpoint,

    /// Slots in use, but for what stays when a driver goes: paging structures, and
    /// the frames and I/O page tables that the pool and the space keep.
    fn held(h: *const Host, p: *const proc.Process) usize {
        const kept = h.pool.made + if (h.space) |s| s.n_tables else 0;
        var n = h.vspace.objects.slots.used - kept;
        for ([_]*const mem.VSpace{ h.vspace, &p.vspace }) |v| n -= v.pdpts + v.pds + v.pts;
        return n;
    }

    /// The driver gets no cap of the client's buffer, and does not map it.
    fn start(h: *const Host, data: dma.Buffer, crash_at: u64) !Driver {
        const f = h.found.function;
        const objects = h.vspace.objects;
        var spawner: proc.Spawner = .{ .objects = objects, .vspace = h.vspace, .scratch = scratch };
        var d: Driver = undefined;
        d.process = try .create(&spawner, .{ .image = driver_image, .endpoint = h.ep, .badge = badge_driver, .fault_badge = badge_driver_fault, .priority = 100 });
        const p = &d.process;
        const before = h.held(p);
        try p.mapDevice(h.dev, h.found.common, h.found.regions.common.len, msgs.common);
        try p.mapDevice(h.dev, h.found.notify, h.found.regions.notify.len, msgs.notify);
        d.memory = try h.pool.alloc(gpu.bytes(msgs.queue_size), .{ .space = h.space }, .both);
        try h.pool.share(d.memory, &p.vspace, msgs.memory, &d.memory_pages);

        d.notification = .from(try p.make(t.seL4_NotificationObject, 0));
        d.interrupt = try h.irqs.msi(f.address, irq.thisCore(), d.notification, 1);
        try p.give(&spawner, d.notification.any(), msgs.slot_interrupt, t.seL4_CanRead, 0);
        try p.give(&spawner, h.service.any(), msgs.slot_service, t.seL4_CanRead, 0);
        try Bus.setMsix(h.config, f, h.found.msix, .masked);
        h.found.table.maskAll();
        h.found.table.set(0, d.interrupt.message);
        h.found.table.mask(0, false);
        try Bus.setMsix(h.config, f, h.found.msix, .on);

        d.slots = h.held(p) - before;
        try p.start();
        try hear(h.ep, badge_driver, msgs.label_start);
        // The device has been reset, and knows no address of anyone's.
        _ = if (h.space) |s| try s.allow(h.config, f) else try Bus.allowAllMemory(h.config, f);
        const s: msgs.Start = .{
            .memory = d.memory.device,
            .data = data.device,
            .data_len = data.cpu.len,
            .notify_len = h.found.regions.notify.len,
            .notify_step = h.found.regions.notify_step,
            .crash_at = crash_at,
        };
        const names = @typeInfo(msgs.Start).@"struct".field_names;
        inline for (names, 0..) |name, i| caps.setMR(i, @field(s, name));
        caps.reply(caps.message(0, names.len, 0));
        return d;
    }

    /// Stop a driver and its device, and take back all it had. Only the reset makes
    /// sure that the device forgets where the client's buffer is: an IOMMU does not
    /// (user/virtio/gpu.zig), and the driver could say anything.
    fn stop(h: *const Host, d: *Driver) !void {
        const f = h.found.function;
        const before = h.held(&d.process);
        try d.process.stop();
        try Bus.stop(h.config, f, .{ h.found.msix, h.found.table });
        if (!try Bus.reset(h.config, f, Clock{})) return error.NoReset;
        try h.irqs.release(d.interrupt);
        const objects = h.vspace.objects;
        try objects.cnode.revoke(d.notification.cptr(), 64);
        try d.process.vspace.free(d.notification.cptr());
        try h.dev.pieces.giveBack(h.found.common, h.found.regions.common.len);
        try h.dev.pieces.giveBack(h.found.notify, h.found.regions.notify.len);
        try h.pool.unshare(&d.memory_pages);
        if (!try h.pool.takeBack(&.{d.memory}, true)) return error.NotFree;
        d.slots -= before - h.held(&d.process);
        const look = try Registers.map(h.dev, h.found.common, h.found.regions.common.len, 0x5000_1000_0000);
        expectEq("  the device's status, after its reset", @as(*volatile virtio.Common, @ptrCast(@alignCast(look.data))).device_status, 0);
        try look.giveBack(h.dev);
        try d.process.deinit();
    }
};

/// A client draws, by a driver that may crash; then another one goes on. Returns the
/// driver there is in the end. The client's buffer is still attached to the device.
fn session(h: *const Host, data: dma.Buffer, size: gpu.Rectangle, crash: bool) !Driver {
    // Its fourth request is the rectangle.
    var driver = try h.start(data, if (crash) 4 else 0);
    var spawner: proc.Spawner = .{ .objects = h.vspace.objects, .vspace = h.vspace, .scratch = scratch };
    var client: proc.Process = try .create(&spawner, .{ .image = client_image, .endpoint = h.ep, .badge = badge_client, .fault_badge = badge_client_fault, .priority = 90 });
    const pages = Room.client[0..pagesFor(data.cpu.len)];
    try h.pool.share(data, &client.vspace, msgs.data, pages);
    try client.give(&spawner, h.service.any(), msgs.slot_display, t.seL4_CapRights_new(1, 0, 0, 1), 0);
    try client.start();

    try hear(h.ep, badge_client, msgs.label_size);
    expectStatus("a client asks for the size", caps.getMR(0), .ok);
    expectEq("  wide", caps.getMR(1), size.width);
    expectEq("  high", caps.getMR(2), size.height);
    expectStatus("a part, before anything else was shown", caps.getMR(3), .empty);
    caps.reply(caps.message(0, 0, 0));
    if (crash) {
        // Nothing is printed before the device has had time to do what it was told.
        try hear(h.ep, badge_driver_fault, t.seL4_Fault_VMFault);
        const addr = caps.getMR(t.seL4_VMFault_Addr);
        pause(second / 4);
        expectEq("its driver crashes, reading behind its registers, from their end", addr - msgs.common - 4096, 0);
        try h.stop(&driver);
        expectEq("  slots with what it had, still in use", driver.slots, 0);
        // The client waits for an answer nobody will give; started again, it asks
        // again.
        driver = try h.start(data, 0);
        try client.tcb.@"resume"();
    }
    try hear(h.ep, badge_client, msgs.label_shown);
    expectStatus("a picture, and a rectangle of another one", caps.getMR(0), .ok);
    expectEq("  times it had to start over", caps.getMR(1), @intFromBool(crash));
    caps.reply(caps.message(0, 0, 0));
    try hear(h.ep, badge_client, msgs.label_others);
    for ([_][]const u8{
        "the last pixel",
        "no pixels wide",
        "  or high",
        "past the right edge",
        "  the lower one",
        "so far right that the sum wraps",
        "  so far down",
        "right by more than 32 bits have",
        "higher than that",
        "something else",
        "a word too few",
    }, [_]msgs.Status{ .ok, .outside, .outside, .outside, .outside, .outside, .outside, .outside, .outside, .unsupported, .unsupported }, 0..) |what, want, i| expectStatus(what, caps.getMR(i), want);
    caps.reply(caps.message(0, 0, 0));
    try hear(h.ep, badge_client, rt.process.exit_label);
    try client.deinit();
    try h.pool.unshare(pages);
    return driver;
}

/// A terminal writes more than fits (text.zig), in two buffers in turns; its driver
/// crashes on the way.
fn text(h: *const Host, data: dma.Buffer) !void {
    // Its first request is for the size, so this is its fifth frame, in the first
    // buffer. The last one is in the second, so the next driver has to change over.
    var one = try h.start(data, 6);
    var spawner: proc.Spawner = .{ .objects = h.vspace.objects, .vspace = h.vspace, .scratch = scratch };
    var client: proc.Process = try .create(&spawner, .{ .image = text_image, .endpoint = h.ep, .badge = badge_client, .fault_badge = badge_client_fault, .priority = 90 });
    const pages = Room.client[0..pagesFor(data.cpu.len)];
    try h.pool.share(data, &client.vspace, msgs.data, pages);
    try client.give(&spawner, h.service.any(), msgs.slot_display, t.seL4_CapRights_new(1, 0, 0, 1), 0);
    try client.start();
    try hear(h.ep, badge_driver_fault, t.seL4_Fault_VMFault);
    print("a terminal's driver crashes\n", .{});
    try h.stop(&one);
    expectEq("  slots with what it had, still in use", one.slots, 0);
    _ = try h.start(data, 0);
    try client.tcb.@"resume"();
    try hear(h.ep, badge_client, msgs.label_text);
    expectEq("frames the terminal had shown", caps.getMR(0), 12);
    expectEq("  that failed", caps.getMR(1), 0);
    expectStatus("a third buffer", caps.getMR(2), .outside);
    expectStatus("  one with a number of more than 32 bits", caps.getMR(3), .outside);
    caps.reply(caps.message(0, 0, 0));
    try hear(h.ep, badge_client, rt.process.exit_label);
    try client.deinit();
    try h.pool.unshare(pages);
    // The driver and the device stay as they are, for the screen to be looked at.
}

fn processes(dev: *mem.Device, vspace: *mem.VSpace, config: *Ecam, found: *const Found, size: gpu.Rectangle, iommu: ?*dma.Iommu) !void {
    const objects = vspace.objects;
    var io_bits: [32]u64 = undefined;
    var io_tables: [16]Word = undefined;
    var space: ?dma.Space = if (iommu) |x| try .init(x, found.function.requester, 0x10_0000, &io_bits, &Room.io_frames, &io_tables) else null;
    var bits: [32]u64 = undefined;
    var pool: dma.Pool = try .init(vspace, 23, 0x5000_2000_0000, &bits, &Room.frames);
    var irqs: irq.Interrupts = .{ .objects = objects };
    const h: Host = .{
        .dev = dev,
        .vspace = vspace,
        .config = config,
        .found = found,
        .irqs = &irqs,
        .space = if (space) |*s| s else null,
        .pool = &pool,
        .ep = .from(try objects.alloc(t.seL4_EndpointObject, 0)),
        .service = .from(try objects.alloc(t.seL4_EndpointObject, 0)),
    };
    if (options.text) return text(&h, try pool.alloc(2 * msgs.frameBytes(size.width, size.height), .{ .space = h.space }, .read));
    const len = msgs.bytes(size.width, size.height);

    const old = try pool.alloc(len, .{ .space = h.space }, .read);
    var driver = try session(&h, old, size, false);
    print("the driver is stopped\n", .{});
    try h.stop(&driver);
    expectEq("  slots with what it had, still in use", driver.slots, 0);
    if (!try pool.takeBack(&.{old}, true)) return error.NotFree;
    expectEq("  pages still in use", pool.range.used, 0);

    // Some of that memory for something else, and the rest for the next buffer.
    const other = try pool.alloc(16 * dma.page, .{}, .both);
    expectEq("memory that was the client's: its first page, now", other.first, old.first);
    @memset(other.cpu, 0xa5);
    const data = try pool.alloc(len, .{ .space = h.space }, .read);
    print("again, from the start\n", .{});
    _ = try session(&h, data, size, true);
    expectEq("bytes that changed in the memory for something else", other.cpu.len - std.mem.count(u8, @volatileCast(other.cpu), "\xa5"), 0);
    // The driver and the device stay as they are, for the screen to be looked at.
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
    const size = try display(&dev, &vspace, &config, &found, iommu);
    try processes(&dev, &vspace, &config, &found, size, iommu);
}

pub fn main(bi: *const t.seL4_BootInfo) void {
    const mhz: u64 = if (extra(bi, t.SEL4_BOOTINFO_HEADER_X86_TSC_FREQ)) |b| std.mem.readInt(u32, b[0..4], .little) else 3000;
    second = mhz * 1_000_000;
    print("ZEL4-GPU-BEGIN\n", .{});
    run(bi) catch |e| fail("error.{s}", .{@errorName(e)});
    print("ZEL4-GPU-END failures={d}\n", .{failures});
    if (failures == 0) print("ZEL4-GPU-OK\n", .{});
}

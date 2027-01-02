// SPDX-License-Identifier: BSD-2-Clause
//
// M14: drivers for disks.
//   Step 1, virtio (user/virtio): it reads QEMU's virtio-blk, whose image
//   tools/diskimg writes, by polling, and has it answer what it can't do.
//   Where there is an IOMMU, the disk reaches the buffers it was given only.
//   Step 2, a driver in a process (driver.zig), and its client (client.zig),
//   which has nothing of the disk. The first driver has the disk write where
//   it may not, and crashes with a request under way; the disk is reset and
//   goes to a second one, and the client goes on.
//   Step 3, NVMe (user/nvme, nvme_driver.zig): the same with QEMU's nvme, which
//   the firmware left on. The client is the same one. One of its sectors can't
//   be read.
//
// It takes the first disk of each kind there is and will write to it: it is for
// QEMU, with an image that nobody needs, and never goes on the USB stick.
// Marker ZEL4-DISK-OK.

const std = @import("std");
const sel4 = @import("sel4");
const cast = sel4.cast;
const rt = @import("rt");
const mem = @import("mem");
const pci = @import("pci");
const dma = @import("dma");
const virtio = @import("virtio");
const nvme = @import("nvme");
const pattern = @import("pattern.zig");
const device = @import("device.zig");
const msgs = device.msgs;
const irq = @import("irq");
const host = @import("host");
const proc = @import("proc");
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
fn expectSays(what: []const u8, d: anytype, token: u16, want: virtio.blk.Status) !void {
    const a = try answer(d);
    if (a.token != token) return error.OtherToken;
    print("{s}: {s}\n", .{ what, @tagName(a.status) });
    if (a.status != want) fail("expected {s}", .{@tagName(want)});
}

const Registers = device.Registers;
const Found = device.Found;
const Target = device.Target;
const Host = device.Host;
const Clock = device.Clock;
const pagesFor = device.pagesFor;
const pause = device.pause;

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

/// The machine, and what is made of its memory.
var machine: host.Machine = undefined;
const Ecam = host.Ecam;
const Bus = host.Bus;

const Disk = virtio.blk.Disk(16);
const queue_size = 16;

/// The next answer. A disk that says nothing for ten seconds has failed.
fn answer(d: anytype) !virtio.blk.Answer {
    const start = rdtsc();
    while (rdtsc() - start < 10 * second) {
        // Both kinds of disk have these names.
        if (try d.take()) |a| return .{ .token = a.token, .status = std.meta.stringToEnum(virtio.blk.Status, @tagName(a.status)).? };
        asm volatile ("pause");
    }
    return error.NoAnswer;
}

fn reading(d: anytype, pool: *dma.Pool, to: dma.Device) !void {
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

const each = 8;

/// All of the disk, with as many requests under way as fit in the queue. As
/// many sectors as `lost` are in requests that fail.
fn all(d: anytype, pool: *dma.Pool, to: dma.Device, comptime most: usize, lost: u64) !void {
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
    expectEq("  sectors that are what the image has", good, pattern.sectors - lost);
}

fn expectFull(d: anytype, data: u64) void {
    if (d.read(0, 1, data)) |_| fail("room for one more", .{}) else |e| if (e != error.Full) fail("error.{s}", .{@errorName(e)});
}

fn disk(dev: *mem.Device, vspace: *mem.VSpace, config: *Ecam, found: *const Found, iommu: ?*dma.Iommu) !void {
    const f = found.function;
    const common = try Registers.map(dev, found.common, found.regions.common.len, 0x5000_1000_0000);
    const notify = try Registers.map(dev, found.notify, found.regions.notify.len, 0x5000_1100_0000);
    const own = try Registers.map(dev, found.own, found.own_len, 0x5000_1200_0000);
    const registers: virtio.Device = .{
        .common = @ptrCast(@alignCast(common.data)),
        .notify = notify.data,
        .notify_step = found.regions.notify_step,
    };

    var io_bits: [1]u64 = undefined;
    var io_frames: [64]Word = undefined;
    var io_tables: [8]Word = undefined;
    var space: ?dma.Space = if (iommu) |x| try .init(x, f.requester, 0x10_0000, &io_bits, &io_frames, &io_tables) else null;
    const to: dma.Device = .{ .space = if (space) |*s| s else null };
    var bits: [1]u64 = undefined;
    var frames: [64]Word = undefined;
    var pool: dma.Pool = try .init(vspace, 18, 0x5000_2000_0000, &bits, &frames);

    const memory = try pool.alloc(virtio.blk.bytes(queue_size), to, .both);
    // Whatever the firmware had it do, before it may.
    try registers.reset();
    _ = if (space) |*s| try s.allow(config, f) else try Bus.allowAllMemory(config, f);
    var d: Disk = try .init(registers, own.data, memory.cpu, memory.device, queue_size, virtio.no_vector);
    try reading(&d, &pool, to);
    // A request has three entries.
    try all(&d, &pool, to, queue_size / 3, 0);

    // Once more from the start, with a request under way.
    const b = try pool.alloc(dma.page, to, .write);
    _ = try d.read(0, 8, b.device);
    d = try .init(registers, own.data, memory.cpu, memory.device, queue_size, virtio.no_vector);
    @memset(b.cpu, 0xaa);
    try expectSays("after a reset, a sector", &d, try d.read(5, 1, b.device), .ok);
    expectEq("  is what the image has", @intFromBool(pattern.holds(b.cpu[0..512], 5)), 1);
    if (space != null) try blocked(&d, &pool, b);

    try registers.reset();
    _ = try Bus.setCommand(config, f, 0, pci.command.bus_master);
    try pool.free(b);
    try pool.free(memory);
    if (space) |*s| try s.deinit();
    pool.deinit();
    for ([_]Registers{ common, notify, own }) |r| try r.giveBack(dev);
}

/// Several under way at once that each need a list of pages.
fn longOnes(d: *nvme.Disk(queue_size), pool: *dma.Pool, to: dma.Device) !void {
    const count = 5 * dma.page / 512;
    var buffers: [6]dma.Buffer = undefined;
    for (&buffers) |*b| {
        b.* = try pool.alloc(5 * dma.page, to, .write);
        @memset(b.cpu, 0xaa);
    }
    for (buffers, 0..) |b, i| _ = try d.read(100 * i, count, b.device);
    var good: u64 = 0;
    for (buffers) |_| good += @intFromBool((try answer(d)).status == .ok);
    expectEq("six at once, of five pages each: ok", good, buffers.len);
    good = 0;
    for (buffers, 0..) |b, i| good += @intFromBool(pattern.holds(b.cpu, 100 * i));
    expectEq("  are what the image has", good, buffers.len);
    for (buffers) |b| try pool.free(b);
}

/// The first NVMe disk, driven from here as the firmware left it.
fn controller(dev: *mem.Device, vspace: *mem.VSpace, config: *Ecam, target: *const Target, iommu: ?*dma.Iommu) !void {
    const f = target.function;
    const registers = try target.look(dev);
    expectEq("the firmware left the controller on", @intFromBool(nvme.isOn(registers.data)), 1);

    var io_bits: [1]u64 = undefined;
    var io_frames: [64]Word = undefined;
    var io_tables: [8]Word = undefined;
    var space: ?dma.Space = if (iommu) |x| try .init(x, f.requester, 0x10_0000, &io_bits, &io_frames, &io_tables) else null;
    const to: dma.Device = .{ .space = if (space) |*s| s else null };
    var bits: [1]u64 = undefined;
    var frames: [64]Word = undefined;
    var pool: dma.Pool = try .init(vspace, 18, 0x5000_2000_0000, &bits, &frames);

    const memory = try pool.alloc(nvme.bytes, to, .both);
    _ = if (space) |*s| try s.allow(config, f) else try Bus.allowAllMemory(config, f);
    var d: nvme.Disk(queue_size) = try .init(registers.data, @alignCast(memory.cpu), memory.device, queue_size, 0);
    try reading(&d, &pool, to);
    // Five pages: a command has room for two, and the rest go in a list.
    const b = try pool.alloc(5 * dma.page, to, .write);
    @memset(b.cpu, 0xaa);
    try expectSays("32 sectors on five pages", &d, try d.read(2000, 32, b.device + 512), .ok);
    expectEq("  are what the image has", @intFromBool(pattern.holds(b.cpu[512..][0 .. 32 * 512], 2000)), 1);
    expectEq("  nothing was written beside them", std.mem.count(u8, @volatileCast(b.cpu[0..512]), "\xaa") + std.mem.count(u8, @volatileCast(b.cpu[33 * 512 ..]), "\xaa"), b.cpu.len - 32 * 512);
    try longOnes(&d, &pool, to);
    try expectSays("a sector that can't be read", &d, try d.read(pattern.unreadable, 1, b.device), .io_error);
    try all(&d, &pool, to, queue_size - 1, each);

    // Once more from the start, with a request under way.
    _ = try d.read(0, 8, b.device);
    d = try .init(registers.data, @alignCast(memory.cpu), memory.device, queue_size, 0);
    @memset(b.cpu, 0xaa);
    try expectSays("started again, a sector", &d, try d.read(5, 1, b.device), .ok);
    expectEq("  is what the image has", @intFromBool(pattern.holds(b.cpu[0..512], 5)), 1);
    if (space != null) try blocked(&d, &pool, b);

    // It is on, with queues in this memory, until it is reset.
    _ = try Bus.setCommand(config, f, 0, pci.command.bus_master);
    if (!try Bus.reset(config, f, Clock{})) return error.NoReset;
    expectEq("on after a reset", @intFromBool(nvme.isOn(registers.data)), 0);
    try pool.free(b);
    try pool.free(memory);
    if (space) |*s| try s.deinit();
    pool.deinit();
    try registers.giveBack(dev);
}

// ---- a driver in a process ----

const driver_image = @embedFile("disk_driver_elf");
const nvme_driver_image = @embedFile("disk_nvme_driver_elf");
const client_image = @embedFile("disk_client_elf");

/// Whose messages these are, by their badges.
const badge_driver = 1;
const badge_driver_fault = 2;
const badge_client = 3;
const badge_client_fault = 4;

/// Where Host.run hears a driver.
const Ear = struct {
    ep: caps.Endpoint,

    pub fn expect(e: Ear, badge: Word, label: Word) !void {
        try hear(e.ep, badge, label);
    }
};

/// The next message, which must be this one.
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

fn processes(dev: *mem.Device, vspace: *mem.VSpace, config: *Ecam, target: *const Target, iommu: ?*dma.Iommu) !void {
    const objects = vspace.objects;
    const f = target.function;

    var io_bits: [1]u64 = undefined;
    var io_frames: [64]Word = undefined;
    var io_tables: [8]Word = undefined;
    var space: ?dma.Space = if (iommu) |x| try .init(x, f.requester, 0x10_0000, &io_bits, &io_frames, &io_tables) else null;
    var bits: [1]u64 = undefined;
    var frames: [64]Word = undefined;
    var pool: dma.Pool = try .init(vspace, 18, 0x5000_2100_0000, &bits, &frames);
    var irqs: irq.Interrupts = .{ .objects = objects };
    // A page that neither the driver nor the disk is given.
    const ours = try pool.alloc(dma.page, .{}, .both);
    @memset(ours.cpu, 0x5a);

    const ep: caps.Endpoint = .from(try objects.alloc(t.seL4_EndpointObject, 0));
    const service: caps.Endpoint = .from(try objects.alloc(t.seL4_EndpointObject, 0));
    const ear: Ear = .{ .ep = ep };
    var h: Host = .{
        .dev = dev,
        .vspace = vspace,
        .config = config,
        .target = target,
        .irqs = &irqs,
        .space = if (space) |*s| s else null,
        .pool = &pool,
        .data = undefined,
    };
    h.data = try pool.alloc(msgs.data_len, .{ .space = h.space }, .both);

    const options: device.Options = .{
        .image = if (target.kind == .virtio) driver_image else nvme_driver_image,
        .endpoint = ep,
        .badge = badge_driver,
        .fault_badge = badge_driver_fault,
        .priority = 100,
        .service = service,
    };
    // The client's third request is the write.
    var one = try h.start(options);
    try h.run(&one, ear, badge_driver, .{ .at = 3, .target = ours.device });
    var spawner: proc.Spawner = .{ .objects = objects, .vspace = vspace, .scratch = host.scratch };
    var client: proc.Process = try .create(&spawner, .{ .image = client_image, .endpoint = ep, .badge = badge_client, .fault_badge = badge_client_fault, .priority = 90 });
    var client_pages: [pagesFor(msgs.data_len)]Word = undefined;
    try pool.share(h.data, &client.vspace, msgs.data, &client_pages);
    try client.give(&spawner, service.any(), msgs.slot_disk, t.seL4_CapRights_new(1, 0, 0, 1), 0);
    try client.start();

    try hear(ep, badge_client, msgs.label_size);
    expectStatus("a client asks for the size", caps.getMR(0), .ok);
    expectEq("  sectors", caps.getMR(1), pattern.sectors);
    caps.reply(caps.message(0, 0, 0));
    try hear(ep, badge_client, msgs.label_read);
    expectStatus("it reads", caps.getMR(0), .ok);
    expectEq("  sectors that are what the image has", caps.getMR(1), msgs.read_count);
    caps.reply(caps.message(0, 0, 0));

    // It writes, and its driver crashes. Nothing is printed before the disk has
    // had time to do what it was told.
    try hear(ep, badge_driver_fault, t.seL4_Fault_VMFault);
    const addr = caps.getMR(t.seL4_VMFault_Addr);
    pause(second / 4);
    try h.stop(&one);
    expectEq("its driver crashes, reading behind its registers, from their end", addr - msgs.common - target.parts[0].len, 0);
    expectEq("  slots with what it had, still in use", one.slots, 0);
    // Before the disk may be a bus master again: its next driver resets it too,
    // but by then it is one.
    const look = try target.look(dev);
    expectEq("  the disk's status, after its reset", target.state(look), 0);
    try look.giveBack(dev);
    expectEq("  the disk wrote to a page of ours, as it was told", @intFromBool(pattern.holds(ours.cpu[0..msgs.sector], 0)), @intFromBool(iommu == null));
    const rest = ours.cpu[if (iommu == null) msgs.sector else 0..];
    expectEq("  bytes of it that changed else", rest.len - std.mem.count(u8, @volatileCast(rest), "\x5a"), 0);

    // Another one. The client waits for an answer nobody will give; started
    // again, it asks again.
    var two = try h.start(options);
    try h.run(&two, ear, badge_driver, .{});
    try client.tcb.@"resume"();
    try hear(ep, badge_client, msgs.label_written);
    expectStatus("with another driver, the client's write", caps.getMR(0), .ok);
    expectStatus("  and it reads again", caps.getMR(1), .ok);
    expectEq("  sectors that are what it wrote", caps.getMR(2), msgs.write_count);
    expectEq("  sectors beside them, what the image has", caps.getMR(3), msgs.read_count - msgs.write_count);
    caps.reply(caps.message(0, 0, 0));
    try hear(ep, badge_client, msgs.label_refused);
    for ([_][]const u8{
        "the last sector, to the end of the buffer",
        "one more",
        "writing behind the last",
        "none",
        "past the end of the buffer by a byte",
        "  by a sector",
        "so many that the length wraps",
        "so far in the buffer that the sum wraps",
        "something else",
    }, [_]msgs.Status{ .ok, .outside_disk, .outside_disk, .outside_disk, .outside_buffer, .outside_buffer, .outside_buffer, .outside_buffer, .unsupported }, 0..) |what, want, i| expectStatus(what, caps.getMR(i), want);
    caps.reply(caps.message(0, 0, 0));
    try hear(ep, badge_client, msgs.label_unreadable);
    // Only that disk has one.
    expectStatus("a sector that some disks can't read", caps.getMR(0), if (target.kind == .nvme) .io_error else .ok);
    expectStatus("  the one before it", caps.getMR(1), .ok);
    caps.reply(caps.message(0, 0, 0));
    try hear(ep, badge_client, msgs.label_flushed);
    expectStatus("a flush", caps.getMR(0), .ok);
    caps.reply(caps.message(0, 0, 0));
    try hear(ep, badge_client, rt.process.exit_label);
    try client.deinit();
    try h.stop(&two);
    expectEq("the second driver stopped: slots with what it had", two.slots, 0);
    expectEq("  pages of its own still in use", pool.range.used - pagesFor(msgs.data_len) - 1, 0);

    try pool.unshare(&client_pages);
    try pool.free(h.data);
    try pool.free(ours);
    if (space) |*s| try s.deinit();
    pool.deinit();
    expectEq("  registers someone still has", dev.pieces.countTaken(), 0);
    if (iommu) |x| expectEq("  requester IDs still taken", x.ids.count(), 0);
}

/// Data to where the disk may not write. It is the memory that tells.
fn blocked(d: anytype, pool: *dma.Pool, b: dma.Buffer) !void {
    @memset(b.cpu, 0xaa);
    _ = try d.read(5, 1, pool.range.address(b.first));
    const start = rdtsc();
    while (rdtsc() - start < second / 4) asm volatile ("pause");
    expectEq("a sector to a physical address: bytes that arrived", b.cpu.len - std.mem.count(u8, @volatileCast(b.cpu), "\xaa"), 0);
}

fn run(bi: *const t.seL4_BootInfo) !void {
    try machine.init(bi);
    const config = &machine.config;
    const iommu = machine.iommu();

    const disks = [2]?pci.Function{ try device.find(config, .virtio), try device.find(config, .nvme) };
    const f = disks[0] orelse return error.NoDisk;
    print("a virtio disk, {s} an IOMMU\n", .{if (iommu == null) "without" else "behind"});
    const found: Found = try .get(&machine.dev, config, f, iommu != null);
    try disk(&machine.dev, &machine.vspace, config, &found, iommu);
    try processes(&machine.dev, &machine.vspace, config, &.ofVirtio(&found), iommu);

    const g = disks[1] orelse return error.NoNvme;
    print("an NVMe disk, {s} an IOMMU\n", .{if (iommu == null) "without" else "behind"});
    const target: Target = try .ofNvme(&machine.dev, config, g);
    try controller(&machine.dev, &machine.vspace, config, &target, iommu);
    try processes(&machine.dev, &machine.vspace, config, &target, iommu);
}

pub fn main(bi: *const t.seL4_BootInfo) void {
    const mhz = host.mhz(bi);
    second = mhz * 1_000_000;
    device.second = second;
    print("ZEL4-DISK-BEGIN\n", .{});
    run(bi) catch |e| fail("error.{s}", .{@errorName(e)});
    print("ZEL4-DISK-END failures={d}\n", .{failures});
    if (failures == 0) print("ZEL4-DISK-OK\n", .{});
}

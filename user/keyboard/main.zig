// SPDX-License-Identifier: BSD-2-Clause
//
// M20: a USB keyboard, on real machines too.
//   Step 1, the controllers (user/xhci): each of the xHCI kind that the machine
//   has is taken over from the firmware, stopped, reset and started, answers
//   commands that do nothing, and says what is in its ports. In the end it is
//   stopped.
//   Step 2, the keyboards: each device in those ports is asked what it is, and
//   the keyboards are set up. Others are left alone after that, and those
//   of USB 3's speeds from the start.
//   Step 3, the keys: their reports come by interrupt, and are told as keys that go
//   down and up, whichever keyboard they are from: the first one may be a receiver
//   that nobody uses. In QEMU each key is asked for (tools/qemu-check presses them);
//   then, and built with `paged`, a line is to be typed, and a key to be held.
//   Step 4, processes: each controller's driver is one (driver.zig), which does
//   all that was said above but the first and the last, and the keys go to
//   another (client.zig), which has nothing of the controllers. While a key is held
//   its driver is stopped, and another one takes its place. In QEMU the first ones
//   also have the keyboard write where they may not, which an IOMMU stops.
//
// What is left here: finding the controllers, taking them from the firmware and
// resetting them, also after a driver, their interrupts, which registers and which
// memory a driver gets, and the MSI-X table, which none gets.
//
// On the USB stick it takes over the controller that the stick is on: all that
// was on it is in memory by then. Built with `paged`, it waits after each page
// of output, for a photograph; what matters most is said again at the end.
// Marker ZEL4-KEYBOARD-OK, also without a controller.

const std = @import("std");
const sel4 = @import("sel4");
const cast = sel4.cast;
const rt = @import("rt");
const pci = @import("pci");
const dma = @import("dma");
const host = @import("host");
const proc = @import("proc");
const msgs = @import("protocol.zig");
const common = @import("common.zig");
const controllers = @import("controller.zig");
const Controller = controllers.Controller;
const xhci = @import("xhci");
const options = @import("options");
const caps = sel4.caps;
const t = sel4.types;
const Word = caps.Word;

const usb = xhci.usb;
const print = common.print;
const fail = common.fail;

pub const panic = rt.panic;
/// A driver is started from deep inside, and the IOMMU's list of IDs is on it.
pub const rt_stack_size: usize = 1024 * 1024;

comptime {
    _ = rt;
}

fn expectEq(what: []const u8, got: u64, want: u64) void {
    print("{s}: {d}\n", .{ what, got });
    if (got != want) fail("expected {d}", .{want});
}

/// The machine, and what is made of its memory.
var machine: host.Machine = undefined;
const Bus = host.Bus;

const driver_image = @embedFile("keyboard_driver_elf");
const client_image = @embedFile("keyboard_client_elf");

const most_controllers = msgs.most_drivers;
var machines: [most_controllers]Machine = undefined;
/// The drivers', and the client's, which wait for each other by yielding.
const priority = 100;

/// What everything is made from, and who is told what.
const Host = struct {
    /// This one's, and the one that the drivers send keys to.
    ep: caps.Endpoint,
    keys: caps.Endpoint,
    troubles: Troubles = .{},

    /// The next message, but for those of trouble, which are counted.
    fn hear(h: *Host) caps.Received {
        while (true) {
            const m = h.ep.recv();
            if (m.info.get_label() != msgs.label_trouble) return m;
            h.troubles.add(@fromBackingInt(caps.getMR(0)), caps.getMR(1));
            caps.reply(caps.message(0, 0, 0));
        }
    }

    /// The next message, which must be this one.
    pub fn expect(h: *Host, badge: Word, label: Word) !void {
        const m = h.hear();
        if (m.badge == badge and m.info.get_label() == label) return;
        other(m);
        return error.WrongMessage;
    }

    fn other(m: caps.Received) void {
        fail("badge {d}, label 0x{x}: 0x{x} 0x{x} 0x{x}", .{ m.badge, m.info.get_label(), caps.getMR(0), caps.getMR(1), caps.getMR(2) });
    }
};

/// Badges on the parent's endpoint: of a driver, which has its number, and its
/// faults; and of the client.
fn badgeOf(number: usize) Word {
    return 2 * number + 1;
}
const badge_client = badgeOf(most_controllers);

const Troubles = struct {
    short: usize = 0,
    restarted: usize = 0,
    too_many: usize = 0,
    gone: usize = 0,
    failed: usize = 0,

    fn add(x: *Troubles, what: msgs.Trouble, code: u64) void {
        switch (what) {
            inline .short, .restarted, .too_many, .gone, .failed => |w| @field(x, @tagName(w)) += 1,
            // In the output, as it may be why no more keys come.
            .broken => fail("a driver can't go on, error {d}", .{code}),
            _ => fail("trouble {d}", .{@backingInt(what)}),
        }
    }
};

/// What the last lines say, so that one photograph has it.
const Summary = struct {
    controllers: usize = 0,
    started: usize = 0,
    devices: usize = 0,
    keyboards: usize = 0,
    troubles: Troubles = .{},
    done: ?msgs.Done = null,
    replaced: bool = false,
    list: [most_controllers]About = undefined,

    const About = struct {
        function: pci.Function,
        about: ?xhci.About = null,
        firmware: ?xhci.Firmware = null,
        keyboards: [msgs.most_keyboards]msgs.Keyboard = undefined,
        set_up: usize = 0,
        /// Keys that went down on each.
        keys: [msgs.most_keyboards]u64 = @splat(0),
    };
};

/// A controller, its driver while it has one, and what is said of both.
const Machine = struct {
    c: Controller,
    says: *Summary.About,
    /// A page that no driver is given, nor its controller.
    ours: dma.Buffer,
    target: u64,

    fn prepare(m: *Machine) !void {
        try m.c.prepare(&machine);
        m.ours = try m.c.pool.alloc(dma.page, .{}, .both);
        @memset(m.ours.cpu, 0x5a);
    }

    fn finish(m: *Machine) !void {
        try m.c.pool.free(m.ours);
        expectEq("  pages still in use", m.c.pool.range.used, 0);
        try m.c.finish();
    }

    /// A driver, and wait until it listens. If this fails there is none.
    fn start(m: *Machine, h: *Host, first: bool) !msgs.Ready {
        const number = m.c.number;
        try m.c.start(&machine, .{
            .image = driver_image,
            .endpoint = h.ep,
            .badge = badgeOf(number),
            .fault_badge = badgeOf(number) + 1,
            .priority = priority,
            // To send keys, and no more: not to be answered either.
            .gives = &.{.{ .slot = msgs.slot_client, .cap = h.keys.any(), .rights = t.seL4_CanWrite, .badge = number + 1 }},
        });
        return m.run(h, first) catch |e| {
            try m.stop();
            return e;
        };
    }

    fn run(m: *Machine, h: *Host, first: bool) !msgs.Ready {
        m.target = if (first and !options.paged) m.ours.device else 0;
        const found = try m.c.run(&machine, h, badgeOf(m.c.number), .{
            .ticks = common.ticks,
            .paged = common.paged,
            .lines = common.lines,
            .quiet = !first,
            .target = m.target,
        });
        common.lines = found.ready.lines;
        common.failures += found.ready.failures;
        m.says.set_up = found.ready.set_up;
        m.says.keyboards = found.keyboards;
        return found.ready;
    }

    fn stop(m: *Machine) !void {
        try m.c.stop(&machine);
    }

    /// What the first driver had the keyboard write into our page.
    fn stray(m: *Machine) void {
        if (m.target == 0 or m.says.set_up == 0) return;
        const changed = m.ours.cpu.len - std.mem.count(u8, @volatileCast(m.ours.cpu), "\x5a");
        expectEq("  bytes its first driver had written where it may not", changed, if (m.c.space == null) usb.About.bytes else 0);
        @memset(m.ours.cpu, 0x5a);
        m.target = 0;
    }
};

/// The client gets the keys of all keyboards, until it is through.
fn typing(h: *Host, all: []Machine, sum: *Summary) !void {
    var spawner = machine.spawner();
    var client: proc.Process = try .create(&spawner, .{
        .image = client_image,
        .endpoint = h.ep,
        .badge = badge_client,
        .fault_badge = badge_client + 1,
        .priority = priority,
        .arg = common.ticks << 1 | @intFromBool(!options.paged),
    });
    try client.give(&spawner, h.keys.any(), msgs.slot_keys, t.seL4_CanRead, 0);
    try client.start();
    defer client.deinit() catch |e| fail("the client: error.{s}", .{@errorName(e)});
    while (true) {
        const m = h.hear();
        if (m.badge != badge_client) {
            Host.other(m);
            if (m.badge == badge_client + 1) return error.ClientFailed;
            // A driver's fault. The others go on, and the client does not wait forever.
            continue;
        }
        switch (m.info.get_label()) {
            msgs.label_held => {
                const which = caps.getMR(0);
                if (all.len <= which or sum.replaced) return error.BadMessage;
                sum.replaced = true;
                try replace(h, &all[which]);
            },
            msgs.label_done => {
                sum.done = common.get(msgs.Done, 0);
                for (all) |*x| for (&x.says.keys, 0..) |*k, i| {
                    k.* = caps.getMR(common.words(msgs.Done) + x.c.number * msgs.most_keyboards + i);
                };
                return;
            },
            else => {
                Host.other(m);
                return error.WrongMessage;
            },
        }
    }
}

/// Another driver for a controller whose first one has a key that is down. The
/// client waits for its first message meanwhile, and prints nothing.
fn replace(h: *Host, m: *Machine) !void {
    const had = m.says.set_up;
    try m.stop();
    m.c.name();
    print("its driver was stopped\n", .{});
    m.stray();
    const ready = try m.start(h, false);
    expectEq("  another one has started; keyboards it found", ready.set_up, had);
}

/// A driver for a controller, which goes on until it is stopped.
fn controller(m: *Machine, h: *Host, sum: *Summary) !void {
    {
        defer if (m.c.known) {
            m.says.about = m.c.about;
            m.says.firmware = m.c.firmware;
        };
        try m.c.find(&machine);
    }
    try m.prepare();
    const ready = m.start(h, true) catch |e| {
        m.finish() catch |x| fail("error.{s}", .{@errorName(x)});
        return e;
    };
    sum.started += ready.started;
    sum.devices += ready.devices;
    sum.keyboards += ready.keyboards;
}

fn run(bi: *const t.seL4_BootInfo) !Summary {
    try machine.init(bi);
    const config = &machine.config;
    const iommu = machine.iommu();

    var h: Host = .{
        .ep = .from(try machine.objects.alloc(t.seL4_EndpointObject, 0)),
        .keys = .from(try machine.objects.alloc(t.seL4_EndpointObject, 0)),
    };
    var sum: Summary = .{};
    var working: usize = 0;
    var walk: Bus.Walk = .init(config);
    while (try walk.next()) |f| {
        if (f.class != xhci.class) continue;
        sum.controllers += 1;
        print("controller {x:0>2}:{x:0>2}.{d}, {x:0>4}:{x:0>4}, {s} an IOMMU\n", .{ f.address.bus, f.address.dev, f.address.func, f.vendor, f.device, if (iommu == null) "without" else "behind" });
        if (most_controllers < sum.controllers) {
            fail("one more than there is room for, left alone", .{});
            continue;
        }
        const says = &sum.list[sum.controllers - 1];
        says.* = .{ .function = f };
        // The next one may still do.
        const m = &machines[working];
        m.c.number = working;
        m.c.f = f;
        m.says = says;
        m.c.has_driver = false;
        controller(m, &h, &sum) catch |e| {
            fail("error.{s}", .{@errorName(e)});
            continue;
        };
        working += 1;
    }
    const all = machines[0..working];
    // All of them work by now: any keyboard will do.
    var any = false;
    for (all) |*m| any = any or m.says.set_up != 0;
    if (any) {
        // No pause may come while a key is held.
        common.lines = 0;
        typing(&h, all, &sum) catch |e| fail("error.{s}", .{@errorName(e)});
        // What is said from here on has to be in one photograph.
        common.lines = 0;
    }
    for (all) |*m| {
        const had = m.c.has_driver;
        m.stop() catch |e| {
            // Its memory may still be the controller's.
            fail("error.{s}", .{@errorName(e)});
            continue;
        };
        m.c.name();
        print("{s}\n", .{if (had) "stopped again" else "it had no driver any more"});
        m.stray();
        m.finish() catch |e| fail("error.{s}", .{@errorName(e)});
    }
    if (sum.controllers != 0) expectEq("registers someone still has", machine.dev.pieces.countTaken(), 0);
    if (iommu) |x| expectEq("requester IDs still taken", x.ids.count(), 0);
    sum.troubles = h.troubles;
    return sum;
}

/// What the client says of it all.
fn judge(sum: *const Summary) void {
    const d = sum.done orelse return;
    if (d.bad + d.odd != 0) fail("{d} messages that were none, {d} keys that were down already, or not", .{ d.bad, d.odd });
    const q = sum.troubles;
    if (q.failed != 0) fail("{d} keyboards failed", .{q.failed});
    if (!options.paged and q.short + q.restarted + q.gone != 0) fail("{d} reports too short, stopped {d} times, {d} keyboards gone", .{ q.short, q.restarted, q.gone });
    // On a real machine there may be nobody to type.
    if (d.line == @backingInt(msgs.Line.nothing)) {
        if (!options.paged) fail("no line was typed", .{});
        return;
    }
    if (d.line != @backingInt(msgs.Line.right)) fail("the line was not typed", .{});
    if (!sum.replaced) fail("no key was held", .{});
    if (sum.replaced and d.released == 0) fail("no key was down when its driver was stopped", .{});
}

pub fn main(bi: *const t.seL4_BootInfo) void {
    const mhz = host.mhz(bi);
    common.ticks = mhz * 1000;
    common.paged = options.paged;
    print("ZEL4-KEYBOARD-BEGIN\n", .{});
    const sum: Summary = run(bi) catch |e| sum: {
        fail("error.{s}", .{@errorName(e)});
        break :sum .{};
    };
    judge(&sum);
    for (sum.list[0..@min(sum.controllers, sum.list.len)]) |*x| {
        const a = x.function.address;
        print("{x:0>2}:{x:0>2}.{d}, {x:0>4}:{x:0>4}: ", .{ a.bus, a.dev, a.func, x.function.vendor, x.function.device });
        if (x.about) |y| print("contexts of {d} bytes, {d} pages for itself", .{ @as(u32, if (y.wide_contexts) 64 else 32), y.scratch });
        if (x.firmware) |y| print(", the firmware {s}", .{controllers.textOf(y)});
        print("\n", .{});
        for (x.keyboards[0..x.set_up], x.keys[0..x.set_up]) |y, keys| {
            const speed: usb.Speed = @fromBackingInt(@as(u4, @truncate(y.speed)));
            print("  keyboard {x:0>4}:{x:0>4} in port {d}, {s}, endpoint 0 of {d} bytes: {d} keys\n", .{ y.vendor, y.product, y.port, speed.text(), y.first_packet, keys });
            print("  configuration {d}, interface {d}, endpoint {x:0>2} of {d} bytes, interval {d}\n", .{ y.configuration, y.interface, y.endpoint, y.packet, y.interval });
        }
    }
    const q = sum.troubles;
    // How often a keyboard says that is the host's business.
    if (options.paged) print("reports too short: {d}; too many keys: {d}; stopped: {d} times; keyboards gone: {d}, failed: {d}\n", .{ q.short, q.too_many, q.restarted, q.gone, q.failed });
    if (sum.done) |d| {
        print("the line: {s}; held: told again {d} times", .{ switch (@as(msgs.Line, @fromBackingInt(d.line))) {
            .nothing => "NOTHING WAS TYPED",
            .wrong => "wrong",
            .right => "right",
            _ => "?",
        }, d.repeated });
        if (options.paged) print(", first after {d} ms, ten in {d} ms", .{ d.delay_ms, d.ten_ms });
        print("\nits driver replaced: {s}; keys let go then: {d}; lines after that: {d}, with {d} characters\n", .{ if (sum.replaced) "yes" else "no", d.released, d.lines, d.characters });
    }
    print("USB controllers: {d}, started: {d}, ports with a device: {d}, keyboards: {d}\n", .{ sum.controllers, sum.started, sum.devices, sum.keyboards });
    print("ZEL4-KEYBOARD-END failures={d}\n", .{common.failures});
    if (common.failures == 0) print("ZEL4-KEYBOARD-OK\n", .{});
}

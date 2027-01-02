// SPDX-License-Identifier: BSD-2-Clause
//
// A child of user/keyboard (M20 step 4): the driver of one USB controller and
// of the keyboards on it. It has the registers it needs, the MSI-X table not
// among them, its interrupt, and the memory for the controller. It has no caps
// of any memory, and can't let the controller be a bus master. The controller
// was reset when it starts.
//
// It sleeps until the controller interrupts, or, while a key is held, until that is to
// be told again, which the time service (user/time) says. Without that (user/keyboard)
// it looks at the time as long as a key is down, and lets others run in between: it
// has to have its client's priority for that.

const sel4 = @import("sel4");
const rt = @import("rt");
const xhci = @import("xhci");
const msgs = @import("protocol.zig");
const common = @import("common.zig");
const Time = @import("time").Time;
const caps = sel4.caps;
const Word = caps.Word;
const usb = xhci.usb;
const print = common.print;
const fail = common.fail;

pub const rt_process = true;
pub const panic = rt.panic;

comptime {
    _ = rt;
    if (msgs.slot_interrupt < rt.process.first_free) @compileError("the slot is taken");
}

const parent: caps.Endpoint = .from(rt.process.slot_parent);
const interrupt: caps.Notification = .from(msgs.slot_interrupt);
const client: caps.Endpoint = .from(msgs.slot_client);
var time: ?Time = null;
/// A key that is held is told again. Not without the time service, if that is given up:
/// whoever gets the keys would not run if this one looked at the time all along.
var repeats = true;

const Controller = xhci.Controller(common.Registers);
const Device = xhci.Device(Controller);

var c: Controller = undefined;
var keyboards: xhci.Keyboards(Controller) = undefined;
var ready: msgs.Ready = .{};
/// What is said of them.
var list: [msgs.most_keyboards]msgs.Keyboard = undefined;

fn start(s: msgs.Start) !void {
    const regs: common.Registers = .{ .data = @as([*]volatile u8, @ptrFromInt(msgs.registers))[0..s.registers_len] };
    const about: xhci.About = try .read(regs);
    c = try .init(regs, about, @as([*]align(xhci.page) volatile u8, @ptrFromInt(msgs.memory))[0..s.memory_len], s.address);
    keyboards = .{ .c = &c };
    print("  started\n", .{});
    ready.started = 1;
    // Each kind goes round both rings, of the commands and of the events.
    for ([_]usize{ 1, c.commands.room() }) |at_once| {
        var good: usize = 0;
        for (0..600 / at_once) |_| {
            for (0..at_once) |_| try c.add(xhci.nothing);
            c.go();
            for (0..at_once) |_| good += @intFromBool((try c.answer(1000)).code == 1);
        }
        print("  commands that do nothing, {d} at once: {d} of 600 done\n", .{ at_once, good });
        if (good != 600) fail("not all of them", .{});
    }
    try c.settle();
    var devices: usize = 0;
    for (1..@as(usize, about.ports) + 1) |i| {
        const p = try c.port(@intCast(i));
        if (!p.hasDevice()) continue;
        devices += 1;
        print("  port {d}: a device, {s}{s} ({x:0>8})\n", .{ i, p.speed().text(), if (p.enabled()) ", enabled" else "", p.raw });
    }
    print("  ports with a device: {d}\n", .{devices});
    var search: xhci.Search(Controller) = .{ .c = &c };
    while (try search.next()) |i| device(i) catch |e| {
        // The next one may still do, unless the controller does not.
        if (c.broken) return e;
        // One of USB 3 may come here first, and leave for the port of its own speed.
        if (e == error.Gone and try search.left(i)) {
            print("  port {d}: what was there has left\n", .{i});
        } else fail("port {d}: error.{s}, code {d}", .{ i, @errorName(e), c.code });
    };
    ready.devices = search.count();

    // From here on by interrupt. The first is for a command.
    _ = interrupt.poll();
    try c.interrupts();
    try c.add(xhci.nothing);
    c.go();
    const end = common.now() + 1000;
    const came = while (true) {
        // The time, and its parent, signal it too.
        if (interrupt.poll() & msgs.badge_interrupt != 0) break true;
        if (end < common.now()) break false;
    };
    print("  a command, by interrupt: {s}\n", .{if (came) "done" else "no interrupt came"});
    if (!came) fail("no interrupt", .{});
    try c.heard();
    _ = try c.answer(1000);

    try keyboards.listen();
    // What becomes of it, the one whose memory it is can see.
    if (s.target != 0 and keyboards.len != 0) _ = keyboards.list[0].d.requestInto(usb.getDescriptor(.device, usb.About.bytes), s.target) catch {};
}

/// Ask a device what it is, and set it up if it is a keyboard.
fn device(n: u8) !void {
    const p = try c.port(n);
    // Such a port needs no reset, and is not for keyboards.
    if (@backingInt(usb.Speed.super) <= @backingInt(p.speed())) return print("  port {d}: too fast for a keyboard, left alone\n", .{n});
    // Behind the memory of those that are kept.
    var d: Device = try .open(&c, n, keyboards.len);
    var keep = false;
    defer if (!keep) d.close();
    print("  port {d}: {x:0>4}:{x:0>4}, {s}, class {x:0>2}, endpoint 0 of {d} bytes, {d} bytes of descriptors\n", .{ n, d.about.vendor, d.about.product, d.speed.text(), d.about.class, d.packet, d.descriptors().len });
    var w: usb.Walk = .{ .all = d.descriptors() };
    while (w.next()) |x| if (usb.Interface.parse(x)) |i| print("    interface {d}.{d}: {x:0>2}.{x:0>2}.{x:0>2}\n", .{ i.number, i.alternate, i.class, i.subclass, i.protocol });
    const k = usb.findKeyboard(d.descriptors(), d.speed) orelse return print("    no keyboard, left alone\n", .{});
    ready.keyboards += 1;
    if (keyboards.isFull()) return print("    one keyboard more than there is room for, left alone\n", .{});
    try d.setUp(k);
    keep = true;
    list[keyboards.len] = .{
        .port = n,
        .speed = @backingInt(d.speed),
        .vendor = d.about.vendor,
        .product = d.about.product,
        .first_packet = d.packet,
        .configuration = k.configuration,
        .interface = k.interface,
        .endpoint = k.endpoint,
        .packet = k.packet,
        .interval = k.interval,
    };
    keyboards.add(d);
    ready.set_up = keyboards.len;
    print("    a keyboard, set up\n", .{});
}

fn trouble(what: msgs.Trouble, code: u64) void {
    caps.setMR(0, @backingInt(what));
    caps.setMR(1, code);
    _ = parent.call(caps.message(msgs.label_trouble, 2, 0));
}

fn tell(keyboard: usize, change: xhci.keys.Change) void {
    caps.setMR(0, (msgs.Key{ .keyboard = @intCast(keyboard), .change = change }).word());
    client.send(caps.message(msgs.label_key, 1, 0));
}

/// The keyboards' reports, as they come, as keys.
fn listen() !noreturn {
    client.send(caps.message(msgs.label_begin, 0, 0));
    while (true) {
        while (try c.next()) |e| try event(e);
        for (keyboards.all(), 0..) |*k, i| if (k.keys.repeat(common.now())) |again| tell(i, again);
        if (time) |x| {
            // One that is not needed any more, as the key went up, does no harm.
            if (repeats) if (keyboards.repeatAt()) |at| x.wakeIn((at -| common.now()) * 1000) catch {
                repeats = false;
            };
            const came = interrupt.wait();
            if (came & msgs.badge_asked != 0) parent.send(caps.message(rt.process.alive_label, 0, 0));
            if (came & msgs.badge_interrupt == 0) continue;
        } else if (!keyboards.anyDown()) {
            _ = interrupt.wait();
        } else if (interrupt.poll() == 0) {
            caps.yield();
            continue;
        }
        // Before the events are looked at: what comes after that is another one.
        try c.heard();
    }
}

fn event(e: xhci.Trb) !void {
    var room: [xhci.keys.most_changes]xhci.keys.Change = undefined;
    const came = try keyboards.event(e, common.now(), &room);
    for (came.changes) |x| tell(came.which, x);
    switch (came.what) {
        .report => {
            const k = &keyboards.list[came.which].keys;
            if (k.trouble != 0) trouble(.too_many, 0);
            k.trouble = 0;
        },
        .short => trouble(.short, 0),
        .restarted => trouble(.restarted, 0),
        .gone => trouble(.gone, 0),
        .failed => trouble(.failed, 0),
        .other => {},
    }
}

/// The argument: msgs.arg_say and msgs.arg_time.
pub fn main(arg: Word) void {
    if (arg & msgs.arg_say != 0) rt.sayTo(rt.process.slot_parent);
    if (arg & msgs.arg_time != 0) time = .{ .ep = .from(msgs.slot_time) };
    _ = parent.call(caps.message(msgs.label_start, 0, 0));
    const s = common.get(msgs.Start, 0);
    common.ticks = s.ticks;
    common.paged = s.paged != 0;
    common.lines = s.lines;
    common.quiet = s.quiet != 0;
    const works = if (start(s)) |_| true else |e| failed: {
        fail("error.{s}, code {d}", .{ @errorName(e), c.code });
        break :failed false;
    };
    ready.works = @intFromBool(works);
    ready.lines = common.lines;
    ready.failures = common.failures;
    common.put(0, ready);
    const first = comptime common.words(msgs.Ready);
    const each = comptime common.words(msgs.Keyboard);
    for (list[0..ready.set_up], 0..) |k, i| common.put(first + i * each, k);
    _ = parent.call(caps.message(msgs.label_ready, first + ready.set_up * each, 0));
    if (works) listen() catch |e| {
        // Nothing is printed: others may be doing that.
        _ = @errorName(e);
        trouble(.broken, @intFromError(e));
    };
    // Until it is stopped. Its memory may still be the controller's.
    while (true) _ = interrupt.wait();
}

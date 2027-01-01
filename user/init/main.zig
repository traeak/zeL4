// SPDX-License-Identifier: BSD-2-Clause
//
// The root task of the system (M21; step 3): it starts the services, each a process
// of its own, and the programs that use them, by a table that says what each may
// reach. It is the only one that prints: what the others say they send here.
//
// The services start one after the other, each when the one before is ready, so that
// the order is the same each time: the time service, and then the drivers of USB
// controllers, whose keyboards' keys go to one program. It ends when the programs
// have, and takes back all there was, the time last. Marker ZEL4-INIT-OK.

const std = @import("std");
const sel4 = @import("sel4");
const rt = @import("rt");
const pci = @import("pci");
const proc = @import("proc");
const host = @import("host");
const usb = @import("usb");
const clock = @import("clock");
const xhci = @import("xhci");
const slots = @import("slots.zig");
const Output = @import("output.zig").Output;
const most_speakers = @import("output.zig").most_speakers;
const textIn = @import("output.zig").textIn;
const caps = sel4.caps;
const t = sel4.types;
const Word = caps.Word;

pub const panic = rt.panic;
/// Calls go deep here, and have much on the stack; past its end is a fault (user/rt).
pub const rt_stack_size: usize = 1024 * 1024;

comptime {
    _ = rt;
}

// ---- the table ----

/// An endpoint that outlives the processes at its ends.
const Door = enum { keys, time };

/// What a process may reach.
const Reach = struct {
    door: Door,
    slot: Word,
    /// To send, or to hear, or to ask and be answered; and the last as a client that
    /// there is no room for, to see that refused. Nobody may pass caps through one.
    way: enum { in, out, ask, ask_beyond },
};

/// How a process is woken when its time has come, if it has any.
const Waking = union(enum) {
    none,
    /// By the notification of its device's interrupt, with this badge.
    interrupt: Word,
    /// By one of its own in this slot, and by one that is bound to its thread, with
    /// that badge.
    slot: Word,
    bound: Word,
};

const Service = struct {
    name: []const u8,
    /// What it has, and how that is handed over: the machine's timer, or a function
    /// of this class, one service for each, but no more than `most`.
    device: union(enum) {
        timer,
        usb_controller: struct { class: u24, most: usize },
    },
    image: []const u8,
    priority: Word,
    /// Bytes of memory beyond its image.
    room: usize,
    reaches: []const Reach = &.{},
    woken: Waking = .none,
};

const Program = struct {
    name: []const u8,
    image: []const u8,
    /// One process for each, which are started together.
    priorities: []const Word,
    room: usize,
    reaches: []const Reach,
    woken: Waking,
    /// Without it, it is not started.
    needs_keyboard: bool = false,
};

const services = [_]Service{
    .{
        .name = "time",
        .device = .timer,
        .image = @embedFile("time_service_elf"),
        // Above all whom it wakes.
        .priority = 110,
        .room = 64 * 1024,
        .reaches = &.{.{ .door = .time, .slot = clock.msgs.slot_asked, .way = .in }},
    },
    .{
        .name = "keyboard",
        .device = .{ .usb_controller = .{ .class = xhci.class, .most = usb.msgs.most_drivers } },
        .image = @embedFile("keyboard_driver_elf"),
        .priority = 100,
        .room = 256 * 1024,
        .reaches = &.{
            .{ .door = .keys, .slot = usb.msgs.slot_client, .way = .out },
            .{ .door = .time, .slot = usb.msgs.slot_time, .way = .ask },
        },
        .woken = .{ .interrupt = usb.msgs.badge_time },
    },
};

const programs = [_]Program{
    .{
        .name = "sleepers",
        .image = @embedFile("init_sleepers_elf"),
        // The first to wake has the highest, and the spare one the least of all.
        .priorities = &.{ 92, 90, 93, 91, 1 },
        .room = 64 * 1024,
        .reaches = &.{
            .{ .door = .time, .slot = slots.time, .way = .ask },
            .{ .door = .time, .slot = slots.beyond, .way = .ask_beyond },
        },
        .woken = .{ .slot = slots.woken },
    },
    .{
        .name = "lines",
        .image = @embedFile("init_lines_elf"),
        // Below the drivers': it sees whether they sleep while a key is held.
        .priorities = &.{90},
        .room = 64 * 1024,
        .reaches = &.{
            .{ .door = .keys, .slot = usb.msgs.slot_keys, .way = .in },
            .{ .door = .time, .slot = slots.time, .way = .ask },
        },
        .woken = .{ .bound = slots.badge_woken },
        .needs_keyboard = true,
    },
};

// ---- what there is ----

var machine: host.Machine = undefined;
var controllers: [usb.msgs.most_drivers]usb.Controller = undefined;
var doors: std.EnumArray(Door, caps.Endpoint) = undefined;
/// Ours. A speaker's badge says who it is (badgeOf).
var ep: caps.Endpoint = undefined;
var failures: usize = 0;
/// Ticks of the time stamp counter in a millisecond.
var ticks: u64 = 0;

var screen_room: [64]u8 = undefined;
var screen: std.Io.Writer = .{ .vtable = &.{ .drain = drain }, .buffer = &screen_room };
var output: Output = .{ .w = &screen };
/// Who says what, and who is which client of the time: this one, that service, the
/// drivers, and the programs of the moment.
const me = 0;
const the_time = 1;
const first_driver = 2;
const most_drivers = 8;
const first_program = first_driver + most_drivers;
const most_programs = most_speakers - first_program;
comptime {
    std.debug.assert(most_speakers <= clock.msgs.most_clients);
}

var time: clock.Clock = undefined;
/// Slots with what it was given.
var time_slots: usize = 0;

fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
    rt.print("{s}", .{w.buffer[0..w.end]});
    w.end = 0;
    var n: usize = 0;
    for (data[0 .. data.len - 1]) |x| {
        rt.print("{s}", .{x});
        n += x.len;
    }
    for (0..splat) |_| rt.print("{s}", .{data[data.len - 1]});
    return n + splat * data[data.len - 1].len;
}

fn say(who: usize, text: []const u8) void {
    output.say(who, text) catch {};
    screen.flush() catch {};
}

fn print(comptime fmt: []const u8, args: anytype) void {
    var room: [300]u8 = undefined;
    say(me, std.fmt.bufPrint(&room, fmt, args) catch "(too long)\n");
}

fn fail(comptime fmt: []const u8, args: anytype) void {
    print("  FAIL: " ++ fmt ++ "\n", args);
    failures += 1;
}

fn expectEq(what: []const u8, got: u64, want: u64) void {
    print("{s}: {d}\n", .{ what, got });
    if (got != want) fail("expected {d}", .{want});
}

fn badgeOf(who: usize) Word {
    return 2 * who;
}

/// Where the processes are heard. What they say is printed, and only the rest comes
/// out.
const Ear = struct {
    troubles: usize = 0,

    fn hear(e: *Ear) caps.Received {
        while (true) {
            const m = ep.recv();
            const who = m.badge / 2;
            // A badge is ours, and can't be wrong.
            if (m.badge % 2 == 0) switch (m.info.get_label()) {
                rt.process.text_label => {
                    sayFor(who, m.info.get_length());
                    continue;
                },
                usb.msgs.label_trouble => {
                    e.trouble(who, caps.getMR(0), caps.getMR(1));
                    caps.reply(caps.message(0, 0, 0));
                    continue;
                },
                else => {},
            };
            return m;
        }
    }

    fn trouble(e: *Ear, who: usize, what: Word, code: Word) void {
        e.troubles += 1;
        const name = std.enums.tagName(usb.msgs.Trouble, @fromBackingInt(what)) orelse "?";
        print("{s}trouble: {s}, {d}\n", .{ output.lines[who].name, name, code });
    }

    /// The next message, which must be this one (usb.Controller.run).
    pub fn expect(e: *Ear, badge: Word, label: Word) !void {
        const m = e.hear();
        if (m.badge == badge and m.info.get_label() == label) return;
        unexpected(m);
        return error.WrongMessage;
    }
};

var ear: Ear = .{};

/// Text from a process, which may be wrong about how much there is.
fn sayFor(who: usize, words: usize) void {
    var all: [t.seL4_MsgMaxLength]u64 = undefined;
    for (all[0..words], 0..) |*w, i| w.* = caps.getMR(i);
    var room: [rt.process.most_text]u8 = undefined;
    say(who, textIn(all[0..words], &room) orelse return fail("{s}text that is none", .{output.lines[who].name}));
}

fn unexpected(m: caps.Received) void {
    const words = [3]Word{ caps.getMR(0), caps.getMR(1), caps.getMR(2) };
    const what = if (m.badge % 2 == 0) "sent" else "failed:";
    fail("{s}{s} 0x{x}: 0x{x} 0x{x} 0x{x}", .{ output.lines[m.badge / 2].name, what, m.info.get_label(), words[0], words[1], words[2] });
}

/// What the table lets this speaker reach. What a driver sends has its number for a
/// badge, and 1.
fn gives(reaches: []const Reach, who: usize, number: usize, room: []usb.Give) []const usb.Give {
    for (reaches, room[0..reaches.len]) |r, *g| g.* = .{
        .slot = r.slot,
        .cap = doors.get(r.door).any(),
        .rights = switch (r.way) {
            .in => t.seL4_CanRead,
            .out => t.seL4_CanWrite,
            .ask, .ask_beyond => t.seL4_CapRights_new(1, 0, 0, 1),
        },
        .badge = switch (r.way) {
            .in => 0,
            .out => number + 1,
            .ask => who,
            .ask_beyond => clock.msgs.most_clients,
        },
    };
    return room[0..reaches.len];
}

/// A driver that was started, and its device.
const Running = struct {
    name: [32]u8,
    controller: *usb.Controller,
    /// Slots with what it was given.
    slots: usize,
};

var running: [most_drivers]Running = undefined;
var n_running: usize = 0;
var keyboards: usize = 0;

/// It is not woken any more, and then it is stopped.
fn stopUsb(c: *usb.Controller, who: usize) !void {
    try time.forget(who);
    try c.stop(&machine);
}

/// One whose driver does not work.
fn giveUp(c: *usb.Controller, who: usize, met: bool) void {
    if (met) time.forget(who) catch |e| return fail("error.{s}", .{@errorName(e)});
    // If it can't be stopped, its memory may still be the controller's, and is
    // nobody else's.
    c.stop(&machine) catch |e| return fail("error.{s}", .{@errorName(e)});
    c.finish() catch |e| fail("error.{s}", .{@errorName(e)});
}

fn startUsb(s: *const Service, who: usize, number: usize, f: pci.Function) !void {
    const c = &controllers[number];
    c.number = number;
    c.f = f;
    c.has_driver = false;
    try c.find(&machine);
    // What that took, the MSI-X table for one, stays.
    const before = machine.held();
    try c.prepare(&machine);
    var met = false;
    errdefer giveUp(c, who, met);
    var room: [4]usb.Give = undefined;
    try c.start(&machine, .{
        .image = s.image,
        .endpoint = ep,
        .badge = badgeOf(who),
        .fault_badge = badgeOf(who) + 1,
        .priority = s.priority,
        .arg = usb.msgs.arg_say | usb.msgs.arg_time,
        .room = s.room,
        .gives = gives(s.reaches, who, number, &room),
    });
    try time.meet(&machine, who, c.n, s.woken.interrupt);
    met = true;
    const found = try c.run(&machine, &ear, badgeOf(who), .{ .ticks = ticks });
    failures += found.ready.failures;
    keyboards += found.ready.set_up;
    running[n_running].controller = c;
    running[n_running].slots = machine.held() - before;
}

/// The time service. Without it nothing else starts.
fn startTime(s: *const Service) !void {
    output.name(the_time, "time: ");
    const before = machine.held();
    try time.start(&machine, .{
        .image = s.image,
        .endpoint = ep,
        .badge = badgeOf(the_time),
        .fault_badge = badgeOf(the_time) + 1,
        .priority = s.priority,
        .room = s.room,
        .ticks = ticks,
        .asked = doors.get(s.reaches[0].door),
    });
    time_slots = machine.held() - before;
    try time.run(&ear, badgeOf(the_time));
}

fn startDrivers(s: *const Service) !void {
    const device = s.device.usb_controller;
    var number: usize = 0;
    var walk: host.Bus.Walk = .init(&machine.config);
    while (try walk.next()) |f| {
        if (f.class != device.class) continue;
        if (number == device.most or n_running == running.len) {
            fail("{s}: one more than there is room for, left alone", .{s.name});
            break;
        }
        const who = first_driver + n_running;
        const r = &running[n_running];
        const name = try std.fmt.bufPrint(&r.name, "{s} {d}: ", .{ s.name, number });
        output.name(who, name);
        const a = f.address;
        print("{s}{x:0>2}:{x:0>2}.{d}, {x:0>4}:{x:0>4}\n", .{ name, a.bus, a.dev, a.func, f.vendor, f.device });
        // The next one may still do.
        startUsb(s, who, number, f) catch |e| {
            fail("{s}error.{s}", .{ name, @errorName(e) });
            continue;
        };
        n_running += 1;
        number += 1;
    }
    print("services for {s}: {d}\n", .{ s.name, number });
}

/// The processes of a program, while it runs.
const Copies = struct {
    processes: [most_programs]proc.Process = undefined,
    /// Whether it is there, and whether the time service knows it.
    here: [most_programs]bool = @splat(false),
    met: [most_programs]bool = @splat(false),

    fn start(c: *Copies, p: *const Program, i: usize, arg: Word) !void {
        const who = first_program + i;
        var spawner = machine.spawner();
        const x = &c.processes[i];
        x.* = try .create(&spawner, .{
            .image = p.image,
            .endpoint = ep,
            .badge = badgeOf(who),
            .fault_badge = badgeOf(who) + 1,
            .priority = p.priorities[i],
            .room = p.room,
            .arg = arg,
        });
        c.here[i] = true;
        var room: [4]usb.Give = undefined;
        for (gives(p.reaches, who, i, &room)) |g| try x.give(&spawner, g.cap, g.slot, g.rights, g.badge);
        switch (p.woken) {
            .none, .interrupt => {},
            .slot, .bound => |w| {
                const n: caps.Notification = .from(try x.make(t.seL4_NotificationObject, 0));
                if (p.woken == .bound) try x.tcb.bindNotification(n.any()) else try x.give(&spawner, n.any(), w, t.seL4_CanRead, 0);
                try time.meet(&machine, who, n, if (p.woken == .bound) w else 1);
                c.met[i] = true;
            },
        }
    }

    fn end(c: *Copies, i: usize) !void {
        const who = first_program + i;
        output.gone(who) catch {};
        if (c.met[i]) try time.forget(who);
        c.met[i] = false;
        if (c.here[i]) try c.processes[i].deinit();
        c.here[i] = false;
    }
};

var copies: Copies = .{};

/// Start a program, all of its processes, and go on until they have ended.
fn runProgram(p: *const Program) !void {
    const n = p.priorities.len;
    std.debug.assert(n <= most_programs);
    defer for (0..n) |i| copies.end(i) catch |e| fail("{s}: error.{s}", .{ p.name, @errorName(e) });
    // For those who sleep: all do by then, a second from now.
    const base = try time.time().now() + 1_000_000;
    for (0..n) |i| try copies.start(p, i, base << 3 | i);
    print("{s} starts\n", .{p.name});
    for (copies.processes[0..n]) |*x| try x.start();
    var left = n;
    var codes: u64 = 0;
    while (left != 0) {
        const m = ear.hear();
        const who = m.badge / 2;
        const ours = first_program <= who;
        if (ours and m.badge % 2 == 0 and m.info.get_label() == rt.process.exit_label) {
            codes +|= caps.getMR(0);
            try copies.end(who - first_program);
            left -= 1;
            continue;
        }
        unexpected(m);
        // A service that is gone is not replaced yet, and the others go on.
        if (ours) return error.ProgramFailed;
    }
    expectEq("it has ended, with", codes, 0);
}

fn run(bi: *const t.seL4_BootInfo) !void {
    try machine.init(bi);
    const o = &machine.objects;
    ep = .from(try o.alloc(t.seL4_EndpointObject, 0));
    for (std.enums.values(Door)) |d| doors.set(d, .from(try o.alloc(t.seL4_EndpointObject, 0)));
    print("{s} an IOMMU\n", .{if (machine.iommu() == null) "without" else "with"});
    try time.find(&machine);
    for (&services) |*s| switch (s.device) {
        .timer => startTime(s) catch |e| {
            fail("time: error.{s}", .{@errorName(e)});
            return;
        },
        .usb_controller => try startDrivers(s),
    };
    for (&programs) |*p| {
        if (p.needs_keyboard and keyboards == 0) {
            print("no keyboard: {s} is not started\n", .{p.name});
            continue;
        }
        const before = machine.held();
        runProgram(p) catch |e| fail("{s}: error.{s}", .{ p.name, @errorName(e) });
        expectEq("  slots with what it had", machine.held() -% before, 0);
    }
    var all: usize = 0;
    for (running[0..n_running], first_driver..) |*r, who| {
        const before = machine.held();
        stopUsb(r.controller, who) catch |e| {
            // Its memory may still be the controller's.
            fail("{s}error.{s}", .{ output.lines[who].name, @errorName(e) });
            continue;
        };
        print("{s}stopped\n", .{output.lines[who].name});
        expectEq("  pages still in use", r.controller.pool.range.used, 0);
        r.controller.finish() catch |e| fail("error.{s}", .{@errorName(e)});
        expectEq("  slots with what it had", r.slots -% (before - machine.held()), 0);
        output.gone(who) catch {};
        all += 1;
    }
    // Last, as the others have it signal them.
    if (all == n_running) {
        const before = machine.held();
        try time.stop(&machine);
        print("time: stopped\n", .{});
        expectEq("  slots with what it had", time_slots -% (before - machine.held()), 0);
        output.gone(the_time) catch {};
    }
    expectEq("registers someone still has", machine.dev.pieces.countTaken(), 0);
    expectEq("vectors", machine.irqs.vectors.taken.count(), 0);
    if (machine.iommu()) |x| expectEq("requester IDs", x.ids.count(), 0);
    if (ear.troubles != 0) fail("troubles: {d}", .{ear.troubles});
}

pub fn main(bi: *const t.seL4_BootInfo) void {
    output.name(me, "init: ");
    ticks = host.mhz(bi) * 1000;
    usb.common.ticks = ticks;
    rt.print("ZEL4-INIT-BEGIN\n", .{});
    run(bi) catch |e| fail("error.{s}", .{@errorName(e)});
    failures += usb.common.failures;
    rt.print("ZEL4-INIT-END failures={d}\n", .{failures});
    if (failures == 0) rt.print("ZEL4-INIT-OK\n", .{});
}

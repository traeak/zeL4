// SPDX-License-Identifier: BSD-2-Clause
//
// The root task of the system (M21; step 2): it starts the services, each a process
// of its own, and the programs that use them, by a table that says what each may
// reach. It is the only one that prints: what the others say they send here.
//
// The services start one after the other, each when the one before is ready, so that
// the order is the same each time. So far there is one kind, the driver of a USB
// controller, whose keyboards' keys go to one program. It ends when that does, and
// takes back all there was. Marker ZEL4-INIT-OK.

const std = @import("std");
const sel4 = @import("sel4");
const rt = @import("rt");
const pci = @import("pci");
const proc = @import("proc");
const host = @import("host");
const usb = @import("usb");
const xhci = @import("xhci");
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
const Door = enum { keys };

/// What a process may reach.
const Reach = struct {
    door: Door,
    slot: Word,
    /// To send, or to hear. Nobody may pass caps through one.
    way: enum { in, out },
};

const Service = struct {
    name: []const u8,
    /// One for each of these, but no more than `most`.
    class: u24,
    most: usize,
    /// How such a device is handed over.
    kind: enum { usb_controller },
    image: []const u8,
    priority: Word,
    /// Bytes of memory beyond its image.
    room: usize,
    reaches: []const Reach,
};

const Program = struct {
    name: []const u8,
    image: []const u8,
    priority: Word,
    room: usize,
    reaches: []const Reach,
};

const services = [_]Service{.{
    .name = "keyboard",
    .class = xhci.class,
    .most = usb.msgs.most_drivers,
    .kind = .usb_controller,
    .image = @embedFile("keyboard_driver_elf"),
    // While a key is down it lets those with its priority run, and no others.
    .priority = 100,
    .room = 256 * 1024,
    .reaches = &.{.{ .door = .keys, .slot = usb.msgs.slot_client, .way = .out }},
}};

const program: Program = .{
    .name = "lines",
    .image = @embedFile("init_lines_elf"),
    .priority = 100,
    .room = 64 * 1024,
    .reaches = &.{.{ .door = .keys, .slot = usb.msgs.slot_keys, .way = .in }},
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
/// Who says what: this one, the services, and the program.
const me = 0;
const most_services = most_speakers - 2;
const the_program = most_speakers - 1;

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

/// What the table lets it reach, for the one of this kind with that number.
fn gives(reaches: []const Reach, number: usize, room: []usb.Give) []const usb.Give {
    for (reaches, room[0..reaches.len]) |r, *g| g.* = .{
        .slot = r.slot,
        .cap = doors.get(r.door).any(),
        .rights = switch (r.way) {
            .in => t.seL4_CanRead,
            .out => t.seL4_CanWrite,
        },
        .badge = switch (r.way) {
            .in => 0,
            .out => number + 1,
        },
    };
    return room[0..reaches.len];
}

/// A service that was started, and its device.
const Running = struct {
    name: [32]u8,
    controller: *usb.Controller,
    /// Slots with what it was given.
    slots: usize,
};

var running: [most_services]Running = undefined;
var n_running: usize = 0;
var keyboards: usize = 0;

/// One whose driver does not work.
fn giveUp(c: *usb.Controller) void {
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
    errdefer giveUp(c);
    var room: [4]usb.Give = undefined;
    try c.start(&machine, .{
        .image = s.image,
        .endpoint = ep,
        .badge = badgeOf(who),
        .fault_badge = badgeOf(who) + 1,
        .priority = s.priority,
        // It has us print what it says.
        .arg = 1,
        .room = s.room,
        .gives = gives(s.reaches, number, &room),
    });
    const found = try c.run(&machine, &ear, badgeOf(who), .{ .ticks = ticks });
    failures += found.ready.failures;
    keyboards += found.ready.set_up;
    running[n_running].controller = c;
    running[n_running].slots = machine.held() - before;
}

fn startAll() !void {
    for (&services) |*s| {
        var number: usize = 0;
        var walk: host.Bus.Walk = .init(&machine.config);
        while (try walk.next()) |f| {
            if (f.class != s.class) continue;
            if (number == s.most or n_running == running.len) {
                fail("{s}: one more than there is room for, left alone", .{s.name});
                break;
            }
            const who = 1 + n_running;
            const r = &running[n_running];
            const name = try std.fmt.bufPrint(&r.name, "{s} {d}: ", .{ s.name, number });
            output.name(who, name);
            const a = f.address;
            print("{s}{x:0>2}:{x:0>2}.{d}, {x:0>4}:{x:0>4}\n", .{ name, a.bus, a.dev, a.func, f.vendor, f.device });
            // The next one may still do.
            const started = switch (s.kind) {
                .usb_controller => startUsb(s, who, number, f),
            };
            started catch |e| {
                fail("{s}error.{s}", .{ name, @errorName(e) });
                continue;
            };
            n_running += 1;
            number += 1;
        }
        print("services for {s}: {d}\n", .{ s.name, number });
    }
}

/// Start a program, and go on until it ends.
fn runProgram(p: *const Program) !void {
    var spawner = machine.spawner();
    var process: proc.Process = try .create(&spawner, .{
        .image = p.image,
        .endpoint = ep,
        .badge = badgeOf(the_program),
        .fault_badge = badgeOf(the_program) + 1,
        .priority = p.priority,
        .room = p.room,
    });
    defer process.deinit() catch |e| fail("{s}: error.{s}", .{ p.name, @errorName(e) });
    var room: [4]usb.Give = undefined;
    for (gives(p.reaches, 0, &room)) |g| try process.give(&spawner, g.cap, g.slot, g.rights, g.badge);
    print("{s} starts\n", .{p.name});
    try process.start();
    while (true) {
        const m = ear.hear();
        if (m.badge == badgeOf(the_program) and m.info.get_label() == rt.process.exit_label) {
            const code = caps.getMR(0);
            output.gone(the_program) catch {};
            expectEq("it has ended, with", code, 0);
            return;
        }
        unexpected(m);
        // A service that is gone is not replaced yet, and the others go on.
        if (m.badge / 2 == the_program) return error.ProgramFailed;
    }
}

fn run(bi: *const t.seL4_BootInfo) !void {
    try machine.init(bi);
    const o = &machine.objects;
    ep = .from(try o.alloc(t.seL4_EndpointObject, 0));
    for (std.enums.values(Door)) |d| doors.set(d, .from(try o.alloc(t.seL4_EndpointObject, 0)));
    print("{s} an IOMMU\n", .{if (machine.iommu() == null) "without" else "with"});
    try startAll();
    if (keyboards != 0) {
        const before = machine.held();
        runProgram(&program) catch |e| fail("{s}: error.{s}", .{ program.name, @errorName(e) });
        expectEq("  slots with what it had", machine.held() -% before, 0);
    } else print("no keyboard: {s} is not started\n", .{program.name});
    for (running[0..n_running], 1..) |*r, who| {
        const before = machine.held();
        r.controller.stop(&machine) catch |e| {
            // Its memory may still be the controller's.
            fail("{s}error.{s}", .{ output.lines[who].name, @errorName(e) });
            continue;
        };
        print("{s}stopped\n", .{output.lines[who].name});
        expectEq("  pages still in use", r.controller.pool.range.used, 0);
        r.controller.finish() catch |e| fail("error.{s}", .{@errorName(e)});
        expectEq("  slots with what it had", r.slots -% (before - machine.held()), 0);
        output.gone(who) catch {};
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

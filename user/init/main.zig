// SPDX-License-Identifier: BSD-2-Clause
//
// The root task of the system (M21; step 5): it starts the services, each a process
// of its own, and the programs that use them, by a table that says what each may
// reach. It is the only one that prints: what the others say they send here.
//
// The services start one after the other, each when the one before is ready, so that
// the order is the same each time. It ends when the programs have, and takes back all
// there was, the time last. Marker ZEL4-INIT-OK.
//
// A service that fails is replaced: it crashed, or ended, or does not answer in time.
// Another one gets what it had, its device after a reset, and the clients whose calls
// it may have taken make them again. After three failures within a minute it is given up,
// and its clients are told.
//
// So this one waits nowhere but at its endpoint, where it hears of all that, and never
// for a service. That time passes it hears from a process, watch.zig.

const std = @import("std");
const sel4 = @import("sel4");
const rt = @import("rt");
const pci = @import("pci");
const proc = @import("proc");
const host = @import("host");
const usb = @import("usb");
const clock = @import("clock");
const xhci = @import("xhci");
const disk = @import("disk");
const dma = @import("dma");
const files = @import("files");
const options = @import("options");
const slots = @import("slots.zig");
const Failures = @import("failures.zig").Failures;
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
const Door = enum { keys, time, virtio_disk, nvme_disk, files_disk, files, trial0, trial1, trial2, trial3 };

/// What a process may reach.
const Reach = struct {
    door: Door,
    slot: Word,
    /// To send, or to hear, or to ask and be answered; and the last as a client that
    /// there is no room for, to see that refused. Nobody may pass caps through one.
    way: enum { in, out, ask, ask_beyond },
    /// Where the data buffer is mapped: of a disk's client, the only one while it runs; or
    /// of a client of the file service, each of which has its own.
    data: ?usize = null,
    /// Of a disk.
    reads_only: bool = false,
};

/// How a process is woken when its time has come, if it has any.
const Waking = union(enum) {
    none,
    /// By the notification of its device's interrupt, with this badge.
    interrupt: Word,
    /// By a notification in this slot, and by one that is bound to its thread, with
    /// that badge.
    slot: Word,
    bound: Word,
    /// By one that is both.
    bound_and_slot: struct { badge: Word, slot: Word },
};

/// The disks: the first of each kind, and the second NVMe one, which has files.
const Which = enum {
    virtio,
    nvme,
    files,

    fn kind(w: Which) disk.Kind {
        return if (w == .virtio) .virtio else .nvme;
    }

    fn before(w: Which) usize {
        return @intFromBool(w == .files);
    }
};

const Service = struct {
    name: []const u8,
    /// What it has, and how that is handed over: the machine's timer, or a function
    /// of this class, one service for each, but no more than `most`.
    device: union(enum) {
        none,
        timer,
        usb_controller: struct { class: u24, most: usize },
        disk: Which,
    },
    image: []const u8,
    priority: Word,
    /// Bytes of memory beyond its image.
    room: usize,
    reaches: []const Reach = &.{},
    woken: Waking = .none,
    /// Its clients wait for no answer of its, and may not listen for long: only while
    /// one does has it to answer us. Or it always has to, when signalled with this badge.
    /// Or only while there is a client that may ask it, so that nobody is woken for one that is idle.
    asked: union(enum) { never, always: Word, while_heard: Word, while_used: Word } = .never,
    /// So many seconds it may take to start.
    patience: usize = 30,
    /// For a service without a device.
    arg: Word = 0,
    /// It is there to fail.
    trial: bool = false,
};

const Program = struct {
    name: []const u8,
    image: []const u8,
    /// One process for each, which are started together.
    priorities: []const Word,
    room: usize,
    reaches: []const Reach,
    woken: Waking,
    /// Without it, it is not started. Nor without a service that it asks.
    needs_keyboard: bool = false,
    /// It gets the threads of the services behind these doors, to break them.
    breaks: []const Door = &.{},
    /// For a program without a keyboard: 0 to 15.
    arg: Word = 0,
};

/// A service that fails in the way with that number (trial.zig).
fn trial(comptime n: u8) Service {
    return .{
        .name = std.fmt.comptimePrint("trial {d}", .{n}),
        .device = .none,
        .image = @embedFile("init_trial_elf"),
        // Below who watches it, as one of them never stops running.
        .priority = 95,
        .room = 64 * 1024,
        .reaches = &.{.{ .door = trial_doors[n], .slot = slots.door, .way = .in }},
        .woken = .{ .bound = slots.badge_asked },
        .asked = .{ .always = slots.badge_asked },
        .patience = 3,
        .arg = n,
        .trial = true,
    };
}
const trial_doors = [_]Door{ .trial0, .trial1, .trial2, .trial3 };

const Entry = union(enum) { service: Service, program: Program };

/// In this order. A program is started and ends before it goes on. On the USB stick, which
/// is for machines with disks of somebody's, there is no driver for them, not even in the
/// image.
const table: []const Entry = if (options.stick) &(services ++ on_stick) else &(services ++ in_qemu);

const services = [_]Entry{
    .{ .service = .{
        .name = "time",
        .device = .timer,
        .image = @embedFile("time_service_elf"),
        // Above all whom it wakes.
        .priority = 110,
        .room = 64 * 1024,
        .reaches = &.{.{ .door = .time, .slot = clock.msgs.slot_asked, .way = .in }},
    } },
    .{ .service = .{
        .name = "watch",
        .device = .none,
        .image = @embedFile("init_watch_elf"),
        // Above all that it watches.
        .priority = 105,
        .room = 64 * 1024,
        .reaches = &.{.{ .door = .time, .slot = slots.time, .way = .ask }},
        .woken = .{ .slot = slots.woken },
    } },
    .{ .service = .{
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
        // It waits until the keys it sends are taken.
        .asked = .{ .while_heard = usb.msgs.badge_asked },
    } },
};

comptime {
    if (options.stick) for (table) |x| switch (x) {
        .service => |s| if (s.device == .disk) @compileError("a disk's driver on the stick"),
        .program => {},
    };
}

const on_stick = [_]Entry{
    .{ .program = .{
        .name = "stopwatch",
        .image = @embedFile("init_stopwatch_elf"),
        .priorities = &.{90},
        .room = 64 * 1024,
        .reaches = &.{
            .{ .door = .keys, .slot = usb.msgs.slot_keys, .way = .in },
            .{ .door = .time, .slot = slots.time, .way = .ask },
        },
        .woken = .{ .bound = slots.badge_woken },
        .needs_keyboard = true,
        .breaks = &.{.keys},
    } },
};

/// A disk's driver.
fn diskService(comptime name: []const u8, comptime which: Which, comptime door: Door) Service {
    return .{
        .name = name,
        .device = .{ .disk = which },
        .image = switch (which.kind()) {
            .virtio => @embedFile("disk_driver_elf"),
            .nvme => @embedFile("disk_nvme_driver_elf"),
        },
        .priority = 98,
        .room = 128 * 1024,
        .reaches = &.{.{ .door = door, .slot = disk.msgs.slot_service, .way = .in }},
        .asked = .{ .while_used = disk.msgs.badge_asked },
    };
}

/// Who reads that disk while this becomes of its driver.
fn sectors(comptime door: Door, comptime how: Word) Program {
    return .{
        .name = "sectors",
        .image = @embedFile("init_sectors_elf"),
        // The reader, and who breaks the driver under it.
        .priorities = &.{ 90, 92 },
        .room = 64 * 1024,
        .reaches = &.{
            .{ .door = .time, .slot = slots.time, .way = .ask },
            .{ .door = door, .slot = slots.disks, .way = .ask, .data = disk.msgs.data },
        },
        .woken = .{ .slot = slots.woken },
        .breaks = &.{door},
        .arg = how,
    };
}

const in_qemu = [_]Entry{
    .{ .service = diskService("virtio disk", .virtio, .virtio_disk) },
    .{ .service = diskService("nvme disk", .nvme, .nvme_disk) },
    .{ .program = .{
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
    } },
    .{ .service = trial(0) },
    .{ .service = trial(1) },
    .{ .service = trial(2) },
    .{ .service = trial(3) },
    .{ .program = .{
        .name = "asker",
        .image = @embedFile("init_asker_elf"),
        .priorities = &.{90},
        .room = 64 * 1024,
        .reaches = &.{
            .{ .door = .time, .slot = slots.time, .way = .ask },
            .{ .door = .trial0, .slot = slots.trials, .way = .ask },
            .{ .door = .trial1, .slot = slots.trials + 1, .way = .ask },
            .{ .door = .trial2, .slot = slots.trials + 2, .way = .ask },
            .{ .door = .trial3, .slot = slots.trials + 3, .way = .ask },
        },
        .woken = .{ .slot = slots.woken },
        .breaks = &.{.time},
    } },
    .{ .program = .{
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
        .breaks = &.{.keys},
    } },
    // A third failure of the same disk would be one too many (failures.zig).
    .{ .program = sectors(.virtio_disk, slots.how_crash) },
    .{ .program = sectors(.nvme_disk, slots.how_crash | slots.how_hang) },
    .{ .program = .{
        .name = "numbers",
        .image = @embedFile("init_numbers_elf"),
        .priorities = &.{90},
        .room = 64 * 1024,
        .reaches = &.{
            .{ .door = .keys, .slot = usb.msgs.slot_keys, .way = .in },
            .{ .door = .time, .slot = slots.time, .way = .ask },
            .{ .door = .virtio_disk, .slot = slots.disks, .way = .ask, .data = disk.msgs.data },
            .{ .door = .nvme_disk, .slot = slots.disks + 1, .way = .ask, .data = slots.second_data },
        },
        .woken = .{ .bound = slots.badge_woken },
        .needs_keyboard = true,
        .breaks = &.{.virtio_disk},
    } },
    .{ .service = diskService("files disk", .files, .files_disk) },
    .{ .service = .{
        .name = "files",
        .device = .none,
        .image = @embedFile("files_service_elf"),
        // Below the disk's driver, and above its clients.
        .priority = 96,
        .room = 64 * 1024,
        .reaches = &.{
            .{ .door = .files, .slot = files.msgs.slot_clients, .way = .in },
            .{ .door = .files_disk, .slot = files.msgs.slot_disk, .way = .ask, .data = disk.msgs.data, .reads_only = true },
        },
        .woken = .{ .bound_and_slot = .{ .badge = slots.badge_asked, .slot = files.msgs.slot_asked } },
        .asked = .{ .while_used = slots.badge_asked },
    } },
    .{ .program = readers(&.{90}, slots.readers_alone) },
    .{ .program = readers(&.{ 90, 90, 92 }, slots.readers_at_once) },
    .{ .program = readers(&.{90}, slots.readers_later) },
};

const reaches_files: []const Reach = &.{
    .{ .door = .time, .slot = slots.time, .way = .ask },
    .{ .door = .files, .slot = slots.files, .way = .ask, .data = files.msgs.buffer },
    .{ .door = .files_disk, .slot = slots.files_disk, .way = .ask, .reads_only = true },
};

/// Who reads files: one alone; or two at once, while a third breaks all that they need; or
/// one after them, for whom nothing is open.
fn readers(comptime priorities: []const Word, comptime arg: Word) Program {
    return .{
        .name = "readers",
        .image = @embedFile("init_readers_elf"),
        .priorities = priorities,
        .room = 64 * 1024,
        // While the disk's driver fails only the file service asks it: that it is watched
        // has to come of that.
        .reaches = reaches_files[0..if (arg == slots.readers_alone) 3 else 2],
        .woken = .{ .slot = slots.woken },
        .breaks = &.{ .files, .files_disk, .time },
        .arg = arg,
    };
}

// ---- what there is ----

var machine: host.Machine = undefined;
var controllers: [usb.msgs.most_drivers]usb.Controller = undefined;
var disks: std.EnumArray(Which, disk.Disk) = undefined;

/// None on the USB stick: the compiler leaves out all that follows a call of this.
inline fn diskOf(which: Which) *disk.Disk {
    if (options.stick) unreachable;
    return disks.getPtr(which);
}

/// What the file service gives its clients comes in these, one for each process of a
/// program. They are ours, and outlive both: the service may still be writing for one
/// that is gone.
const Buffers = struct {
    const pages = files.msgs.buffer_len / dma.page;
    const most = files.msgs.most_clients;
    pool: dma.Pool = undefined,
    all: [most]dma.Buffer = undefined,
    /// The caps by which they are mapped into the service, and into the clients.
    served: [most][pages]Word = undefined,
    used: [most][pages]Word = undefined,
    is_served: [most]bool = @splat(false),
    is_used: [most]bool = @splat(false),
    bits: [1]u64 = undefined,
    frames: [64]Word = undefined,

    fn prepare(b: *Buffers) !void {
        b.pool = try .init(&machine.vspace, 18, 0x5000_3800_0000, &b.bits, &b.frames);
        for (&b.all) |*x| x.* = try b.pool.alloc(files.msgs.buffer_len, .{ .space = null }, .both);
    }

    fn serve(b: *Buffers, p: *proc.Process) !void {
        for (b.all, &b.served, &b.is_served, 0..) |x, *shared, *is, i| {
            try b.pool.share(x, &p.vspace, files.msgs.buffers + i * files.msgs.buffer_len, shared);
            is.* = true;
        }
    }

    fn unserve(b: *Buffers) !void {
        for (&b.served, &b.is_served) |*shared, *is| {
            if (!is.*) continue;
            is.* = false;
            try b.pool.unshare(shared);
        }
    }

    fn give(b: *Buffers, i: usize, p: *proc.Process, vaddr: usize) !void {
        // What is in it was another's.
        @memset(b.all[i].cpu, 0);
        try b.pool.share(b.all[i], &p.vspace, vaddr, &b.used[i]);
        b.is_used[i] = true;
    }

    fn take(b: *Buffers, i: usize) !void {
        if (!b.is_used[i]) return;
        b.is_used[i] = false;
        try b.pool.unshare(&b.used[i]);
    }
};
var buffers: Buffers = .{};
/// Programs that were started.
var runs: usize = 0;
var doors: std.EnumArray(Door, caps.Endpoint) = undefined;
/// Ours. A speaker's badge says who it is (badgeOf).
var ep: caps.Endpoint = undefined;
var failures: usize = 0;
/// Ticks of the time stamp counter in a millisecond.
var ticks: u64 = 0;

var screen_room: [64]u8 = undefined;
var screen: std.Io.Writer = .{ .vtable = &.{ .drain = drain }, .buffer = &screen_room };
var output: Output = .{ .w = &screen };
/// Who says what, and who is which client of the time: this one, the services, in the
/// order they started, and the programs of the moment.
const me = 0;
const first_program = 16;
const most_programs = most_speakers - first_program;
comptime {
    std.debug.assert(most_speakers <= clock.msgs.most_clients);
}

/// What became of a process.
const End = union(enum) {
    /// A fault's label and first words.
    fault: [4]Word,
    /// It ended, with this.
    ended: Word,
    /// It did not answer, or start, in time.
    late,
    /// A driver that can't go on, or never could.
    broken: Word,
    /// It sent something that it should not.
    wrong: Word,
    /// It could not be made or started.
    failed: anyerror,
};
/// Not known yet, or nothing has.
var ends: [most_speakers]?End = @splat(null);
/// What each waits on, if it can be woken. They are ours, and outlive whoever is the
/// speaker with that number: so the time service never signals one that is gone.
var wakes: [most_speakers]caps.Notification = undefined;

/// A service that was started, or given up.
const Up = struct {
    s: *const Service = undefined,
    /// Among those of its kind.
    number: usize = 0,
    name: [32]u8 = undefined,
    state: enum { off, runs, stopped, given_up } = .off,
    /// Its process, but for a device's driver, which the device's side has. Or that of
    /// gone.zig, if `stands_in`.
    process: proc.Process = undefined,
    stands_in: bool = false,
    /// How many of it there were before.
    before: usize = 0,
    failures: Failures = .{},
    /// It has said that it is: until then only its start may not take too long.
    ready: bool = false,
    /// How often it was asked since it last answered.
    unanswered: usize = 0,
    /// It waited for its device when it last answered.
    busy: bool = false,
    /// Slots with what it was given.
    slots: usize = 0,

    fn thread(u: *Up) caps.TCB {
        return switch (u.s.device) {
            .none => u.process.tcb,
            .timer => time.process.tcb,
            .usb_controller => controllers[u.number].process.tcb,
            .disk => |which| diskOf(which).driver.process.tcb,
        };
    }
};
var ups: [first_program]Up = @splat(.{});
/// The first number that no service had.
var next_up: usize = me + 1;
var the_watch: usize = 0;
/// It sleeps until it is signalled.
var watch_sleeps = false;

var time: clock.Clock = undefined;
/// What the time stamp counter was when the time began.
var origin: u64 = 0;

/// As the time service has it.
fn micros() u64 {
    return (usb.common.rdtsc() - origin) / ticks * 1000;
}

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

/// Of this many seconds in which a service was asked whether it is well, it has to have
/// answered in one. They are counted by who watches, who would not have run either if
/// the whole machine was held up.
const most_unanswered = 4;

/// Where the processes are heard. What they say is printed, and what becomes of them is
/// noted in `ends`, for whoever can do something about it.
const Ear = struct {
    troubles: usize = 0,
    /// Who has to say something now, and the seconds it has for that.
    awaited: ?struct { who: usize, left: usize } = null,

    /// Take one message.
    fn hear(e: *Ear) void {
        e.take(ep.recv());
    }

    /// The next message from there must be this one (usb.Controller.run). Those of
    /// others are taken meanwhile.
    pub fn expect(e: *Ear, badge: Word, label: Word) !void {
        const who = badge / 2;
        e.awaited = .{ .who = who, .left = ups[who].s.patience };
        defer e.awaited = null;
        watchAgain();
        while (ends[who] == null) {
            const m = ep.recv();
            if (m.badge == badge and m.info.get_label() == label) return;
            e.take(m);
        }
        return error.Failed;
    }

    fn take(e: *Ear, m: caps.Received) void {
        const label = m.info.get_label();
        // A badge is ours, and can't be wrong.
        const who = m.badge / 2;
        if (m.badge % 2 != 0) return note(who, .{ .fault = .{ label, caps.getMR(0), caps.getMR(1), caps.getMR(2) } });
        switch (label) {
            rt.process.text_label => sayFor(who, m.info.get_length()),
            rt.process.exit_label => note(who, .{ .ended = caps.getMR(0) }),
            rt.process.alive_label => if (who < ups.len) {
                ups[who].unanswered = 0;
                ups[who].busy = m.info.get_length() == 1 and caps.getMR(0) != 0;
            },
            slots.label_tick => if (who == the_watch) e.tick() else note(who, .{ .wrong = label }),
            usb.msgs.label_trouble => {
                const what = caps.getMR(0);
                const code = caps.getMR(1);
                caps.reply(caps.message(0, 0, 0));
                if (what == @backingInt(usb.msgs.Trouble.broken)) return note(who, .{ .broken = code });
                e.troubles += 1;
                const name = std.enums.tagName(usb.msgs.Trouble, @fromBackingInt(what)) orelse "?";
                print("{s}trouble: {s}, {d}\n", .{ output.lines[who].name, name, code });
            },
            else => note(who, .{ .wrong = label }),
        }
    }

    /// A second has passed, or the watch was woken. Ask those who are to answer.
    fn tick(e: *Ear) void {
        var more = false;
        if (e.awaited) |*a| {
            more = true;
            if (a.left == 0) note(a.who, .late) else a.left -= 1;
        }
        var excused: [ups.len]bool = undefined;
        for (&ups, &excused) |*u, *x| x.* = waitsForOther(u);
        for (&ups, 0..) |*u, who| {
            const badge = askedBy(u) orelse continue;
            more = true;
            if (ends[who] != null or excused[who]) continue;
            if (u.unanswered == most_unanswered) {
                note(who, .late);
                continue;
            }
            u.unanswered += 1;
            signal(who, badge);
        }
        watch_sleeps = !more;
        caps.setMR(0, if (more) 1_000_000 else 0);
        caps.reply(caps.message(0, 1, 0));
    }
};

/// The first thing that happened to it is the cause.
fn note(who: usize, end: End) void {
    if (ends[who] == null) ends[who] = end;
}

/// The badge by which a service is asked now whether it is well.
fn askedBy(u: *const Up) ?Word {
    if (u.state != .runs or !u.ready) return null;
    return switch (u.s.asked) {
        .never => null,
        .always => |badge| badge,
        .while_heard => |badge| if (isHeard(u.s)) badge else null,
        .while_used => |badge| if (isUsed(u.s)) badge else null,
    };
}

/// Whether it may be waiting for an answer of another that doesn't come, and so can't
/// answer us either: that one has failed then, or its device, and not this one.
fn waitsForOther(u: *const Up) bool {
    if (u.state != .runs) return false;
    for (ups[0..next_up], 0..) |*x, i| {
        // One that was given up has someone in its place who answers.
        if (x == u or x.state == .off or x.state == .given_up) continue;
        if (x.ready and x.unanswered == 0 and !x.busy and ends[i] == null) continue;
        for (x.s.reaches) |r| if (r.way == .in and asks(u.s.reaches, r.door)) return true;
    }
    return false;
}

/// Whether a program listens where that service sends.
fn isHeard(s: *const Service) bool {
    const p = copies.program orelse return false;
    for (s.reaches) |x| if (x.way == .out) for (p.reaches) |y| if (y.way == .in and y.door == x.door) return true;
    return false;
}

/// Whether a program runs that may ask that service, or one that asks another that does.
fn isUsed(s: *const Service) bool {
    const p = copies.program orelse return false;
    for (s.reaches) |x| {
        if (x.way != .in) continue;
        if (asks(p.reaches, x.door)) return true;
        // No service asks itself by way of others: each asks those above it in the table.
        for (ups[0..next_up]) |*u| if (u.state == .runs and asks(u.s.reaches, x.door) and isUsed(u.s)) return true;
    }
    return false;
}

/// There may be something to watch again.
fn watchAgain() void {
    if (!watch_sleeps) return;
    watch_sleeps = false;
    signal(the_watch, 0);
}

/// Signal what that one waits on, with one badge of those it knows.
fn signal(who: usize, badge: Word) void {
    if (badge == 0) return wakes[who].signal();
    const cnode = machine.objects.cnode;
    cnode.mint(spare, 64, cnode, wakes[who].cptr(), 64, t.seL4_CanWrite, badge) catch |e| return fail("a signal: error.{s}", .{@errorName(e)});
    caps.Notification.from(spare).signal();
    cnode.delete(spare, 64) catch |e| fail("a signal: error.{s}", .{@errorName(e)});
}
/// A slot for that.
var spare: Word = 0;

var ear: Ear = .{};

/// Text from a process, which may be wrong about how much there is.
fn sayFor(who: usize, words: usize) void {
    var all: [t.seL4_MsgMaxLength]u64 = undefined;
    for (all[0..words], 0..) |*w, i| w.* = caps.getMR(i);
    var room: [rt.process.most_text]u8 = undefined;
    say(who, textIn(all[0..words], &room) orelse return fail("{s}text that is none", .{output.lines[who].name}));
}

/// Say what became of it.
fn tellEnd(who: usize, end: End) void {
    const name = output.lines[who].name;
    switch (end) {
        .fault => |w| print("{s}crashed, with fault {d}: 0x{x} 0x{x} 0x{x}\n", .{ name, w[0], w[1], w[2], w[3] }),
        .ended => |code| print("{s}ended, with {d}\n", .{ name, code }),
        .late => print("{s}does not answer\n", .{name}),
        .broken => |code| print("{s}can't go on, {d}\n", .{ name, code }),
        .wrong => |label| print("{s}sent something else, 0x{x}\n", .{ name, label }),
        .failed => |e| print("{s}error.{s}\n", .{ name, @errorName(e) }),
    }
}

/// What the table lets this speaker reach. What a driver sends has its number for a
/// badge, and 1.
fn gives(reaches: []const Reach, who: usize, number: usize, room: *[8]usb.Give) []const usb.Give {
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
            .ask => if (r.door == .files) files.msgs.badgeOf(number, runs) else who | if (r.reads_only) disk.msgs.badge_reads_only else 0,
            .ask_beyond => clock.msgs.most_clients,
        },
    };
    return room[0..reaches.len];
}

/// Make a service's process and have it run, until it says that it is ready. If that
/// fails, the process is as it was then.
fn launch(who: usize, first: bool) !void {
    const u = &ups[who];
    const s = u.s;
    ends[who] = null;
    u.unanswered = 0;
    u.busy = false;
    u.ready = false;
    // Of the one before, whose thread is gone: while the notification is bound to another
    // thread, this would be a fault of ours.
    _ = wakes[who].poll();
    u.state = .stopped;
    switch (s.device) {
        .timer => {
            try time.start(&machine, .{
                .image = s.image,
                .endpoint = ep,
                .badge = badgeOf(who),
                .fault_badge = badgeOf(who) + 1,
                .priority = s.priority,
                .room = s.room,
                .ticks = ticks,
                .origin = origin,
                .asked = doors.get(s.reaches[0].door),
            });
            u.state = .runs;
            // Those who were known to the one before.
            for (ups[0..next_up], 0..) |*x, i| if (x.state == .runs) if (wakenBy(x.s.woken, x.s.reaches)) |badge| try time.meet(&machine, i, wakes[i], badge);
            if (copies.program) |p| for (copies.here, first_program..) |here, i| {
                if (here) if (wakenBy(p.woken, p.reaches)) |badge| try time.meet(&machine, i, wakes[i], badge);
            };
            try time.run(&ear, badgeOf(who));
        },
        .none => {
            var spawner = machine.spawner();
            u.process = try .create(&spawner, .{
                .image = s.image,
                .endpoint = ep,
                .badge = badgeOf(who),
                .fault_badge = badgeOf(who) + 1,
                .priority = s.priority,
                .room = s.room,
                .arg = u.before << 8 | s.arg,
            });
            u.state = .runs;
            var room: [8]usb.Give = undefined;
            for (gives(s.reaches, who, u.number, &room)) |g| try u.process.give(&spawner, g.cap, g.slot, g.rights, g.badge);
            try canWake(&spawner, &u.process, who, s.woken, s.reaches);
            for (s.reaches) |r| if (r.data) |at| try diskBehind(r.door).share(&u.process, at);
            if (servesFiles(s)) try buffers.serve(&u.process);
            try u.process.start();
            try ear.expect(badgeOf(who), rt.process.ready_label);
        },
        .usb_controller => {
            const c = &controllers[u.number];
            var room: [8]usb.Give = undefined;
            try c.start(&machine, .{
                .image = s.image,
                .endpoint = ep,
                .badge = badgeOf(who),
                .fault_badge = badgeOf(who) + 1,
                .priority = s.priority,
                .arg = usb.msgs.arg_say | usb.msgs.arg_time,
                .room = s.room,
                .n = wakes[who],
                .gives = gives(s.reaches, who, u.number, &room),
            });
            u.state = .runs;
            if (timeRuns()) try time.meet(&machine, who, wakes[who], s.woken.interrupt);
            const found = try c.run(&machine, &ear, badgeOf(who), .{ .ticks = ticks, .quiet = !first });
            failures += found.ready.failures;
            keyboards[u.number] = found.ready.set_up;
            if (found.ready.works == 0) {
                note(who, .{ .broken = 0 });
                return error.Failed;
            }
        },
        .disk => |which| {
            const d = diskOf(which);
            try d.start(.{
                .image = s.image,
                .endpoint = ep,
                .badge = badgeOf(who),
                .fault_badge = badgeOf(who) + 1,
                .priority = s.priority,
                .arg = disk.msgs.arg_service,
                .room = s.room,
                .n = wakes[who],
                .service = doors.get(s.reaches[0].door),
            });
            u.state = .runs;
            try d.h.run(&d.driver, &ear, badgeOf(who), .{});
            try ear.expect(badgeOf(who), rt.process.ready_label);
        },
    }
    u.ready = true;
    handThreads();
}
/// Found on each controller.
var keyboards: [usb.msgs.most_drivers]usize = @splat(0);

fn timeRuns() bool {
    for (ups[0..next_up]) |*u| if (u.state == .runs and u.s.device == .timer) return true;
    return false;
}

/// The badge with which the time service signals who is woken like that.
fn wakenBy(w: Waking, reaches: []const Reach) ?Word {
    for (reaches) |r| {
        if (r.door == .time and r.way == .ask) break;
    } else return null;
    return switch (w) {
        .none => null,
        .interrupt, .bound => |badge| badge,
        .bound_and_slot => |x| x.badge,
        .slot => 1,
    };
}

/// Give a process what it is woken by, and make it known to the time service.
fn canWake(spawner: *proc.Spawner, p: *proc.Process, who: usize, w: Waking, reaches: []const Reach) !void {
    _ = wakes[who].poll();
    switch (w) {
        .none, .interrupt => {},
        .slot => |slot| try p.give(spawner, wakes[who].any(), slot, t.seL4_CanRead, 0),
        .bound => try p.tcb.bindNotification(wakes[who].any()),
        .bound_and_slot => |x| {
            try p.tcb.bindNotification(wakes[who].any());
            try p.give(spawner, wakes[who].any(), x.slot, t.seL4_CanRead, 0);
        },
    }
    if (wakenBy(w, reaches)) |badge| if (timeRuns()) try time.meet(&machine, who, wakes[who], badge);
}

/// Stop a service, wherever it is, reset its device, and take back all it had. For
/// good, if this fails: its memory may still be the device's.
fn stop(who: usize) !void {
    const u = &ups[who];
    if (u.state != .runs) return;
    u.state = .stopped;
    switch (u.s.device) {
        .none => {
            try u.process.stop();
            for (u.s.reaches) |r| if (r.data != null) try diskBehind(r.door).unshare();
            if (servesFiles(u.s)) try buffers.unserve();
            try u.process.deinit();
        },
        .timer => try time.stop(&machine),
        .usb_controller => try controllers[u.number].stop(&machine),
        .disk => |which| try diskOf(which).stop(),
    }
}

/// Start a service for the first time. False: it was given up.
fn begin(who: usize) bool {
    const before = machine.held();
    defer ups[who].slots = machine.held() - before;
    launch(who, true) catch |e| {
        note(who, .{ .failed = e });
        return replace(who);
    };
    return true;
}

/// Another one in the place of a service that failed. False: it was given up.
fn replace(who: usize) bool {
    const u = &ups[who];
    const name = output.lines[who].name;
    const held = machine.held();
    const memory = machine.objects.used();
    const had_all = u.state == .runs;
    while (true) {
        tellEnd(who, ends[who].?);
        count += 1;
        u.before += 1;
        const enough = u.failures.add(micros());
        stop(who) catch |e| {
            fail("{s}it can't be stopped: error.{s}", .{ name, @errorName(e) });
            giveUp(who);
            return false;
        };
        if (enough) {
            if (!u.s.trial) failures += 1;
            print("{s}given up\n", .{name});
            giveUp(who);
            return false;
        }
        if (launch(who, false)) break else |e| note(who, .{ .failed = e });
    }
    print("{s}there is another one\n", .{name});
    if (had_all and (machine.held() != held or machine.objects.used() != memory)) fail("slots in use: {d}, before {d}; bytes: {d}, before {d}", .{ machine.held(), held, machine.objects.used(), memory });
    askAgain(who);
    return true;
}
/// Failures of services.
var count: usize = 0;

/// Whoever may wait for an answer that the one before had to give makes the call again.
/// The kernel has them start anew what they wait for, so that this does no harm to one
/// who waits for something else. But a call that another service has taken is made twice.
fn askAgain(who: usize) void {
    const door = for (ups[who].s.reaches) |r| {
        if (r.way == .in) break r.door;
    } else return;
    for (ups[0..next_up], 0..) |*u, i| if (i != who and u.state == .runs and ends[i] == null and asks(u.s.reaches, door)) again(i, u.thread(), door);
    if (copies.program) |p| if (asks(p.reaches, door)) for (copies.here, 0..) |here, i| {
        if (here and ends[first_program + i] == null) again(first_program + i, copies.processes[i].tcb, door);
    };
}

fn asks(reaches: []const Reach, door: Door) bool {
    for (reaches) |r| if (r.door == door and r.way == .ask) return true;
    return false;
}

fn again(who: usize, thread: caps.TCB, door: Door) void {
    thread.@"resume"() catch |e| fail("error.{s}", .{@errorName(e)});
    // Its alarm is lost.
    if (door == .time) signal(who, switch (if (who < first_program) ups[who].s.woken else copies.program.?.woken) {
        .none, .slot => 0,
        .interrupt, .bound => |badge| badge,
        .bound_and_slot => |x| x.badge,
    });
}

/// Nobody is to wait for it.
fn giveUp(who: usize) void {
    const u = &ups[who];
    u.state = .given_up;
    ends[who] = null;
    if (u.s.device == .usb_controller) keyboards[u.number] = 0;
    standIn(who) catch |e| fail("{s}error.{s}", .{ output.lines[who].name, @errorName(e) });
    askAgain(who);
}

fn standIn(who: usize) !void {
    const u = &ups[who];
    const r = for (u.s.reaches) |r| {
        if (r.way == .in or r.way == .out and isHeard(u.s)) break r;
    } else return;
    var spawner = machine.spawner();
    u.process = try .create(&spawner, .{
        .image = @embedFile("init_gone_elf"),
        .endpoint = ep,
        .badge = badgeOf(who),
        .fault_badge = badgeOf(who) + 1,
        .priority = u.s.priority,
        .room = 64 * 1024,
        .arg = @intFromBool(r.way == .out),
    });
    u.stands_in = true;
    try u.process.give(&spawner, doors.get(r.door).any(), slots.door, if (r.way == .in) t.seL4_CanRead else t.seL4_CanWrite, if (r.way == .in) 0 else u.number + 1);
    try u.process.start();
}

/// Whether that is the service behind this door.
fn serves(s: *const Service, door: Door) bool {
    for (s.reaches) |r| if (r.door == door and (r.way == .in or r.way == .out)) return true;
    return false;
}

/// Never on the stick, where there are no disks.
inline fn servesFiles(s: *const Service) bool {
    return !options.stick and serves(s, .files);
}

/// The threads of services, for the program that is to break them.
fn handThreads() void {
    const p = copies.program orelse return;
    var spawner = machine.spawner();
    for (p.breaks, 0..) |door, k| for (ups[0..next_up]) |*u| if (u.state == .runs and serves(u.s, door)) for (copies.processes[0..p.priorities.len], copies.here[0..p.priorities.len]) |*x, here| if (here) {
        const slot = slots.threads + k * slots.thread_step + switch (u.s.device) {
            .usb_controller => slots.thread_keyboards + u.number,
            else => slots.thread_only,
        };
        // That of the one before is gone with it.
        x.cnode.delete(slot, x.cnode_bits) catch {};
        x.give(&spawner, u.thread().any(), slot, t.seL4_AllRights, 0) catch |e| fail("a thread: error.{s}", .{@errorName(e)});
    };
}

/// A number for a service.
fn enroll(s: *const Service, number: usize) ?usize {
    if (next_up == ups.len) {
        fail("{s}: one more than there is room for, left alone", .{s.name});
        return null;
    }
    const who = next_up;
    ups[who] = .{ .s = s, .number = number };
    ends[who] = null;
    next_up += 1;
    return who;
}

fn startDrivers(s: *const Service) !void {
    const device = s.device.usb_controller;
    var number: usize = 0;
    var works: usize = 0;
    var walk: host.Bus.Walk = .init(&machine.config);
    while (try walk.next()) |f| {
        if (f.class != device.class) continue;
        if (number == device.most) {
            fail("{s}: one more than there is room for, left alone", .{s.name});
            break;
        }
        const who = enroll(s, number) orelse break;
        const name = try std.fmt.bufPrint(&ups[who].name, "{s} {d}: ", .{ s.name, number });
        output.name(who, name);
        const a = f.address;
        print("{s}{x:0>2}:{x:0>2}.{d}, {x:0>4}:{x:0>4}\n", .{ name, a.bus, a.dev, a.func, f.vendor, f.device });
        const c = &controllers[number];
        c.number = number;
        c.f = f;
        c.has_driver = false;
        // The next one may still do.
        c.find(&machine) catch |e| {
            fail("{s}error.{s}", .{ name, @errorName(e) });
            next_up -= 1;
            continue;
        };
        number += 1;
        // What that took, the MSI-X table for one, stays. Its memory is for all its drivers.
        const before = machine.held();
        try c.prepare(&machine);
        const prepared = machine.held() - before;
        works += @intFromBool(begin(who));
        ups[who].slots += prepared;
    }
    print("services for {s}: {d}\n", .{ s.name, works });
}

fn startDisk(s: *const Service, which: Which) !void {
    const f = try disk.findNext(&machine.config, which.kind(), which.before()) orelse return print("no {s}\n", .{s.name});
    const who = enroll(s, 0) orelse return;
    const name = try std.fmt.bufPrint(&ups[who].name, "{s}: ", .{s.name});
    output.name(who, name);
    const a = f.address;
    print("{s}{x:0>2}:{x:0>2}.{d}, {x:0>4}:{x:0>4}\n", .{ name, a.bus, a.dev, a.func, f.vendor, f.device });
    const d = diskOf(which);
    d.open(&machine, which.kind(), f) catch |e| {
        fail("{s}error.{s}", .{ name, @errorName(e) });
        next_up -= 1;
        return;
    };
    // What that took, the MSI-X table, stays. Its memory is for all its drivers.
    const before = machine.held();
    try d.prepare(&machine, @backingInt(which));
    const prepared = machine.held() - before;
    print("{s}{s}\n", .{ name, if (begin(who)) "started" else "not started" });
    ups[who].slots += prepared;
}

fn startService(s: *const Service) !void {
    switch (s.device) {
        .usb_controller => return startDrivers(s),
        .disk => |which| return if (options.stick) unreachable else startDisk(s, which),
        else => {},
    }
    if (lacks(s.reaches)) |door| return print("no {s}: {s} is not started\n", .{ @tagName(door), s.name });
    const who = enroll(s, 0) orelse return;
    output.name(who, try std.fmt.bufPrint(&ups[who].name, "{s}: ", .{s.name}));
    if (std.mem.eql(u8, s.name, "watch")) the_watch = who;
    // For all that it will be, as with a device.
    const before = machine.held();
    if (servesFiles(s)) try buffers.prepare();
    const prepared = machine.held() - before;
    _ = begin(who);
    ups[who].slots += prepared;
}

/// The processes of a program, while it runs.
const Copies = struct {
    /// While all of it is there, and runs.
    program: ?*const Program = null,
    /// The last one that was started.
    started: *const Program = undefined,
    processes: [most_programs]proc.Process = undefined,
    here: [most_programs]bool = @splat(false),

    fn start(c: *Copies, p: *const Program, i: usize, arg: Word) !void {
        const who = first_program + i;
        ends[who] = null;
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
        var room: [8]usb.Give = undefined;
        for (gives(p.reaches, who, i, &room)) |g| try x.give(&spawner, g.cap, g.slot, g.rights, g.badge);
        try canWake(&spawner, x, who, p.woken, p.reaches);
        // A disk has one client at a time: the first of them.
        for (p.reaches) |r| if (r.data) |at| {
            if (options.stick) unreachable;
            if (r.door == .files) try buffers.give(i, x, at) else if (i == 0) try diskBehind(r.door).share(x, at);
        };
    }

    fn end(c: *Copies, i: usize) !void {
        output.gone(first_program + i) catch {};
        if (c.here[i]) for (c.started.reaches) |r| if (r.data != null) {
            if (options.stick) unreachable;
            if (r.door == .files) try buffers.take(i) else if (i == 0) try diskBehind(r.door).unshare();
        };
        if (c.here[i]) try c.processes[i].deinit();
        c.here[i] = false;
    }
};

var copies: Copies = .{};

inline fn diskBehind(door: Door) *disk.Disk {
    if (options.stick) unreachable;
    return diskOf(switch (door) {
        .virtio_disk => .virtio,
        .nvme_disk => .nvme,
        .files_disk => .files,
        else => unreachable, // the table
    });
}

/// The first service that is asked and that there is not. One that was given up answers.
fn lacks(reaches: []const Reach) ?Door {
    for (reaches) |r| {
        if (r.way != .ask) continue;
        for (ups[0..next_up]) |*u| {
            if (u.state != .off and serves(u.s, r.door)) break;
        } else return r.door;
    }
    return null;
}

/// Another one for each service that has failed.
fn look() void {
    for (1..next_up) |who| if (ends[who] != null and ups[who].state == .runs) {
        _ = replace(who);
    };
}

/// Start a program, all of its processes, and go on until they have ended.
fn runProgram(p: *const Program) !void {
    const n = p.priorities.len;
    std.debug.assert(n <= most_programs);
    copies.started = p;
    runs += 1;
    defer {
        copies.program = null;
        for (0..n) |i| copies.end(i) catch |e| fail("{s}: error.{s}", .{ p.name, @errorName(e) });
    }
    // For those who sleep: all do by then, a second from now. And for those who have
    // the keys: from how many drivers.
    var drivers: usize = 0;
    for (ups[0..next_up]) |*u| drivers += @intFromBool(u.state == .runs and u.s.device == .usb_controller);
    const base = micros() + 1_000_000;
    for (0..n) |i| try copies.start(p, i, if (p.needs_keyboard) drivers else base << 8 | p.arg << 4 | i);
    for (&ups) |*u| u.unanswered = 0;
    copies.program = p;
    handThreads();
    watchAgain();
    print("{s} starts\n", .{p.name});
    for (copies.processes[0..n]) |*x| try x.start();
    var left = n;
    var codes: u64 = 0;
    while (left != 0) {
        ear.hear();
        look();
        for (0..n) |i| {
            const end = ends[first_program + i] orelse continue;
            ends[first_program + i] = null;
            switch (end) {
                .ended => |code| codes +|= code,
                else => {
                    tellEnd(first_program + i, end);
                    return error.ProgramFailed;
                },
            }
            try copies.end(i);
            left -= 1;
        }
    }
    expectEq("it has ended, with", codes, 0);
}

/// Stop a service at the end of all, and see that it leaves nothing.
fn finish(who: usize) !void {
    const u = &ups[who];
    const name = output.lines[who].name;
    const was_given_up = u.state == .given_up;
    const before = machine.held();
    try stop(who);
    if (u.stands_in) try u.process.deinit();
    u.stands_in = false;
    print("{s}{s}\n", .{ name, if (was_given_up) "was given up" else "stopped" });
    if (u.s.device == .usb_controller) {
        const c = &controllers[u.number];
        expectEq("  pages still in use", c.pool.range.used, 0);
        // Its driver could not be stopped: then its memory is nobody else's.
        if (c.pool.range.used == 0) try c.finish();
    }
    if (u.s.device == .disk) {
        const d = diskOf(u.s.device.disk);
        expectEq("  pages still in use, but for the data", d.pool.range.used - disk.pagesFor(disk.msgs.data_len), 0);
        try d.finish();
    }
    if (servesFiles(u.s)) {
        for (buffers.all) |x| try buffers.pool.free(x);
        buffers.pool.deinit();
    }
    if (!was_given_up) expectEq("  slots with what it had", u.slots -% (before - machine.held()), 0);
    u.state = .off;
    output.gone(who) catch {};
}

fn countGivenUp() usize {
    var n: usize = 0;
    for (ups[0..next_up]) |*u| n += @intFromBool(u.state == .given_up);
    return n;
}

fn run(bi: *const t.seL4_BootInfo) !void {
    try machine.init(bi);
    const o = &machine.objects;
    ep = .from(try o.alloc(t.seL4_EndpointObject, 0));
    for (std.enums.values(Door)) |d| doors.set(d, .from(try o.alloc(t.seL4_EndpointObject, 0)));
    for (&wakes) |*n| n.* = .from(try o.alloc(t.seL4_NotificationObject, 0));
    spare = o.slots.alloc() orelse return error.OutOfSlots;
    print("{s} an IOMMU\n", .{if (machine.iommu() == null) "without" else "with"});
    try time.find(&machine);
    origin = usb.common.rdtsc();
    for (table) |*x| switch (x.*) {
        .service => |*s| {
            try startService(s);
            look();
        },
        .program => |*p| {
            if (p.needs_keyboard and std.mem.allEqual(usize, &keyboards, 0)) {
                print("no keyboard: {s} is not started\n", .{p.name});
                continue;
            }
            if (lacks(p.reaches)) |door| {
                print("no {s}: {s} is not started\n", .{ @tagName(door), p.name });
                continue;
            }
            const before = machine.held();
            const given_up = countGivenUp();
            runProgram(p) catch |e| fail("{s}: error.{s}", .{ p.name, @errorName(e) });
            // One that was replaced meanwhile has as much as before (replace). One that was
            // given up has left slots, and who stands in for it has some.
            if (countGivenUp() == given_up) expectEq("  slots with what it had", machine.held() -% before, 0);
        },
    };
    print("failures of services: {d}\n", .{count});
    // The time last, as the others have it signal them.
    var who = next_up;
    while (who != me + 1) {
        who -= 1;
        finish(who) catch |e| fail("{s}error.{s}", .{ output.lines[who].name, @errorName(e) });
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
    disk.second = ticks * 1000;
    rt.print("ZEL4-INIT-BEGIN\n", .{});
    run(bi) catch |e| fail("error.{s}", .{@errorName(e)});
    failures += usb.common.failures;
    rt.print("ZEL4-INIT-END failures={d}\n", .{failures});
    if (failures == 0) rt.print("ZEL4-INIT-OK\n", .{});
}

// SPDX-License-Identifier: BSD-2-Clause
//
// A program that user/init starts (M21 steps 2 and 3): it has lines typed, shows each,
// and ends with an empty one. It has the keys, the time, and a parent that prints what
// it says; where the keys come from it does not know. It waits for a key or for a time,
// whichever comes first: the notification that wakes it is bound to its thread.

const sel4 = @import("sel4");
const rt = @import("rt");
const line = @import("line");
const Time = @import("time").Time;
const slots = @import("slots.zig");
const breaking = @import("break.zig");
const caps = sel4.caps;
const Word = caps.Word;
const print = rt.print;
const msgs = line.protocol;

pub const rt_process = true;
pub const panic = rt.panic;

comptime {
    _ = rt;
}

const keys: caps.Endpoint = .from(msgs.slot_keys);
const time: Time = .{ .ep = .from(slots.time) };
/// Nobody types any more.
const patience = 120_000_000;

var down: line.Down = .{};
/// Messages that were none.
var bad: u64 = 0;
/// Drivers that send keys, and the one whose key came last.
var drivers: u64 = 0;
var last: u64 = 0;
/// How often another driver took the place of one.
var begun: usize = 0;

/// The key that a message tells of, or null: it is none.
fn keyIn(m: caps.Received) ?msgs.Key {
    const driver = m.badge -% 1;
    const len = m.info.get_length();
    if (driver < msgs.most_drivers) switch (m.info.get_label()) {
        msgs.label_begin => if (len == 0) {
            // Another driver, in the place of one that had keys down or not.
            _ = down.release(driver);
            begun += 1;
            return null;
        },
        rt.process.gone_label => if (len == 0) {
            // And none comes any more.
            _ = down.release(driver);
            drivers -|= 1;
            return null;
        },
        msgs.label_key => if (len == 1) if (msgs.Key.parse(caps.getMR(0))) |k| {
            last = driver;
            return if (down.take(driver, k)) k else null;
        },
        else => {},
    };
    bad += 1;
    return null;
}

/// The next key, or null: none came within so many microseconds.
fn next(us: u64) !?msgs.Key {
    // First the time, and then the alarm for it: the host may hold us up in between.
    const end = try time.now() +| us;
    while (drivers != 0) {
        // Each time: it is lost if the time service fails, and then we are signalled.
        try time.wakeAt(end);
        const m = keys.recv();
        // A signal changes the badge only. It may be of an alarm from before.
        if (m.badge == slots.badge_woken) {
            if (try time.now() < end) continue;
            return null;
        }
        if (keyIn(m)) |k| return k;
    }
    return error.Nobody;
}

fn character() !u8 {
    while (true) {
        const k = try next(patience) orelse return error.Nobody;
        if (k.change.char()) |c| return c;
    }
}

/// A key that is held is told again, by its driver, which is to sleep in between. It has
/// a higher priority: if it does not, this one runs only when the driver waits for it to
/// take the next key, and so finds one there each time.
fn hold() !void {
    print("Now hold any letter, until it says to let go:\n", .{});
    var again: usize = 0;
    var slept = false;
    while (again < 10) {
        const k = try next(patience) orelse return error.Nobody;
        // Another key begins anew.
        again = if (k.change.what == .again) again + 1 else 0;
        const m = keys.nbRecv();
        if (m.badge == 0 or m.badge == slots.badge_woken) {
            if (k.change.what == .again) slept = true;
        } else if (keyIn(m)) |x| again = if (x.change.what == .again) again + 1 else 0;
    }
    print("it was told again ten times{s}\nlet go\n", .{if (slept) ", and its driver slept in between" else ""});
    if (!slept) bad += 1;
    while (down.any()) _ = try next(patience) orelse return error.Nobody;
}

fn run() !void {
    // Its own three, its parent twice, the keys, the time, and a thread for each driver.
    var has: usize = 0;
    for (1..256) |slot| has += @intFromBool(sel4.sys.seL4_DebugCapIdentify(slot) != 0);
    print("caps I have: {d}\nPlease type lines. Backspace works, and an empty one ends it:\n", .{has});
    // Nobody was asked to yet.
    if (try next(50_000) == null) print("nothing typed so far\n", .{});
    var n: usize = 0;
    while (try oneLine()) n += 1;
    print("lines: {d}\n", .{n});
    try hold();
    for ([_][]const u8{ "crashes", "hangs" }, 0..) |how, i| {
        print("now the keyboard's driver {s}\n", .{how});
        const before = begun;
        const thread = slots.threads + slots.thread_keyboards + last;
        try if (i == 0) breaking.crash(thread) else breaking.hang(thread);
        // Nobody types meanwhile, so only the next one's first message comes.
        while (begun == before) {
            const m = keys.recv();
            if (m.badge != slots.badge_woken and keyIn(m) != null) return error.Nobody;
            if (drivers == 0) return error.Nobody;
        }
        print("there is another one\n", .{});
        if (!try oneLine()) return error.Nobody;
    }
}

/// Have one typed. False: it was empty.
fn oneLine() !bool {
    var l: line.Line = .{};
    print("> ", .{});
    while (true) {
        const c = try character();
        switch (l.add(c)) {
            .more => print("{c}", .{c}),
            // A screen can't go back.
            .fewer => print("\n> {s}", .{l.text()}),
            .ended => break print("\n", .{}),
            .nothing => {},
        }
    }
    if (l.len != 0) print("it reads: {s}\n", .{l.text()});
    return l.len != 0;
}

/// The argument: how many drivers there are.
pub fn main(arg: Word) void {
    drivers = arg;
    rt.sayTo(rt.process.slot_parent);
    run() catch |e| {
        print("\nFAIL: {s}\n", .{if (e == error.Nobody) "nothing more comes" else @errorName(e)});
        rt.exit(1);
    };
    if (bad + down.odd != 0) print("messages that were none: {d}; keys that were down already, or not: {d}\n", .{ bad, down.odd });
    rt.exit(bad + down.odd);
}

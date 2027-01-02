// SPDX-License-Identifier: BSD-2-Clause
//
// What the programs of user/init that have something typed do alike (M21 steps 2 to 5).
// They have the keys, the time, and a parent that prints what they say; where the keys
// come from they do not know. They wait for a key or for a time, whichever comes first:
// the notification that wakes them is bound to their thread.

const std = @import("std");
const sel4 = @import("sel4");
const rt = @import("rt");
pub const line = @import("line");
const Time = @import("time").Time;
const slots = @import("slots.zig");
const breaking = @import("break.zig");
const caps = sel4.caps;
const print = rt.print;
const msgs = line.protocol;

pub const keys: caps.Endpoint = .from(msgs.slot_keys);
pub const time: Time = .{ .ep = .from(slots.time) };
/// Nobody types any more, after so many microseconds without a key.
pub var patience: u64 = 120_000_000;

pub var down: line.Down = .{};
/// Messages that were none.
pub var bad: u64 = 0;
/// Drivers that send keys, and the one whose key came last.
pub var drivers: u64 = 0;
pub var last: u64 = 0;
/// How often another driver took the place of one.
pub var begun: usize = 0;

/// The keys that went down since this program has them.
var began: [msgs.most_drivers][msgs.most_keyboards]std.StaticBitSet(256) = @splat(@splat(.empty));

/// The key that a message tells of, or null: it is none.
pub fn keyIn(m: caps.Received) ?msgs.Key {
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
            // Of a key that went down before this program had the keys, such as the one
            // that ended the program before.
            const key = k.change.key;
            const known = &began[driver][k.keyboard];
            if (k.change.what == .down) known.set(key) else if (!known.isSet(key)) return null;
            return if (down.take(driver, k)) k else null;
        },
        else => {},
    };
    bad += 1;
    return null;
}

/// The next key, or null: none came within so many microseconds.
pub fn next(us: u64) !?msgs.Key {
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

pub fn character() !u8 {
    while (true) {
        const k = try next(patience) orelse return error.Nobody;
        if (k.change.char()) |c| return c;
    }
}

/// Have the driver whose key came last crash or hang, and wait for another one.
pub fn replaceDriver(how: enum { crashes, hangs }) !void {
    print("now the keyboard's driver {s}\n", .{@tagName(how)});
    const before = begun;
    const thread = slots.threads + slots.thread_keyboards + last;
    try switch (how) {
        .crashes => breaking.crash(thread),
        .hangs => breaking.hang(thread),
    };
    // Nobody types meanwhile, so only the next one's first message comes.
    while (begun == before) {
        const m = keys.recv();
        if (m.badge != slots.badge_woken and keyIn(m) != null) return error.Nobody;
        if (drivers == 0) return error.Nobody;
    }
    print("there is another one\n", .{});
}

/// Have a line typed.
pub fn oneLine() !line.Line {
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
    return l;
}

/// How `run` went, for the parent.
pub fn finish(result: anyerror!void) noreturn {
    result catch |e| {
        print("\nFAIL: {s}\n", .{if (e == error.Nobody) "nothing more comes" else @errorName(e)});
        rt.exit(1);
    };
    if (bad + down.odd != 0) print("messages that were none: {d}; keys that were down already, or not: {d}\n", .{ bad, down.odd });
    rt.exit(bad + down.odd);
}

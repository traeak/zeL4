// SPDX-License-Identifier: BSD-2-Clause
//
// A child of user/keyboard (M20 step 4): what the keys are for. It has an
// endpoint to which the drivers send them, and nothing of the USB controllers.
// A driver may go, with a key held, and another come: it goes on.
//
// In QEMU it asks for each key first, and says what came (tools/qemu-check
// presses them). Then, and on a real machine, it has a line typed, with Backspace
// to correct it, a key held, and lines of any kind.

const std = @import("std");
const sel4 = @import("sel4");
const rt = @import("rt");
const msgs = @import("protocol.zig");
const common = @import("common.zig");
const line = @import("line.zig");
const caps = sel4.caps;
const Word = caps.Word;
const print = rt.print;

pub const rt_process = true;
pub const panic = rt.panic;

comptime {
    _ = rt;
    if (msgs.slot_keys < rt.process.first_free) @compileError("the slot is taken");
}

const parent: caps.Endpoint = .from(rt.process.slot_parent);
const keys: caps.Endpoint = .from(msgs.slot_keys);

var down: line.Down = .{};
var done: msgs.Done = .{};

const Event = union(enum) {
    key: struct { usize, msgs.Key },
    /// A driver has begun, and so many keys that were down are not any more.
    begun: struct { usize, usize },
};

/// What comes next, or null: nothing within so many milliseconds. What a
/// driver says is not taken for granted.
fn next(ms: u64) ?Event {
    const end = common.now() + ms;
    while (true) {
        const m = keys.nbRecv();
        if (m.badge == 0) {
            if (end < common.now()) return null;
            // The drivers have the same priority.
            caps.yield();
            continue;
        }
        const driver = m.badge - 1;
        const len = m.info.get_length();
        if (driver < msgs.most_drivers) switch (m.info.get_label()) {
            msgs.label_begin => if (len == 0) return .{ .begun = .{ driver, down.release(driver) } },
            msgs.label_key => if (len == 1) if (msgs.Key.parse(caps.getMR(0))) |k| {
                if (down.take(driver, k)) return .{ .key = .{ driver, k } };
                continue;
            },
            else => {},
        };
        done.bad += 1;
    }
}

/// Ask for keys, and say what came of each, until it is escape with ctrl. No repetition:
/// how long a key is held here is the host's business.
fn pressAll() !void {
    var asked: usize = 0;
    var last = false;
    while (!last) : (asked += 1) {
        print("key?\n", .{});
        while (true) {
            const c = switch (next(60_000) orelse return error.Nothing) {
                .key => |k| k[1].change,
                .begun => continue,
            };
            if (c.what == .again) continue;
            print(" {s}{x:0>2}", .{ if (c.what == .down) "+" else "-", c.key });
            if (c.char()) |x| if (x < ' ') print("({d})", .{x}) else print("'{c}'", .{x});
            if (c.key == 0x29 and c.modifiers.ctrl()) last = true;
            if (!down.any()) break;
        }
        print("\n", .{});
    }
    print("  {d} times keys, by interrupt, from another process\n", .{asked});
}

/// A line, as it is typed. In QEMU without `repeats`: a busy host may take its
/// time to let go of a key.
fn readLine(l: *line.Line, repeats: bool) !void {
    l.* = .{};
    print("> ", .{});
    while (true) {
        const c = switch (next(120_000) orelse return error.Nothing) {
            .key => |k| c: {
                if (k[1].change.what == .again and !repeats) continue;
                break :c k[1].change.char() orelse continue;
            },
            .begun => continue,
        };
        switch (l.add(c)) {
            .more => print("{c}", .{c}),
            // The kernel's screen can't go back.
            .fewer => print("\n> {s}", .{l.text()}),
            .ended => return print("\n", .{}),
            .nothing => {},
        }
    }
}

/// Have a key held until it was told again eleven times. Whose it is.
fn hold() !usize {
    var since: u64 = 0;
    while (true) {
        const driver, const k = switch (next(120_000) orelse return error.Nothing) {
            .key => |k| k,
            .begun => continue,
        };
        const c = k.change;
        if (c.what == .down) {
            since = common.now();
            done.repeated = 0;
        }
        const x = c.char() orelse continue;
        if (' ' <= x) print("{c}", .{x});
        if (c.what != .again) continue;
        done.repeated += 1;
        if (done.repeated == 1) done.delay_ms = common.now() - since;
        if (done.repeated < 11) continue;
        done.ten_ms = common.now() - since - done.delay_ms;
        return driver;
    }
}

fn typing(repeats: bool) !void {
    var l: line.Line = .{};
    print("\nPlease type this line, and then Enter. Backspace works, and there are three tries:\n\n  {s}\n\n", .{msgs.wanted});
    for (0..3) |_| {
        try readLine(&l, repeats);
        const right = std.mem.eql(u8, l.text(), msgs.wanted);
        done.line = @backingInt(if (right) msgs.Line.right else msgs.Line.wrong);
        print("{s}\n", .{if (right) "That is right." else "That is something else."});
        if (right) break;
    }

    print("\nNow hold any letter, until it says to let go:\n", .{});
    const driver = try hold();
    print("\nkeep holding it: its driver is stopped, and another one started\n", .{});
    caps.setMR(0, driver);
    parent.send(caps.message(msgs.label_held, 1, 0));
    // What the old one still sent comes first.
    while (true) switch (next(60_000) orelse return error.Nothing) {
        .key => {},
        .begun => |b| if (b[0] == driver) {
            done.released = b[1];
            break;
        },
    };
    print("let go\n", .{});
    // A keyboard may tell the new one that it is down.
    const end = common.now() + 120_000;
    while (next(500) != null or down.any()) if (end < common.now()) return error.Nothing;

    print("\nNow lines of your own. Backspace works, and an empty line ends it:\n\n", .{});
    while (done.lines < 20) {
        try readLine(&l, repeats);
        if (l.len == 0) break;
        done.lines += 1;
        done.characters += l.len;
        print("it reads: {s}\n", .{l.text()});
    }
}

fn run(all: bool) !void {
    if (all) try pressAll();
    try typing(!all);
}

/// The argument: ticks in a millisecond, and in bit 0 whether to ask for each
/// key first.
pub fn main(arg: Word) void {
    common.ticks = arg >> 1;
    run(arg & 1 != 0) catch print("\nnothing more came\n", .{});
    done.odd = down.odd;
    common.put(0, done);
    var n = comptime common.words(msgs.Done);
    for (down.pressed) |driver| for (driver) |x| {
        caps.setMR(n, x);
        n += 1;
    };
    _ = parent.call(caps.message(msgs.label_done, n, 0));
}

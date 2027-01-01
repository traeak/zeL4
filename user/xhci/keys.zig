// SPDX-License-Identifier: BSD-2-Clause
//
// What a USB keyboard says in its reports of the fixed ("boot") form, as keys
// that go down and up, with the characters of the US layout, and repetition of
// the last one while it is held (M20). Pure: the caller has the clock. The
// reports come from a device, so any eight bytes will do.
//
// What is told, and in which order, follows FreeBSD's driver
// (sys/dev/hid/hkbd.c), whose notice this is:
//
// Copyright (c) 1998 The NetBSD Foundation, Inc.
// All rights reserved.
//
// This code is derived from software contributed to The NetBSD Foundation
// by Lennart Augustsson (lennart@augustsson.net) at
// Carlstedt Research & Technology.
//
// Redistribution and use in source and binary forms, with or without
// modification, are permitted provided that the following conditions
// are met:
// 1. Redistributions of source code must retain the above copyright
//    notice, this list of conditions and the following disclaimer.
// 2. Redistributions in binary form must reproduce the above copyright
//    notice, this list of conditions and the following disclaimer in the
//    documentation and/or other materials provided with the distribution.
//
// THIS SOFTWARE IS PROVIDED BY THE NETBSD FOUNDATION, INC. AND CONTRIBUTORS
// ``AS IS'' AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED
// TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR
// PURPOSE ARE DISCLAIMED.  IN NO EVENT SHALL THE FOUNDATION OR CONTRIBUTORS
// BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR
// CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF
// SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS
// INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN
// CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE)
// ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE
// POSSIBILITY OF SUCH DAMAGE.

const std = @import("std");

/// One of modifiers, a byte of nothing, and up to six keys that are down.
pub const Report = [8]u8;

/// The bits of a report's first byte, and the keys 0xe0 to 0xe7.
pub const Modifiers = packed struct(u8) {
    left_ctrl: bool = false,
    left_shift: bool = false,
    left_alt: bool = false,
    left_gui: bool = false,
    right_ctrl: bool = false,
    right_shift: bool = false,
    right_alt: bool = false,
    right_gui: bool = false,

    pub fn ctrl(m: Modifiers) bool {
        return m.left_ctrl or m.right_ctrl;
    }
    pub fn shift(m: Modifiers) bool {
        return m.left_shift or m.right_shift;
    }
    /// Those with which a key is no character.
    pub fn other(m: Modifiers) bool {
        return m.left_alt or m.right_alt or m.left_gui or m.right_gui;
    }
};

const first_modifier = 0xe0;
const caps_lock = 0x39;
/// Keys 1 to 3 are none, but that something is wrong: more are down than it
/// can tell, for one.
const last_trouble = 3;

pub const Change = struct {
    /// The key's number, of the "HID Usage Tables".
    key: u8,
    what: enum { down, up, again },
    modifiers: Modifiers,
    caps: bool,

    /// The character, unless it has none or was let go.
    pub fn char(c: Change) ?u8 {
        if (c.what == .up or c.modifiers.other()) return null;
        const pair = characters(c.key) orelse return null;
        const plain = pair[0];
        const letter = 'a' <= plain and plain <= 'z';
        if (c.modifiers.ctrl()) return if (letter) plain - 'a' + 1 else null;
        return pair[@intFromBool(c.modifiers.shift() != (letter and c.caps))];
    }
};

const table = "abcdefghijklmnopqrstuvwxyz1234567890\n\x1b\x08\t -=[]\\\\;'`,./";
const shifted = "ABCDEFGHIJKLMNOPQRSTUVWXYZ!@#$%^&*()\n\x1b\x08\t _+{}||:\"~<>?";
const first_character = 4;
/// Of the block of numbers, as if its lock were always on.
const pad = "/*-+\n1234567890.";
const first_pad = 0x54;
comptime {
    std.debug.assert(table.len == shifted.len and first_character + table.len == caps_lock);
    std.debug.assert(first_pad + pad.len == 0x64);
}

/// Without shift and with it.
fn characters(key: u8) ?[2]u8 {
    if (first_character <= key and key - first_character < table.len) return .{ table[key - first_character], shifted[key - first_character] };
    if (first_pad <= key and key - first_pad < pad.len) return @splat(pad[key - first_pad]);
    // The key that US keyboards do not have, beside the left shift.
    return if (key == 0x64) .{ '\\', '|' } else null;
}

/// The most that one report can say: six up, six down, and all modifiers.
pub const most_changes = 20;

pub const Keys = struct {
    before: Report = @splat(0),
    caps: bool = false,
    /// The last that went down, while it is down, and when it is told again.
    held: ?struct { key: u8, at_ms: u64 } = null,
    /// Reports that said that something is wrong.
    trouble: usize = 0,

    pub const delay_ms = 500;
    pub const interval_ms = 33;

    /// What has changed since the last report: keys up, modifiers up,
    /// modifiers down, keys down.
    pub fn feed(k: *Keys, report: Report, now_ms: u64, room: *[most_changes]Change) []Change {
        // Then none of its keys is to be believed.
        for (report[2..]) |key| if (key != 0 and key <= last_trouble) {
            k.trouble += 1;
            return room[0..0];
        };
        var n: usize = 0;
        var modifiers = k.before[0];
        for (k.before[2..], 2..) |key, i| {
            if (!isKey(k.before, i) or has(report, key)) continue;
            if (k.held) |h| if (h.key == key) {
                k.held = null;
            };
            room[n] = k.change(key, .up, modifiers);
            n += 1;
        }
        for ([_]bool{ false, true }) |down| for (0..8) |i| {
            const bit = @as(u8, 1) << @intCast(i);
            if ((modifiers ^ report[0]) & bit == 0 or (report[0] & bit != 0) != down) continue;
            modifiers ^= bit;
            room[n] = k.change(first_modifier + @as(u8, @intCast(i)), if (down) .down else .up, modifiers);
            n += 1;
        };
        for (report[2..], 2..) |key, i| {
            if (!isKey(report, i) or has(k.before, key)) continue;
            if (key == caps_lock) k.caps = !k.caps else k.held = .{ .key = key, .at_ms = now_ms + delay_ms };
            room[n] = k.change(key, .down, modifiers);
            n += 1;
        }
        k.before = report;
        return room[0..n];
    }

    /// The key that is held, once it is time to tell it again.
    pub fn repeat(k: *Keys, now_ms: u64) ?Change {
        const h = &(k.held orelse return null);
        if (now_ms < h.at_ms) return null;
        // From now on: none is made up for that nobody asked for in time.
        k.held.?.at_ms = now_ms + interval_ms;
        return k.change(h.key, .again, k.before[0]);
    }

    /// When that is, or null: none is held.
    pub fn repeatAt(k: *const Keys) ?u64 {
        return if (k.held) |h| h.at_ms else null;
    }

    pub fn anyDown(k: *const Keys) bool {
        return k.before[0] != 0 or !std.mem.allEqual(u8, k.before[2..], 0);
    }

    /// The keyboard has gone, or has forgotten: all keys are up.
    pub fn release(k: *Keys, room: *[most_changes]Change) []Change {
        return k.feed(@splat(0), 0, room);
    }

    fn change(k: *const Keys, key: u8, what: @FieldType(Change, "what"), modifiers: u8) Change {
        return .{ .key = key, .what = what, .modifiers = @bitCast(modifiers), .caps = k.caps };
    }

    /// Whether there is a key in that place, and in none before it. The
    /// modifiers have their own byte.
    fn isKey(report: Report, i: usize) bool {
        const key = report[i];
        return key != 0 and !(first_modifier <= key and key < first_modifier + 8) and std.mem.indexOfScalar(u8, report[2..i], key) == null;
    }

    fn has(report: Report, key: u8) bool {
        return std.mem.indexOfScalar(u8, report[2..], key) != null;
    }
};

const testing = std.testing;

/// What came, in short: key and + - or =, and its character.
fn told(changes: []const Change, room: []u8) ![]const u8 {
    var w: std.Io.Writer = .fixed(room);
    for (changes, 0..) |c, i| {
        if (i != 0) try w.writeByte(' ');
        try w.print("{s}{x:0>2}", .{ switch (c.what) {
            .down => "+",
            .up => "-",
            .again => "=",
        }, c.key });
        if (c.char()) |ch| if (' ' < ch) try w.print("{c}", .{ch}) else try w.print("({d})", .{ch});
    }
    return w.buffered();
}

fn says(k: *Keys, report: Report, now: u64, want: []const u8) !void {
    var room: [most_changes]Change = undefined;
    var text: [400]u8 = undefined;
    try testing.expectEqualStrings(want, try told(k.feed(report, now, &room), &text));
}

test "keys down and up, and in which order" {
    var k: Keys = .{};
    try says(&k, @splat(0), 0, "");
    try says(&k, .{ 0, 0, 4, 0, 0, 0, 0, 0 }, 0, "+04a");
    try says(&k, .{ 0, 0, 4, 0, 0, 0, 0, 0 }, 0, "");
    // Another one, and the places change.
    try says(&k, .{ 0, 0, 5, 4, 0, 0, 0, 0 }, 0, "+05b");
    try says(&k, .{ 0, 0, 5, 0, 0, 0, 0, 0 }, 0, "-04");
    // All at once: shift holds for the keys that go down with it.
    try says(&k, .{ 0x02, 0, 0x1e, 6, 0, 0, 0, 0 }, 0, "-05 +e1 +1e! +06C");
    try says(&k, .{ 0x20, 0, 7, 0, 0, 0, 0, 0 }, 0, "-1e -06 -e1 +e5 +07D");
    try testing.expect(k.anyDown());
    // A key goes down when shift goes up: a small one.
    try says(&k, .{ 0, 0, 7, 8, 0, 0, 0, 0 }, 0, "-e5 +08e");
    try says(&k, @splat(0), 0, "-07 -08");
    try testing.expect(!k.anyDown());
    try says(&k, .{ 0xff, 0, 4, 5, 6, 7, 8, 9 }, 0, "+e0 +e1 +e2 +e3 +e4 +e5 +e6 +e7 +04 +05 +06 +07 +08 +09");
    try says(&k, .{ 0, 0, 10, 11, 12, 13, 14, 15 }, 0, "-04 -05 -06 -07 -08 -09 -e0 -e1 -e2 -e3 -e4 -e5 -e6 -e7 +0ag +0bh +0ci +0dj +0ek +0fl");
    var room: [most_changes]Change = undefined;
    try testing.expectEqual(6, k.release(&room).len);
    try testing.expectEqual(null, k.held);
}

test "too many, and what no keyboard should say" {
    var k: Keys = .{};
    try says(&k, .{ 2, 0, 4, 5, 0, 0, 0, 0 }, 0, "+e1 +04A +05B");
    // With other modifiers: nothing of it counts.
    try says(&k, .{ 0, 0, 1, 1, 1, 1, 1, 1 }, 0, "");
    try says(&k, .{ 0, 0, 0, 0, 0, 0, 0, 2 }, 0, "");
    try says(&k, .{ 0, 0, 3, 0, 0, 0, 0, 0 }, 0, "");
    try testing.expectEqual(3, k.trouble);
    // It goes on from the last that counted.
    try says(&k, .{ 2, 0, 5, 6, 0, 0, 0, 0 }, 0, "-04 +06C");
    // One key twice, with gaps, and modifiers where keys are.
    try says(&k, .{ 0, 9, 0, 7, 0, 7, 0xe1, 0xff }, 0, "-05 -06 -e1 +07d +ff");
    try says(&k, .{ 0, 0, 7, 0, 0, 0, 0, 0 }, 0, "-ff");
    try says(&k, @splat(0), 0, "-07");
    // Any bytes at all: never more than there is room for.
    var random: std.Random.DefaultPrng = .init(20);
    var room: [most_changes]Change = undefined;
    for (0..20_000) |i| {
        var r: Report = undefined;
        random.random().bytes(&r);
        if (i % 2 == 0) for (r[2..]) |*x| {
            x.* = x.* % 8 + 4;
        };
        for (k.feed(r, i, &room)) |c| _ = c.char();
        _ = k.repeat(i + 600);
    }
}

test "characters" {
    // The numbers are from the "HID Usage Tables", key by key.
    const plain = [_]struct { u8, u8, u8 }{
        .{ 0x04, 'a', 'A' },  .{ 0x10, 'm', 'M' }, .{ 0x14, 'q', 'Q' }, .{ 0x1a, 'w', 'W' }, .{ 0x1c, 'y', 'Y' },  .{ 0x1d, 'z', 'Z' },
        .{ 0x1e, '1', '!' },  .{ 0x1f, '2', '@' }, .{ 0x20, '3', '#' }, .{ 0x23, '6', '^' }, .{ 0x24, '7', '&' },  .{ 0x26, '9', '(' },
        .{ 0x27, '0', ')' },  .{ 0x28, 10, 10 },   .{ 0x29, 27, 27 },   .{ 0x2a, 8, 8 },     .{ 0x2b, 9, 9 },      .{ 0x2c, ' ', ' ' },
        .{ 0x2d, '-', '_' },  .{ 0x2e, '=', '+' }, .{ 0x2f, '[', '{' }, .{ 0x30, ']', '}' }, .{ 0x31, '\\', '|' }, .{ 0x33, ';', ':' },
        .{ 0x34, '\'', '"' }, .{ 0x35, '`', '~' }, .{ 0x36, ',', '<' }, .{ 0x37, '.', '>' }, .{ 0x38, '/', '?' },  .{ 0x54, '/', '/' },
        .{ 0x57, '+', '+' },  .{ 0x58, 10, 10 },   .{ 0x59, '1', '1' }, .{ 0x61, '9', '9' }, .{ 0x62, '0', '0' },  .{ 0x63, '.', '.' },
        .{ 0x64, '\\', '|' },
    };
    for (plain) |p| for ([_]Modifiers{ .{}, .{ .left_shift = true }, .{ .right_shift = true } }, [_]u8{ p[1], p[2], p[2] }) |m, want| {
        try testing.expectEqual(want, (Change{ .key = p[0], .what = .down, .modifiers = m, .caps = false }).char());
        try testing.expectEqual(want, (Change{ .key = p[0], .what = .again, .modifiers = m, .caps = false }).char());
        try testing.expectEqual(null, (Change{ .key = p[0], .what = .up, .modifiers = m, .caps = false }).char());
    };
    for ([_]u8{ 0, 1, 3, 0x39, 0x3a, 0x45, 0x4f, 0x53, 0x65, 0xe1, 0xff }) |key| try testing.expectEqual(null, (Change{ .key = key, .what = .down, .modifiers = .{}, .caps = false }).char());
    // ctrl, and those that make no character.
    try testing.expectEqual(3, (Change{ .key = 6, .what = .down, .modifiers = .{ .right_ctrl = true }, .caps = true }).char());
    try testing.expectEqual(26, (Change{ .key = 0x1d, .what = .down, .modifiers = .{ .left_ctrl = true, .left_shift = true }, .caps = false }).char());
    try testing.expectEqual(null, (Change{ .key = 0x1e, .what = .down, .modifiers = .{ .left_ctrl = true }, .caps = false }).char());
    for ([_]Modifiers{ .{ .left_alt = true }, .{ .right_alt = true }, .{ .left_gui = true }, .{ .right_gui = true, .left_shift = true } }) |m| {
        try testing.expectEqual(null, (Change{ .key = 4, .what = .down, .modifiers = m, .caps = false }).char());
    }
}

test "caps lock" {
    var k: Keys = .{};
    try says(&k, .{ 0, 0, 0x39, 0, 0, 0, 0, 0 }, 0, "+39");
    // Held, it is told once, and changes nothing again.
    try testing.expectEqual(null, k.repeat(10_000));
    try says(&k, .{ 0, 0, 0x39, 4, 0x1e, 0, 0, 0 }, 0, "+04A +1e1");
    try says(&k, .{ 2, 0, 5, 0x1f, 0, 0, 0, 0 }, 0, "-39 -04 -1e +e1 +05b +1f@");
    try says(&k, .{ 0, 0, 0x39, 0, 0, 0, 0, 0 }, 0, "-05 -1f -e1 +39");
    try says(&k, .{ 0, 0, 4, 0, 0, 0, 0, 0 }, 0, "-39 +04a");
}

test "repetition" {
    var k: Keys = .{};
    try testing.expectEqual(null, k.repeat(0));
    try testing.expectEqual(null, k.repeatAt());
    try says(&k, .{ 0, 0, 4, 0, 0, 0, 0, 0 }, 1000, "+04a");
    try testing.expectEqual(null, k.repeat(1499));
    try testing.expectEqual(1500, k.repeatAt().?);
    try testing.expectEqual('a', k.repeat(1500).?.char());
    try testing.expectEqual(1533, k.repeatAt().?);
    try testing.expectEqual(null, k.repeat(1532));
    // With shift from now on, which begins nothing anew.
    try says(&k, .{ 2, 0, 4, 0, 0, 0, 0, 0 }, 1532, "+e1");
    const again = k.repeat(1533).?;
    try testing.expectEqual('A', again.char());
    try testing.expectEqual(.again, again.what);
    // Nobody asked for long: one, not many.
    try testing.expect(k.repeat(9000) != null);
    try testing.expectEqual(null, k.repeat(9032));
    // Another one: the last counts, also when the first goes up.
    try says(&k, .{ 0, 0, 4, 5, 0, 0, 0, 0 }, 9040, "-e1 +05b");
    try testing.expectEqual(null, k.repeat(9539));
    try says(&k, .{ 0, 0, 5, 0, 0, 0, 0, 0 }, 9539, "-04");
    try testing.expectEqual('b', k.repeat(9540).?.char());
    // Too many: it is still held. When it goes up, nothing is.
    try says(&k, .{ 0, 0, 1, 1, 1, 1, 1, 1 }, 9541, "");
    try testing.expect(k.repeat(9573) != null);
    try says(&k, .{ 0, 0, 4, 5, 0, 0, 0, 0 }, 9600, "+04a");
    try says(&k, .{ 0, 0, 5, 0, 0, 0, 0, 0 }, 9601, "-04");
    try testing.expectEqual(null, k.repeat(20_000));
}

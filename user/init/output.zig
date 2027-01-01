// SPDX-License-Identifier: BSD-2-Clause
//
// What the services and programs of user/init say, on one screen (M21 step 2).
// Each sends text as it has it, a prompt or a single character too, and init is
// the only one that prints. A line belongs to one speaker: who says something
// while another's line has no end yet gets a new one, and then the other's is
// shown again, as far as it was. A screen can't go back.

const std = @import("std");
const Writer = std.Io.Writer;

pub const most_speakers = 16;

pub const Output = struct {
    w: *Writer,
    lines: [most_speakers]Line = @splat(.{}),
    /// Whose line has no end yet on the screen.
    at: ?usize = null,
    /// Whose line was interrupted.
    waiting: ?usize = null,

    const Line = struct {
        name: []const u8 = "",
        room: [200]u8 = undefined,
        len: usize = 0,
    };

    /// What is before each of a speaker's lines.
    pub fn name(o: *Output, who: usize, text: []const u8) void {
        o.lines[who].name = text;
    }

    pub fn say(o: *Output, who: usize, text: []const u8) Writer.Error!void {
        for (text) |c| {
            const l = &o.lines[who];
            if (o.at != who) {
                if (o.at) |other| {
                    try o.w.writeByte('\n');
                    o.waiting = other;
                }
                try o.begin(who);
            }
            if (c == '\n') {
                try o.w.writeByte('\n');
                l.len = 0;
                o.at = null;
                continue;
            }
            // Nothing else has a say in what the screen does.
            const x = if (c < ' ' or '~' < c) '?' else c;
            try o.w.writeByte(x);
            // So much of it is shown again.
            if (l.len < l.room.len) {
                l.room[l.len] = x;
                l.len += 1;
            }
        }
        if (o.at == null) if (o.waiting) |other| {
            o.waiting = null;
            if (o.lines[other].len != 0) try o.begin(other);
        };
    }

    fn begin(o: *Output, who: usize) Writer.Error!void {
        const l = &o.lines[who];
        try o.w.writeAll(l.name);
        try o.w.writeAll(l.room[0..l.len]);
        o.at = who;
        if (o.waiting == who) o.waiting = null;
    }

    /// Nothing more comes from it, and its line has an end.
    pub fn gone(o: *Output, who: usize) Writer.Error!void {
        if (o.at == who) try o.say(who, "\n");
        o.lines[who] = .{};
        if (o.waiting == who) o.waiting = null;
    }
};

/// The text of a message (rt.process.text_label): how many bytes, and then these,
/// eight in a word. Null: there is not as much as it says.
pub fn textIn(words: []const u64, room: []u8) ?[]const u8 {
    if (words.len == 0) return null;
    const len = words[0];
    if ((words.len - 1) * 8 < len or room.len < (words.len - 1) * 8) return null;
    for (words[1..], 0..) |w, i| std.mem.writeInt(u64, room[i * 8 ..][0..8], w, .little);
    return room[0..@intCast(len)];
}

const testing = std.testing;

test "text in a message" {
    var room: [24]u8 = undefined;
    const ab = std.mem.readInt(u64, "abcdefgh", .little);
    try testing.expectEqualStrings("abcdefghabc", textIn(&.{ 11, ab, ab }, &room).?);
    try testing.expectEqualStrings("abcdefgh", textIn(&.{ 8, ab }, &room).?);
    try testing.expectEqualStrings("", textIn(&.{0}, &room).?);
    // More than there is, also by so much that a sum would wrap, and than fits here.
    for ([_][]const u64{ &.{}, &.{1}, &.{ 9, ab }, &.{ std.math.maxInt(u64), ab }, &.{ 1, ab, ab, ab, ab } }) |bad| try testing.expectEqual(null, textIn(bad, &room));
}

const Test = struct {
    room: [2048]u8 = undefined,
    w: Writer = undefined,
    o: Output = undefined,

    fn init(x: *Test) void {
        x.w = .fixed(&x.room);
        x.o = .{ .w = &x.w };
        x.o.name(0, "init: ");
        x.o.name(1, "a: ");
        x.o.name(2, "b: ");
    }

    fn expect(x: *Test, want: []const u8) !void {
        try testing.expectEqualStrings(want, x.w.buffered());
        x.w.end = 0;
    }
};

test "whole lines" {
    var x: Test = .{};
    x.init();
    try x.o.say(1, "one\ntwo\n");
    try x.o.say(2, "three\n");
    try x.o.say(1, "\n");
    try x.expect("a: one\na: two\nb: three\na: \n");
}

test "a line in pieces, and an empty piece" {
    var x: Test = .{};
    x.init();
    for ([_][]const u8{ "> ", "", "a", "b", "\n", "> " }) |s| try x.o.say(3, s);
    try x.expect("> ab\n> ");
    try x.o.say(3, "c");
    try x.expect("c");
}

test "a line that is interrupted is shown again" {
    var x: Test = .{};
    x.init();
    try x.o.say(3, "> Hel");
    try x.expect("> Hel");
    try x.o.say(1, "gone\nback\n");
    try x.expect("\na: gone\na: back\n> Hel");
    try x.o.say(3, "lo\n");
    try x.expect("lo\n");
    try x.o.say(1, "more\n");
    try x.expect("a: more\n");
}

test "interrupted by a line that has no end yet either" {
    var x: Test = .{};
    x.init();
    try x.o.say(3, "> Hel");
    try x.o.say(1, "wai");
    try x.expect("> Hel\na: wai");
    // The first goes on, and the other has its turn again when that has ended.
    try x.o.say(3, "l");
    try x.expect("\n> Hell");
    try x.o.say(3, "o\n");
    try x.expect("o\na: wai");
    try x.o.say(1, "ting\n");
    try x.expect("ting\n");
    try x.o.say(3, "> ");
    try x.expect("> ");
}

test "what a screen would take for something else" {
    var x: Test = .{};
    x.init();
    try x.o.say(1, "\x1b[2J\r\x00\xff~ \x7f\n");
    try x.expect("a: ?[2J???~ ?\n");
}

test "longer than what is kept" {
    var x: Test = .{};
    x.init();
    const long: [300]u8 = @splat('x');
    try x.o.say(1, &long);
    try x.expect("a: " ++ long);
    try x.o.say(2, "b\n");
    try x.expect("\nb: b\na: " ++ long[0..200]);
    try x.o.say(1, "\ny\n");
    try x.expect("\na: y\n");
}

test "one that is gone, with a line that has no end, or is waiting" {
    var x: Test = .{};
    x.init();
    try x.o.say(1, "half");
    try x.o.gone(1);
    try x.expect("a: half\n");
    try x.o.say(1, "no name\n");
    try x.expect("no name\n");
    try x.o.say(2, "half");
    try x.o.say(3, "> ");
    try x.o.gone(2);
    try x.expect("b: half\n> ");
    try x.o.say(3, "\n");
    try x.expect("\n");
}

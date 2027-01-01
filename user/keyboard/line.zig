// SPDX-License-Identifier: BSD-2-Clause
//
// What a client does with keys (M20 step 4): which are down, whatever becomes
// of the drivers, and a line that is typed.

const std = @import("std");
pub const protocol = @import("protocol.zig");
const Key = protocol.Key;

/// The keys that are down, by driver and keyboard.
pub const Down = struct {
    set: [protocol.most_drivers][protocol.most_keyboards]Set = @splat(@splat(.empty)),
    /// How many went down.
    pressed: [protocol.most_drivers][protocol.most_keyboards]usize = @splat(@splat(0)),
    /// Those that went down twice, or up, or were told again, without having
    /// been down.
    odd: usize = 0,

    const Set = std.StaticBitSet(256);

    /// Whether it is to be believed.
    pub fn take(d: *Down, driver: usize, k: Key) bool {
        const set = &d.set[driver][k.keyboard];
        const key = k.change.key;
        if (set.isSet(key) == (k.change.what == .down)) {
            d.odd += 1;
            return false;
        }
        switch (k.change.what) {
            .down => {
                set.set(key);
                d.pressed[driver][k.keyboard] += 1;
            },
            .up => set.unset(key),
            .again => {},
        }
        return true;
    }

    /// There is another driver in that one's place: none of its keys is down.
    /// How many were.
    pub fn release(d: *Down, driver: usize) usize {
        var n: usize = 0;
        for (&d.set[driver]) |*s| {
            n += s.count();
            s.* = .empty;
        }
        return n;
    }

    pub fn any(d: *const Down) bool {
        for (d.set) |driver| for (driver) |s| if (s.count() != 0) return true;
        return false;
    }
};

/// A line that is typed.
pub const Line = struct {
    room: [70]u8 = undefined,
    len: usize = 0,

    pub const What = enum {
        /// It has one more character, or one fewer.
        more,
        fewer,
        /// Enter.
        ended,
        /// There was nothing to take away, no room, or no such character.
        nothing,
    };

    pub fn text(l: *const Line) []const u8 {
        return l.room[0..l.len];
    }

    pub fn add(l: *Line, c: u8) What {
        switch (c) {
            '\n' => return .ended,
            8 => {
                if (l.len == 0) return .nothing;
                l.len -= 1;
                return .fewer;
            },
            ' '...'~' => {
                if (l.len == l.room.len) return .nothing;
                l.room[l.len] = c;
                l.len += 1;
                return .more;
            },
            else => return .nothing,
        }
    }
};

const testing = std.testing;

fn keyOf(key: u8, what: @FieldType(@FieldType(Key, "change"), "what")) Key {
    return .{ .keyboard = 1, .change = .{ .key = key, .what = what, .modifiers = .{}, .caps = false } };
}

test "a key's word" {
    for ([_]Key{
        keyOf(4, .down),
        keyOf(0xe7, .up),
        .{ .keyboard = 3, .change = .{ .key = 0xff, .what = .again, .modifiers = .{ .left_shift = true, .right_gui = true }, .caps = true } },
    }) |k| try testing.expectEqual(k, Key.parse(k.word()).?);
    const good = keyOf(4, .down).word();
    try testing.expectEqual(0x1_0000_0004, good);
    // What can't be one: of the other bits each, a keyboard too many, and no such change.
    for (25..32) |i| try testing.expectEqual(null, Key.parse(good | @as(u64, 1) << @intCast(i)));
    for (34..64) |i| try testing.expectEqual(null, Key.parse(good | @as(u64, 1) << @intCast(i)));
    try testing.expectEqual(null, Key.parse(good | 3 << 8));
    try testing.expectEqual(null, Key.parse(good | 0x80 << 8));
}

test "keys that are down, when their driver goes" {
    var d: Down = .{};
    try testing.expect(d.take(0, keyOf(4, .down)) and d.take(0, keyOf(5, .down)) and d.take(2, keyOf(4, .down)));
    try testing.expect(d.take(0, keyOf(4, .again)) and d.take(0, keyOf(5, .up)));
    try testing.expectEqual(0, d.odd);
    // The same key of another driver stays down.
    try testing.expectEqual(1, d.release(0));
    try testing.expectEqual(0, d.release(0));
    try testing.expect(d.any());
    try testing.expect(d.take(2, keyOf(4, .up)) and !d.any());
    // And what can't be.
    try testing.expect(!d.take(0, keyOf(4, .up)) and !d.take(0, keyOf(4, .again)));
    try testing.expect(d.take(0, keyOf(4, .down)) and !d.take(0, keyOf(4, .down)));
    try testing.expectEqual(3, d.odd);
    try testing.expectEqual([4]usize{ 0, 3, 0, 0 }, d.pressed[0]);
}

test "a line" {
    var l: Line = .{};
    try testing.expectEqual(.nothing, l.add(8));
    for ("Hellx") |c| try testing.expectEqual(.more, l.add(c));
    try testing.expectEqual(.fewer, l.add(8));
    for ([_]u8{ 0, 9, 27, 127, 200 }) |c| try testing.expectEqual(.nothing, l.add(c));
    try testing.expectEqual(.more, l.add('o'));
    try testing.expectEqual(.ended, l.add('\n'));
    try testing.expectEqualStrings("Hello", l.text());
    while (l.len < l.room.len) try testing.expectEqual(.more, l.add('~'));
    try testing.expectEqual(.nothing, l.add('a'));
    try testing.expectEqual(.fewer, l.add(8));
}

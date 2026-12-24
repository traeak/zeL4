// SPDX-License-Identifier: BSD-2-Clause
//
// What user/gpu puts on the screen (M15), for it and for tools/screen-check, which
// compares a screenshot with it. No two pixels of a square of 256 are the same, and
// red, green and blue go different ways.

const std = @import("std");

pub const Pixel = packed struct(u32) { blue: u8, green: u8, red: u8, unused: u8 = 0 };

/// The picture that is there first.
pub fn first(x: usize, y: usize) Pixel {
    return .{ .red = @truncate(x), .green = @truncate(y), .blue = @truncate((x ^ y) +% (x >> 8) *% 31 +% (y >> 8) *% 57) };
}

/// And the one that a rectangle of is put over it.
pub fn second(x: usize, y: usize) Pixel {
    const p = first(x, y);
    return .{ .red = ~p.red, .green = p.blue, .blue = p.green };
}

/// That rectangle, on a screen of this size. Its corners are no round numbers.
pub const Rectangle = struct { x: usize, y: usize, width: usize, height: usize };
pub fn changed(width: usize, height: usize) Rectangle {
    return .{ .x = width / 3 + 1, .y = height / 5 + 2, .width = width / 4 + 3, .height = height / 3 + 1 };
}

/// What the screen shows in the end.
pub fn last(x: usize, y: usize, width: usize, height: usize) Pixel {
    const r = changed(width, height);
    const inside = r.x <= x and x < r.x + r.width and r.y <= y and y < r.y + r.height;
    return if (inside) second(x, y) else first(x, y);
}

test "the two differ everywhere, and in each colour" {
    var same: [3]usize = @splat(0);
    for (0..600) |y| for (0..800) |x| {
        const a = first(x, y);
        const b = second(x, y);
        try std.testing.expect(a != b);
        same[0] += @intFromBool(a.red == a.green);
        same[1] += @intFromBool(a.green == a.blue);
        same[2] += @intFromBool(a.blue == a.red);
    };
    // Swapped colours would show in nearly every pixel.
    for (same) |n| try std.testing.expect(n < 800 * 600 / 50);
}

test "the rectangle is on the screen and not all of it" {
    for ([_][2]usize{ .{ 640, 480 }, .{ 800, 600 }, .{ 1280, 800 } }) |s| {
        const r = changed(s[0], s[1]);
        try std.testing.expect(r.x + r.width < s[0] and r.y + r.height < s[1]);
        try std.testing.expectEqual(first(r.x - 1, r.y), last(r.x - 1, r.y, s[0], s[1]));
        try std.testing.expectEqual(second(r.x, r.y), last(r.x, r.y, s[0], s[1]));
        try std.testing.expectEqual(first(r.x + r.width, r.y), last(r.x + r.width, r.y, s[0], s[1]));
    }
}

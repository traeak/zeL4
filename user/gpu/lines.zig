// SPDX-License-Identifier: BSD-2-Clause
//
// What user/gpu's terminal is given to write (M15 step 3), for it and for
// tools/screen-check: lines of many lengths, some wider than the screen, one of them
// empty and one just as wide, with every character there is. Together they are more
// than fits.

const std = @import("std");

pub const count = 64;
pub const longest = 220;

/// Without its end.
pub fn line(n: usize, buffer: *[longest]u8) []const u8 {
    const len = switch (n) {
        // As wide as 800 pixels, near the end, so that it is still there.
        count - 5 => 100,
        count - 9 => 0,
        else => 7 + n * 37 % (longest - 7),
    };
    for (buffer[0..len], 0..) |*c, i| c.* = ' ' + @as(u8, @intCast((n * 11 + i) % 95));
    // Which one it is.
    if (len != 0) buffer[0..4].* = .{ '#', '0' + @as(u8, @intCast(n / 10)), '0' + @as(u8, @intCast(n % 10)), ' ' };
    return buffer[0..len];
}

test "every character, and no two lines the same" {
    var seen: std.StaticBitSet(256) = .empty;
    var a: [longest]u8 = undefined;
    var b: [longest]u8 = undefined;
    for (0..count) |n| {
        const l = line(n, &a);
        for (l) |c| seen.set(c);
        for (0..n) |m| try std.testing.expect(!std.mem.eql(u8, l, line(m, &b)));
    }
    try std.testing.expectEqual(95, seen.count());
}

// SPDX-License-Identifier: BSD-2-Clause
//
// Check that a screenshot (PPM, QEMU's screendump) of user/gpu shows its picture
// (user/gpu/picture.zig), pixel for pixel, on a screen of the size expected.
//
// Usage: screen-check <screen.ppm> <width> <height>

const std = @import("std");
const picture = @import("picture");
const ppm = @import("ppm");

const Wrong = struct { count: usize, x: usize = 0, y: usize = 0 };

/// How many pixels are wrong, and the first of them.
fn compare(rgb: []const u8, width: usize, height: usize) Wrong {
    var w: Wrong = .{ .count = 0 };
    for (0..height) |y| for (0..width) |x| {
        const p = picture.last(x, y, width, height);
        if (std.mem.eql(u8, rgb[(y * width + x) * 3 ..][0..3], &.{ p.red, p.green, p.blue })) continue;
        if (w.count == 0) w = .{ .count = 0, .x = x, .y = y };
        w.count += 1;
    };
    return w;
}

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 4) {
        std.debug.print("usage: screen-check <screen.ppm> <width> <height>\n", .{});
        return 2;
    }
    const width = try std.fmt.parseInt(usize, args[2], 10);
    const height = try std.fmt.parseInt(usize, args[3], 10);
    const img = try ppm.parsePpm(try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .unlimited));
    if (img.width != width or img.height != height) {
        std.debug.print("screen-check: the screen is {d}x{d}, not {d}x{d}\n", .{ img.width, img.height, width, height });
        return 1;
    }
    const wrong = compare(img.rgb, width, height);
    if (wrong.count != 0) {
        std.debug.print("screen-check: {d} pixel(s) wrong, the first at {d},{d}: {any}\n", .{ wrong.count, wrong.x, wrong.y, img.rgb[(wrong.y * width + wrong.x) * 3 ..][0..3] });
        return 1;
    }
    std.debug.print("screen-check: {d}x{d}, as it should be\n", .{ width, height });
    return 0;
}

test "one wrong pixel, and swapped colours" {
    const w = 320;
    const h = 200;
    var rgb: [w * h * 3]u8 = undefined;
    for (0..h) |y| for (0..w) |x| {
        const p = picture.last(x, y, w, h);
        rgb[(y * w + x) * 3 ..][0..3].* = .{ p.red, p.green, p.blue };
    };
    try std.testing.expectEqual(0, compare(&rgb, w, h).count);
    rgb[(77 * w + 33) * 3 + 2] ^= 1;
    try std.testing.expectEqual(Wrong{ .count = 1, .x = 33, .y = 77 }, compare(&rgb, w, h));
    for (0..w * h) |i| std.mem.swap(u8, &rgb[3 * i], &rgb[3 * i + 1]);
    try std.testing.expect(w * h / 2 < compare(&rgb, w, h).count);
}

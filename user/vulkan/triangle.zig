// SPDX-License-Identifier: BSD-2-Clause
//
// M17: the picture triangle.slang draws, and whether one is as it has to be. A GPU may
// round in its own way, so this does not say which pixels there are but which there can
// be. Pure, all in whole numbers, with host tests.

const std = @import("std");

pub const width = 128;
pub const height = 64;
/// The rows that fit in the memory it is copied to before it begins. The second screen
/// shows these too, as QEMU can only show such memory from its start.
pub const above = 16;
/// A pixel: blue in the lowest byte, then green, red, and alpha.
pub const Picture = [width * height]u32;

/// Where no triangle is. No colour of a triangle has this alpha.
pub const background: u32 = 0x8020_4060;

/// As Vulkan wants it: red, green, blue, alpha.
pub fn backgroundColour() [4]f32 {
    var c: [4]f32 = undefined;
    for (&c, [_]u5{ 16, 8, 0, 24 }) |*x, at| x.* = @as(f32, @floatFromInt(background >> at & 0xff)) / 255;
    return c;
}

/// The red, the green and the blue corner: x to the right, y down, in pixels. (0, 0) is
/// the corner of the first pixel, not its middle.
pub const Corners = [3][2]i32;

/// What is drawn: two, so that a picture that is still there from the first is not taken
/// for the second. They are not alike from any side, and no edge goes through the middles
/// of many pixels, where a small move would not show.
pub const drawn = [_]Corners{
    .{ .{ 40, 4 }, .{ 120, 60 }, .{ 8, 44 } },
    .{ .{ 116, 50 }, .{ 20, 58 }, .{ 76, 6 } },
};

/// The corners as the program for the GPU is given them: from -1 to 1 across the
/// picture. Exact, as the sizes are powers of two.
pub fn given(corners: *const Corners) [6]u32 {
    var list: [6]u32 = undefined;
    for (corners, 0..) |c, i| {
        for (c, [2]f32{ width, height }, 0..) |at, size, k| {
            list[2 * i + k] = @bitCast(2 * @as(f32, @floatFromInt(at)) / size - 1);
        }
    }
    return list;
}

/// How far a colour may be off, of 255.
const tolerance = 2;

/// Whether a pixel can be there. Its middle counts: in the triangle it has the colour
/// between the corners, outside it is the background. Within an eighth of a pixel of an
/// edge it may be either, since corners are only rounded to a sixteenth on some GPUs.
pub fn canBe(corners: *const Corners, x: usize, y: usize, pixel: u32) bool {
    // In half pixels, so that the middle is a whole number.
    const px = 2 * @as(i64, @intCast(x)) + 1;
    const py = 2 * @as(i64, @intCast(y)) + 1;
    // Twice the area of the triangle that the pixel makes with the edge across from each
    // corner: less than 0 on the outer side.
    var part: [3]i64 = undefined;
    var inside = true;
    var outside = false;
    var area: i64 = 0;
    for (&part, 0..) |*p, i| {
        const a = corners[(i + 1) % 3];
        const b = corners[(i + 2) % 3];
        const dx = 2 * @as(i64, b[0] - a[0]);
        const dy = 2 * @as(i64, b[1] - a[1]);
        p.* = dx * (py - 2 * a[1]) - dy * (px - 2 * a[0]);
        area += p.*;
        // The distance is p over the length of the edge; an eighth of a pixel is 1/4 here.
        const near = 16 * p.* * p.* < dx * dx + dy * dy;
        if (near or p.* < 0) inside = false;
        if (!near and p.* < 0) outside = true;
    }
    std.debug.assert(0 < area); // the corners go around clockwise
    if (pixel == background) return !inside;
    if (outside or pixel >> 24 != 255) return false;
    for (part, [_]u5{ 16, 8, 0 }) |p, at| {
        const got: i64 = pixel >> at & 0xff;
        if (tolerance * area < @abs(got * area - 255 * @max(p, 0))) return false;
    }
    return true;
}

/// Whether a screen that shows such a picture can have this pixel there: it has no alpha.
pub fn canShow(corners: *const Corners, x: usize, y: usize, pixel: u32) bool {
    const colour = pixel & 0xff_ffff;
    return canBe(corners, x, y, colour | 0xff00_0000) or
        colour == background & 0xff_ffff and canBe(corners, x, y, background);
}

/// A number for what a screen shows of a row of pixels, to compare two by.
pub fn rowSum(row: *const [width]u32) u32 {
    var crc: std.hash.Crc32 = .init();
    for (row) |pixel| crc.update(&.{ @truncate(pixel), @truncate(pixel >> 8), @truncate(pixel >> 16) });
    return crc.final();
}

// ---- host tests ----

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// Draws as a GPU would that computes exactly, with some error in its colours, and with
/// all moved by so many eighths of a pixel.
fn draw(corners: *const Corners, off: i32, move: [2]i32, picture: *Picture) void {
    for (picture, 0..) |*pixel, i| {
        const at = [2]i64{ 8 * @as(i64, @intCast(i % width)) + 4 - move[0], 8 * @as(i64, @intCast(i / width)) + 4 - move[1] };
        var part: [3]i64 = undefined;
        var area: i64 = 0;
        for (&part, 0..) |*p, k| {
            const a = corners[(k + 1) % 3];
            const b = corners[(k + 2) % 3];
            p.* = (b[0] - a[0]) * (at[1] - 8 * a[1]) - (b[1] - a[1]) * (at[0] - 8 * a[0]);
            area += p.*;
        }
        pixel.* = background;
        if (part[0] < 0 or part[1] < 0 or part[2] < 0) continue;
        pixel.* = 0xff00_0000;
        for (part, [_]u5{ 16, 8, 0 }) |p, shift| {
            const c = std.math.clamp(@divTrunc(2 * 255 * p + area, 2 * area) + off, 0, 255);
            pixel.* |= @as(u32, @intCast(c)) << shift;
        }
    }
}

fn wrong(corners: *const Corners, picture: *const Picture) usize {
    var n: usize = 0;
    for (picture, 0..) |pixel, i| n += @intFromBool(!canBe(corners, i % width, i / width, pixel));
    return n;
}

test "what is given" {
    const list: [6]f32 = @bitCast(given(&.{ .{ 64, 8 }, .{ 128, 64 }, .{ 0, 48 } }));
    try expectEqual([6]f32{ 0, -0.75, 1, 1, -1, 0.5 }, list);
    const c = backgroundColour();
    for (c, [_]f32{ 0x20, 0x40, 0x60, 0x80 }) |x, want| try expectEqual(want, @round(255 * x));
}

test "pictures that can be" {
    var picture: Picture = undefined;
    for (&drawn) |*corners| for ([_]i32{ -1, 0, 1 }) |off| {
        draw(corners, off, .{ 0, 0 }, &picture);
        try expectEqual(0, wrong(corners, &picture));
    };
}

test "what a screen can show" {
    var picture: Picture = undefined;
    for (&drawn) |*corners| {
        draw(corners, 0, .{ 0, 0 }, &picture);
        var n: usize = 0;
        for (&picture, 0..) |*pixel, i| {
            const sum = rowSum(picture[i / width * width ..][0..width]);
            pixel.* ^= 0xff00_0000;
            try expect(canShow(corners, i % width, i / width, pixel.*));
            try expectEqual(sum, rowSum(picture[i / width * width ..][0..width]));
            pixel.* ^= 0x20_0000;
            n += @intFromBool(canShow(corners, i % width, i / width, pixel.*));
            try expect(sum != rowSum(picture[i / width * width ..][0..width]));
            pixel.* ^= 0xff20_0000;
        }
        try expectEqual(0, n);
    }
}

test "pictures that can't be" {
    var picture: Picture = undefined;
    for (&drawn) |*corners| {
        draw(corners, 4, .{ 0, 0 }, &picture);
        try expect(1000 < wrong(corners, &picture));
        // Half a pixel to each side.
        for ([_][2]i32{ .{ 4, 0 }, .{ -4, 0 }, .{ 0, 4 }, .{ 0, -4 } }) |move| {
            draw(corners, 0, move, &picture);
            try expect(10 < wrong(corners, &picture));
        }
        // Colours swapped, a mirror image, upside down.
        var other: Corners = .{ corners[1], corners[2], corners[0] };
        draw(&other, 0, .{ 0, 0 }, &picture);
        try expect(1000 < wrong(corners, &picture));
        for ([_][2]usize{ .{ 0, width }, .{ 1, height } }) |turned| {
            other = corners.*;
            for (&other) |*c| c[turned[0]] = @as(i32, @intCast(turned[1])) - c[turned[0]];
            // It would go around the other way.
            std.mem.swap([2]i32, &other[1], &other[2]);
            draw(&other, 0, .{ 0, 0 }, &picture);
            for (&picture) |*p| if (p.* != background) {
                p.* = p.* & 0xffff_0000 | (p.* & 0xff) << 8 | (p.* >> 8 & 0xff);
            };
            try expect(1000 < wrong(corners, &picture));
        }
        // Nothing drawn, and all black.
        @memset(&picture, background);
        try expect(1000 < wrong(corners, &picture));
        @memset(&picture, 0xff00_0000);
        try expect(picture.len - 400 < wrong(corners, &picture));
        // One pixel of the background, and its alpha alone.
        draw(corners, 0, .{ 0, 0 }, &picture);
        picture[5] ^= 1;
        picture[6] |= 0xff00_0000;
        // And that of one in the triangle.
        const middle: usize = @intCast(@divTrunc(corners[0][1] + corners[1][1] + corners[2][1], 3) * width +
            @divTrunc(corners[0][0] + corners[1][0] + corners[2][0], 3));
        picture[middle] ^= 0x8000_0000;
        try expectEqual(3, wrong(corners, &picture));
    }
    // The other one of the two.
    draw(&drawn[0], 0, .{ 0, 0 }, &picture);
    try expect(1000 < wrong(&drawn[1], &picture));
}

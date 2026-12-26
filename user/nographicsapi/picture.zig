// SPDX-License-Identifier: BSD-2-Clause
//
// M17: the picture that zig-nographicsapi's triangle example draws, and whether one is as
// it has to be: a red, a green and a blue corner, the colours between them mixed in equal
// steps, and all of it kept in the steps of sRGB. A GPU may round in its own way, so this
// says which pixels there can be. Pure, with host tests. (user/vulkan/triangle.zig does
// the same for another triangle, in equal steps.)

const std = @import("std");

/// Not twice as wide as high, or as high as wide: then the slanted edges would go through
/// the middles of pixels.
pub const width = 192;
pub const height = 128;
/// A pixel: blue in the lowest byte, then green, red, and alpha.
pub const Picture = [width * height]u32;

/// The red, the green and the blue corner, x to the right and y down, in pixels: the
/// example has (0, -1/2), (1/2, 1/2) and (-1/2, 1/2), from -1 to 1 across the picture.
const corners = [3][2]i32{ .{ width / 2, height / 4 }, .{ 3 * width / 4, 3 * height / 4 }, .{ width / 4, 3 * height / 4 } };

/// What is around the triangle in each frame, all with 0 or 255, which are the same in both
/// kinds of steps. Not the same twice in a row, so that a frame that was not drawn is seen.
/// The last one is the example's own.
pub const backgrounds = [_]u24{ 0xffffff, 0x0000ff, 0xffff00, 0xff00ff, 0x000000 };

/// As the library wants it: red, green, blue, each 0 to 1.
pub fn colour(background: u24) [3]f32 {
    var c: [3]f32 = undefined;
    for (&c, [_]u5{ 16, 8, 0 }) |*x, at| x.* = @as(f32, @floatFromInt(background >> at & 0xff)) / 255;
    return c;
}

/// In equal steps from 0 to 1, what each step of sRGB is.
const equal: [256]f32 = steps: {
    @setEvalBranchQuota(100_000);
    var list: [256]f32 = undefined;
    for (&list, 0..) |*x, i| {
        const s: f64 = @as(f64, i) / 255;
        x.* = @floatCast(if (s <= 0.04045) s / 12.92 else std.math.pow(f64, (s + 0.055) / 1.055, 2.4));
    }
    break :steps list;
};

/// How far a colour may be off, before it is put into the steps of sRGB. One step of those
/// is allowed on top of it.
const tolerance = 0.002;

/// Whether a pixel can be there, without its alpha, which a screen does not have. Its
/// middle counts. Within an eighth of a pixel of an edge it may be inside or outside.
pub fn canShow(background: u24, x: usize, y: usize, pixel: u24) bool {
    // In half pixels, so that the middle is a whole number.
    const px = 2 * @as(i32, @intCast(x)) + 1;
    const py = 2 * @as(i32, @intCast(y)) + 1;
    // Twice the area of the triangle that the pixel makes with the edge across from each
    // corner: less than 0 on the outer side.
    var part: [3]i32 = undefined;
    var inside = true;
    var outside = false;
    var area: i32 = 0;
    for (&part, 0..) |*p, i| {
        const a = corners[(i + 1) % 3];
        const b = corners[(i + 2) % 3];
        const dx = 2 * (b[0] - a[0]);
        const dy = 2 * (b[1] - a[1]);
        p.* = dx * (py - 2 * a[1]) - dy * (px - 2 * a[0]);
        area += p.*;
        // The distance is p over the length of the edge; an eighth of a pixel is 1/4 here.
        const near = 16 * @as(i64, p.*) * p.* < dx * dx + dy * dy;
        if (near or p.* < 0) inside = false;
        if (!near and p.* < 0) outside = true;
    }
    if (pixel == background and !inside) return true;
    if (outside) return false;
    for (part, [_]u5{ 16, 8, 0 }) |p, at| {
        const share = @as(f32, @floatFromInt(@max(p, 0))) / @as(f32, @floatFromInt(area));
        const got = pixel >> at & 0xff;
        if (share + tolerance < equal[got -| 1] or equal[@min(got + 1, 255)] < share - tolerance) return false;
    }
    return true;
}

/// How many pixels can't be there. None is transparent.
pub fn wrong(background: u24, picture: *const volatile Picture) usize {
    var n: usize = 0;
    for (picture, 0..) |*p, i| {
        const pixel = p.*;
        n += @intFromBool(pixel >> 24 != 255 or !canShow(background, i % width, i / width, @truncate(pixel)));
    }
    return n;
}

// ---- host tests ----

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// Draws as a GPU would that computes exactly, with all moved by so many eighths of a
/// pixel, with some error in its steps, and with other corners.
fn draw(at: [3][2]i32, background: u24, move: [2]i32, off: f64, srgb: bool, picture: *Picture) void {
    for (picture, 0..) |*pixel, i| {
        const m = [2]i32{ 8 * @as(i32, @intCast(i % width)) + 4 - move[0], 8 * @as(i32, @intCast(i / width)) + 4 - move[1] };
        var part: [3]f64 = undefined;
        var area: f64 = 0;
        for (&part, 0..) |*p, k| {
            const a = at[(k + 1) % 3];
            const b = at[(k + 2) % 3];
            p.* = @floatFromInt((b[0] - a[0]) * (m[1] - 8 * a[1]) - (b[1] - a[1]) * (m[0] - 8 * a[0]));
            area += p.*;
        }
        pixel.* = 0xff00_0000 | @as(u32, background);
        if (part[0] < 0 or part[1] < 0 or part[2] < 0) continue;
        pixel.* = 0xff00_0000;
        for (part, [_]u5{ 16, 8, 0 }) |p, shift| {
            const share = p / area;
            const s = if (!srgb) share else if (share <= 0.0031308) 12.92 * share else 1.055 * std.math.pow(f64, share, 1.0 / 2.4) - 0.055;
            pixel.* |= @as(u32, @intCast(std.math.clamp(@as(i32, @round(255 * s + off)), 0, 255))) << shift;
        }
    }
}

test "the corners" {
    try expectEqual([3][2]i32{ .{ 96, 32 }, .{ 144, 96 }, .{ 48, 96 } }, corners);
}

test "pictures that can be" {
    var picture: Picture = undefined;
    for (backgrounds) |background| for ([_]f64{ -0.6, 0, 0.6 }) |off| {
        draw(corners, background, .{ 0, 0 }, off, true, &picture);
        try expectEqual(0, wrong(background, &picture));
    };
}

test "pictures that can't be" {
    var picture: Picture = undefined;
    for (backgrounds, 0..) |background, i| {
        // Half a pixel to each side.
        for ([_][2]i32{ .{ 4, 0 }, .{ -4, 0 }, .{ 0, 4 }, .{ 0, -4 } }) |move| {
            draw(corners, background, move, 0, true, &picture);
            try expect(10 < wrong(background, &picture));
        }
        // In equal steps, and some steps off.
        draw(corners, background, .{ 0, 0 }, 0, false, &picture);
        try expect(1000 < wrong(background, &picture));
        draw(corners, background, .{ 0, 0 }, 4, true, &picture);
        try expect(1000 < wrong(background, &picture));
        // Colours in another order, and upside down.
        draw(.{ corners[1], corners[2], corners[0] }, background, .{ 0, 0 }, 0, true, &picture);
        try expect(1000 < wrong(background, &picture));
        draw(.{ .{ 96, 96 }, .{ 48, 32 }, .{ 144, 32 } }, background, .{ 0, 0 }, 0, true, &picture);
        try expect(1000 < wrong(background, &picture));
        // The frame before, nothing, and one pixel that lets something through.
        draw(corners, backgrounds[(i + backgrounds.len - 1) % backgrounds.len], .{ 0, 0 }, 0, true, &picture);
        try expect(10000 < wrong(background, &picture));
        @memset(&picture, 0xff00_0000 | @as(u32, background));
        try expect(1000 < wrong(background, &picture));
        draw(corners, background, .{ 0, 0 }, 0, true, &picture);
        picture[70 * width + 90] ^= 0x100_0000;
        try expectEqual(1, wrong(background, &picture));
    }
}

test "a pixel outside" {
    // Just below the lower edge, whose colours go on there for a pixel or so: none can be.
    for (0..0x1_0000) |green_blue| try expect(!canShow(0xffffff, 96, 96, @intCast(green_blue)));
    try expect(canShow(0xffffff, 96, 96, 0xffffff));
}

test "as the library wants a colour" {
    try expectEqual([3]f32{ 1, 1, 0 }, colour(0xffff00));
    try expectEqual([3]f32{ 0, 0, 1 }, colour(0x0000ff));
}

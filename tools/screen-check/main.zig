// SPDX-License-Identifier: BSD-2-Clause
//
// Check that a screenshot (PPM, QEMU's screendump) of user/gpu shows its picture
// (user/gpu/picture.zig), pixel for pixel, on a screen of the size expected. Or that
// it shows the text its terminal was given (user/gpu/lines.zig): the last rows of it,
// read back glyph by glyph as tools/fbcon-check does. Which rows these are is worked
// out here in another way than the terminal does: all rows there ever were, and then
// the last of them.
//
// Usage: screen-check <screen.ppm> <width> <height> [--text]

const std = @import("std");
const picture = @import("picture");
const lines = @import("lines");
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

/// Every row there would be on a screen without an end. After the last line comes an
/// empty one.
fn allRows(gpa: std.mem.Allocator, cols: usize) ![]const []const u8 {
    var rows: std.ArrayList([]const u8) = .empty;
    for (0..lines.count) |n| {
        var buffer: [lines.longest]u8 = undefined;
        var rest: []const u8 = try gpa.dupe(u8, lines.line(n, &buffer));
        while (cols < rest.len) : (rest = rest[cols..]) try rows.append(gpa, rest[0..cols]);
        try rows.append(gpa, rest);
    }
    try rows.append(gpa, "");
    return rows.items;
}

/// How many rows are wrong. What is left at the edges has to be black.
fn compareText(gpa: std.mem.Allocator, img: ppm.Image) !usize {
    const cols = img.width / 8;
    const rows = img.height / 16;
    const all = try allRows(gpa, cols);
    if (all.len < 2 * rows) return error.TooLittleText;
    var wrong: usize = 0;
    for (all[all.len - rows ..], 0..) |want, r| {
        const got = try gpa.alloc(u8, cols);
        for (got, 0..) |*c, i| c.* = ppm.decodeCell(img, 1, r, i) catch 0;
        const same = std.mem.eql(u8, std.mem.trimEnd(u8, got, " "), std.mem.trimEnd(u8, want, " "));
        if (!same and wrong < 5) std.debug.print("screen-check: row {d}\n  is     \"{s}\"\n  not    \"{s}\"\n", .{ r, got, want });
        wrong += @intFromBool(!same);
    }
    for (0..img.height) |y| for (0..img.width) |x| {
        if (x < cols * 8 and y < rows * 16) continue;
        if (!std.mem.eql(u8, img.rgb[(y * img.width + x) * 3 ..][0..3], &.{ 0, 0, 0 })) return error.EdgeNotBlack;
    };
    return wrong;
}

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const text = args.len == 5 and std.mem.eql(u8, args[4], "--text");
    if (args.len != 4 and !text) {
        std.debug.print("usage: screen-check <screen.ppm> <width> <height> [--text]\n", .{});
        return 2;
    }
    const width = try std.fmt.parseInt(usize, args[2], 10);
    const height = try std.fmt.parseInt(usize, args[3], 10);
    const img = try ppm.parsePpm(try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .unlimited));
    if (img.width != width or img.height != height) {
        std.debug.print("screen-check: the screen is {d}x{d}, not {d}x{d}\n", .{ img.width, img.height, width, height });
        return 1;
    }
    if (text) {
        const rows = try compareText(arena, img);
        std.debug.print("screen-check: {d}x{d}, {d} of {d} rows of text wrong\n", .{ width, height, rows, height / 16 });
        return @intFromBool(rows != 0);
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

test "the rows of text" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const rows = try allRows(arena.allocator(), 100);
    try std.testing.expectEqualStrings("", rows[rows.len - 1]);
    // One that is just as wide as the screen has no empty one behind it.
    const at = for (rows, 0..) |r, i| {
        if (std.mem.startsWith(u8, r, "#59 ")) break i;
    } else return error.NotThere;
    try std.testing.expectEqual(100, rows[at].len);
    try std.testing.expect(std.mem.startsWith(u8, rows[at + 1], "#60 "));
    // Such a line and the empty one are on a screen of 37 rows.
    try std.testing.expect(rows.len - 37 < at);
    for (rows[rows.len - 37 .. rows.len - 1]) |r| {
        if (r.len == 0) break;
    } else return error.NoEmptyOne;
}

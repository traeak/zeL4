// SPDX-License-Identifier: BSD-2-Clause
//
// Check that QEMU's two screens (PPM, qemu-check --vnc) show the triangles that
// user/vulkan had the GPU draw: each row is what the root task read, by the number it
// printed for it, and each pixel can be there (user/vulkan/triangle.zig). The first, which
// the processor copied to the device, has to be right with any GPU. The second is shown
// straight from the memory that the GPU wrote, with the rows in front of it, which are
// compared with what was read too. It has to be right with an AMD GPU; what
// comes of it with another is only said: with NVIDIA's driver QEMU can't show it, and
// does not say so.
//
// Or that its one screen shows the last picture of the graphics library's example, which
// user/nographicsapi had drawn (its picture.zig), and which the processor copied too.
//
// Usage: shown-check <serial log> <first.ppm> <second.ppm>
//        shown-check --example <serial log> <screen.ppm>

const std = @import("std");
const triangle = @import("triangle");
const example = @import("example");
const ppm = @import("ppm");

const width = triangle.width;

/// A triangle of user/vulkan's.
const Drawn = struct {
    corners: *const triangle.Corners,

    pub const width = triangle.width;
    pub const height = triangle.height;

    pub fn canShow(d: Drawn, x: usize, y: usize, pixel: u24) bool {
        return triangle.canShow(d.corners, x, y, pixel);
    }
};

/// The example's.
const Example = struct {
    pub const width = example.width;
    pub const height = example.height;

    pub fn canShow(_: Example, x: usize, y: usize, pixel: u24) bool {
        return example.canShow(example.backgrounds[example.backgrounds.len - 1], x, y, pixel);
    }
};

/// The rows a screen has before the picture.
const above = [2]usize{ 0, triangle.above };
const most = triangle.above + triangle.height;
const amd = 0x1002;

/// The vendor of the GPU that was used, which is the first of the list.
fn vendor(text: []const u8) !u32 {
    const name = "\n  GPU ";
    const at = std.mem.indexOf(u8, text, name) orelse return error.NoGpu;
    const rest = text[at + name.len ..];
    const end = std.mem.indexOfScalar(u8, rest, ':') orelse return error.BadLine;
    return std.fmt.parseInt(u32, rest[0..end], 16);
}

/// The numbers printed for the rows of a screen, as many as there are to be: each once, and
/// none missing.
fn sums(text: []const u8, screen: usize, rows: []u32) !void {
    const height = rows.len;
    var list: [@max(most, example.height)]?u32 = @splat(null);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var words = std.mem.tokenizeAny(u8, line, " :\r");
        if (!std.mem.eql(u8, words.next() orelse "", "screen")) continue;
        if (try std.fmt.parseInt(usize, words.next() orelse return error.BadLine, 10) != screen) continue;
        for ([_][]const u8{ "from", "row" }) |w| if (!std.mem.eql(u8, words.next() orelse "", w)) return error.BadLine;
        var y = try std.fmt.parseInt(usize, words.next() orelse return error.BadLine, 10);
        while (words.next()) |word| : (y += 1) {
            if (height <= y or list[y] != null) return error.BadLine;
            list[y] = try std.fmt.parseInt(u32, word, 16);
        }
    }
    for (rows, list[0..height]) |*to, from| to.* = from orelse return error.RowMissing;
}

const Wrong = struct {
    /// Rows that are not what the root task read.
    rows: usize = 0,
    /// Pixels that can't be there, and the first of them.
    pixels: usize = 0,
    first: [2]usize = .{ 0, 0 },

    fn none(w: Wrong) bool {
        return w.rows == 0 and w.pixels == 0;
    }
};

fn compare(img: ppm.Image, picture: anytype, want: []const u32) !Wrong {
    const P = @TypeOf(picture);
    if (img.width != P.width or img.height != want.len) return error.OtherSize;
    var wrong: Wrong = .{};
    for (want, 0..) |sum, y| {
        var row: [P.width]u32 = undefined;
        for (&row, 0..) |*pixel, x| {
            const p = img.rgb[(y * P.width + x) * 3 ..][0..3];
            pixel.* = @as(u32, p[0]) << 16 | @as(u32, p[1]) << 8 | p[2];
            const before = want.len - P.height;
            if (y < before or picture.canShow(x, y - before, @truncate(pixel.*))) continue;
            if (wrong.pixels == 0) wrong.first = .{ x, y };
            wrong.pixels += 1;
        }
        wrong.rows += @intFromBool(triangle.rowSum(&row) != sum);
    }
    return wrong;
}

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 4) {
        std.debug.print("usage: shown-check <serial log> <first.ppm> <second.ppm>\n       shown-check --example <serial log> <screen.ppm>\n", .{});
        return 2;
    }
    const cwd = std.Io.Dir.cwd();
    if (std.mem.eql(u8, args[1], "--example")) {
        var want: [example.height]u32 = undefined;
        try sums(try cwd.readFileAlloc(init.io, args[2], arena, .limited(16 << 20)), 0, &want);
        const img = try ppm.parsePpm(try cwd.readFileAlloc(init.io, args[3], arena, .limited(64 << 20)));
        const wrong = compare(img, Example{}, &want) catch |e| {
            std.debug.print("shown-check: {d}x{d}, {s}\n", .{ img.width, img.height, @errorName(e) });
            return 1;
        };
        if (wrong.none()) {
            std.debug.print("shown-check: the example's picture, as it was read\n", .{});
            return 0;
        }
        std.debug.print("shown-check: {d} of {d} rows not as read, {d} pixels wrong, the first at {d},{d}: FAIL\n", .{ wrong.rows, want.len, wrong.pixels, wrong.first[0], wrong.first[1] });
        return 1;
    }
    const text = try cwd.readFileAlloc(init.io, args[1], arena, .limited(16 << 20));
    const has_to = [2]bool{ true, try vendor(text) == amd };
    var bad = false;
    for (&triangle.drawn, args[2..4], has_to, 0..) |*corners, path, must, n| {
        var room: [most]u32 = undefined;
        const want = room[0 .. above[n] + triangle.height];
        try sums(text, n, want);
        const img = try ppm.parsePpm(try cwd.readFileAlloc(init.io, path, arena, .limited(64 << 20)));
        const how = if (n == 0) "copied" else "straight from the GPU's memory";
        const wrong = compare(img, Drawn{ .corners = corners }, want) catch |e| {
            std.debug.print("shown-check: screen {d}, {s}: {d}x{d}, {s}\n", .{ n, how, img.width, img.height, if (must) "FAIL" else "not required with this GPU" });
            if (e != error.OtherSize) return e;
            bad = bad or must;
            continue;
        };
        if (wrong.none()) {
            std.debug.print("shown-check: screen {d}, {s}: as it was read\n", .{ n, how });
        } else {
            std.debug.print("shown-check: screen {d}, {s}: {d} of {d} rows not as read, {d} pixels wrong, the first at {d},{d}: {s}\n", .{ n, how, wrong.rows, want.len, wrong.pixels, wrong.first[0], wrong.first[1], if (must) "FAIL" else "not required with this GPU" });
            bad = bad or must;
        }
    }
    return @intFromBool(bad);
}

test "what the log says" {
    var log: std.ArrayList(u8) = .empty;
    defer log.deinit(std.testing.allocator);
    const gpa = std.testing.allocator;
    try log.appendSlice(gpa, "x\r\nGPUs: 2\r\n  GPU 1002:743f discrete \"A\"\r\n  GPU 10de:2504 discrete \"B\"\r\n");
    try std.testing.expectEqual(amd, try vendor(log.items));
    try std.testing.expectError(error.NoGpu, vendor("GPUs: 0\n"));
    for (0..most) |y| {
        if (y % 8 == 0) try log.print(gpa, "  screen 1 from row {d}:", .{y});
        try log.print(gpa, " {x:0>8}{s}", .{ 100 + y, if (y % 8 == 7) "\r\n" else "" });
    }
    var room: [most]u32 = undefined;
    try sums(log.items, 1, &room);
    try std.testing.expectEqual(80, room.len);
    for (room, 0..) |sum, y| try std.testing.expectEqual(100 + y, sum);
    try std.testing.expectError(error.RowMissing, sums(log.items, 0, room[0..triangle.height]));
    try log.appendSlice(gpa, "  screen 1 from row 63: 00000001\n");
    try std.testing.expectError(error.BadLine, sums(log.items, 1, &room));
}

test "a screen" {
    const height = triangle.height;
    const corners = &triangle.drawn[0];
    var rgb: [3 * width * height]u8 = undefined;
    var want: [height]u32 = undefined;
    // Any picture that can be: the first pixel that can, for each place.
    for (&want, 0..) |*sum, y| {
        var row: [width]u32 = undefined;
        for (&row, 0..) |*pixel, x| {
            pixel.* = triangle.background;
            if (!triangle.canShow(corners, x, y, pixel.*)) pixel.* = inside(corners, x, y);
            rgb[3 * (y * width + x) ..][0..3].* = .{ @truncate(pixel.* >> 16), @truncate(pixel.* >> 8), @truncate(pixel.*) };
        }
        sum.* = triangle.rowSum(&row);
    }
    const img: ppm.Image = .{ .width = width, .height = height, .rgb = &rgb };
    try std.testing.expect((try compare(img, Drawn{ .corners = corners }, &want)).none());
    // One that can be, but is not what was read: a colour off by one, in the triangle.
    const at = 3 * (36 * width + 56);
    rgb[at] ^= 1;
    try std.testing.expectEqual(Wrong{ .rows = 1 }, try compare(img, Drawn{ .corners = corners }, &want));
    rgb[at] ^= 0x41;
    try std.testing.expectEqual(Wrong{ .rows = 1, .pixels = 1, .first = .{ 56, 36 } }, try compare(img, Drawn{ .corners = corners }, &want));
    rgb[at] ^= 0x40;
    // The other triangle, and nothing.
    try std.testing.expect(1000 < (try compare(img, Drawn{ .corners = &triangle.drawn[1] }, &want)).pixels);
    @memset(&rgb, 0);
    try std.testing.expectEqual(height, (try compare(img, Drawn{ .corners = corners }, &want)).rows);
    try std.testing.expectError(error.OtherSize, compare(.{ .width = height, .height = width, .rgb = &rgb }, Drawn{ .corners = corners }, &want));
}

test "the rows before the picture" {
    // Black, which can be before it and not in it.
    const rgb: [3 * width * most]u8 = @splat(0);
    const want: [most]u32 = @splat(triangle.rowSum(&@as([width]u32, @splat(0))));
    const w = try compare(.{ .width = width, .height = most, .rgb = &rgb }, Drawn{ .corners = &triangle.drawn[1] }, &want);
    try std.testing.expectEqual(Wrong{ .pixels = width * triangle.height, .first = .{ 0, triangle.above } }, w);
}

test "the example's screen" {
    const w = example.width;
    const h = example.height;
    // Nothing but what is around the triangle: that is missing, and all rows are as read.
    var rgb: [3 * w * h]u8 = @splat(0);
    const want: [h]u32 = @splat(triangle.rowSum(&@as([w]u32, @splat(0))));
    const img: ppm.Image = .{ .width = w, .height = h, .rgb = &rgb };
    const bare = try compare(img, Example{}, &want);
    try std.testing.expectEqual(0, bare.rows);
    try std.testing.expect(2000 < bare.pixels and bare.pixels < 4000);
    // One more, far from it, which was not read so either.
    rgb[3 * (5 * w + 5)] = 9;
    try std.testing.expectEqual(Wrong{ .rows = 1, .pixels = bare.pixels + 1, .first = .{ 5, 5 } }, try compare(img, Example{}, &want));
    try std.testing.expectError(error.OtherSize, compare(img, Drawn{ .corners = &triangle.drawn[0] }, &want));
}

/// A colour of the triangle there, found by trying what the corners' shares can be. With
/// the lowest bit of its red turned it can be there too.
fn inside(corners: *const triangle.Corners, x: usize, y: usize) u32 {
    var r: u32 = 0;
    while (r < 256) : (r += 1) {
        var g: u32 = 0;
        while (g < 256 - r) : (g += 1) {
            const pixel = r << 16 | g << 8 | (255 - r - g);
            if (triangle.canShow(corners, x, y, pixel) and triangle.canShow(corners, x, y, pixel ^ 0x1_0000)) return pixel;
        }
    }
    unreachable;
}

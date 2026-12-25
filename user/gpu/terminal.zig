// SPDX-License-Identifier: BSD-2-Clause
//
// Text in rows of cells (M15 step 3), and those as pixels, white on black. Text goes
// on in the next row at the end of one; below the last one everything moves up. Has
// host tests.

const std = @import("std");
const font = @import("font");

pub const max_cells = 160 * 50;

pub const Terminal = struct {
    cols: usize,
    rows: usize,
    col: usize = 0,
    row: usize = 0,
    cells: [max_cells]u8 = @splat(' '),

    /// For a screen of this size. What is left at its edges stays black.
    pub fn init(width: usize, height: usize) error{BadSize}!Terminal {
        const cols = width / font.width;
        const rows = height / font.height;
        if (cols == 0 or rows == 0 or max_cells < cols * rows) return error.BadSize;
        return .{ .cols = cols, .rows = rows };
    }

    pub fn write(s: *Terminal, text: []const u8) void {
        for (text) |c| {
            if (c == '\n') {
                s.newline();
                continue;
            }
            // Only now: a row that is just full is followed by no empty one.
            if (s.col == s.cols) s.newline();
            s.cells[s.row * s.cols + s.col] = if (font.first <= c and c <= font.last) c else '?';
            s.col += 1;
        }
    }

    fn newline(s: *Terminal) void {
        s.col = 0;
        if (s.row + 1 < s.rows) {
            s.row += 1;
            return;
        }
        const used = s.cols * s.rows;
        std.mem.copyForwards(u8, s.cells[0 .. used - s.cols], s.cells[s.cols..used]);
        @memset(s.cells[used - s.cols .. used], ' ');
    }

    /// All of it, on a screen with lines of that many pixels.
    pub fn draw(s: *const Terminal, pixels: []volatile u32, width: usize) void {
        for (pixels, 0..) |*p, i| {
            const x = i % width;
            const y = i / width;
            const inside = x / font.width < s.cols and y / font.height < s.rows;
            p.* = if (inside and s.lit(x, y)) 0xff_ffff else 0;
        }
    }

    fn lit(s: *const Terminal, x: usize, y: usize) bool {
        const c = s.cells[y / font.height * s.cols + x / font.width];
        return font.glyphs[c - font.first][y % font.height] << @intCast(x % font.width) & 0x80 != 0;
    }
};

fn expectRow(s: *const Terminal, row: usize, want: []const u8) !void {
    try std.testing.expectEqualStrings(want, std.mem.trimEnd(u8, s.cells[row * s.cols ..][0..s.cols], " "));
}

test "rows, and what moves up" {
    var s: Terminal = try .init(4 * 8 + 7, 3 * 16 + 15);
    try std.testing.expectEqual([2]usize{ 4, 3 }, .{ s.cols, s.rows });
    s.write("ab\ncdef\ng\x80");
    try expectRow(&s, 0, "ab");
    try expectRow(&s, 1, "cdef");
    try expectRow(&s, 2, "g?");
    s.write("hijk");
    try expectRow(&s, 0, "cdef");
    try expectRow(&s, 1, "g?hi");
    try expectRow(&s, 2, "jk");
    s.write("\n\n");
    try expectRow(&s, 0, "jk");
    try expectRow(&s, 1, "");
    try expectRow(&s, 2, "");
}

test "sizes that can't be" {
    try std.testing.expectError(error.BadSize, Terminal.init(7, 16));
    try std.testing.expectError(error.BadSize, Terminal.init(8, 15));
    try std.testing.expectError(error.BadSize, Terminal.init(161 * 8, 50 * 16));
}

test "pixels" {
    const width = 2 * 8 + 3;
    var s: Terminal = try .init(width, 2 * 16 + 5);
    s.write("\nxA");
    var pixels: [width * (2 * 16 + 5)]u32 = @splat(1);
    s.draw(&pixels, width);
    for (pixels, 0..) |p, i| {
        const x = i % width;
        const y = i / width;
        const c: u8 = if (y < 16 or 32 <= y or 16 <= x) ' ' else "xA"[x / 8];
        const bit = font.glyphs[c - font.first][y % 16] >> @intCast(7 - x % 8) & 1;
        try std.testing.expectEqual(@as(u32, if (bit == 1) 0xff_ffff else 0), p);
    }
}

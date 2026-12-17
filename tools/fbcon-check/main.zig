// SPDX-License-Identifier: BSD-2-Clause
//
// Check zeL4's framebuffer console (PLAN.md, M7 step 4) against the serial
// log of the same run: decode a QEMU screendump (PPM) back to text, glyph by
// glyph, with the console's font, and compare it with the screen that the
// console's documented model gives for the kernel's serial output.
//
// The model (written here from the description in PLAN.md and fbcon.zig's
// header, not from its code): cols x rows cells of 8x16 font pixels, each
// doubled when the screen is at least 1600 pixels wide; printable ASCII is
// drawn, bytes from 0x80 as `?`; `\r` and other control characters are
// dropped; `\t` pads to the next multiple of 8 (not past the last column);
// ESC `[` ... final byte (0x40 to 0x7e) is dropped, as is ESC and the byte
// after it otherwise; a character that does not fit goes to the start of
// the next row; `\n` moves to the start of the next row (the last wraps to
// the first) and clears it and the row after it. The screen starts clear.
// Every pixel must be exactly black or white, and every cell a glyph of the
// font (blank is a space).
//
// The console sees what the debug port sees, from the kernel's first
// visible line ("Boot config: debug_port = ..."); everything before that in
// the log is firmware and boot loader output.
//
// Usage: fbcon-check <serial.log> <screen.ppm>

const std = @import("std");
const font = @import("font");

const fw = font.width;
const fh = font.height;
pub const kernel_start = "Boot config: debug_port = ";

pub const Screen = struct {
    cols: usize,
    rows: usize,
    cells: []u8,
    col: usize = 0,
    row: usize = 0,
    esc: u8 = 0,
    /// The output went past the last row at least once.
    wrapped: bool = false,

    pub fn init(gpa: std.mem.Allocator, cols: usize, rows: usize) !Screen {
        const cells = try gpa.alloc(u8, cols * rows);
        @memset(cells, ' ');
        return .{ .cols = cols, .rows = rows, .cells = cells };
    }

    fn clear(s: *Screen, r: usize) void {
        @memset(s.cells[r * s.cols ..][0..s.cols], ' ');
    }

    fn newline(s: *Screen) void {
        s.col = 0;
        s.row = (s.row + 1) % s.rows;
        if (s.row == 0) s.wrapped = true;
        s.clear(s.row);
        s.clear((s.row + 1) % s.rows);
    }

    fn put(s: *Screen, c: u8) void {
        if (s.col == s.cols) s.newline();
        s.cells[s.row * s.cols + s.col] = c;
        s.col += 1;
    }

    pub fn feed(s: *Screen, c: u8) void {
        switch (s.esc) {
            1 => {
                s.esc = if (c == '[') 2 else 0;
                return;
            },
            2 => {
                if (0x40 <= c and c <= 0x7e) s.esc = 0;
                return;
            },
            else => {},
        }
        if (c == 0x1b) {
            s.esc = 1;
        } else if (c == '\n') {
            s.newline();
        } else if (c == '\t') {
            s.put(' ');
            while (s.col % 8 != 0 and s.col < s.cols) s.put(' ');
        } else if (0x80 <= c) {
            s.put('?');
        } else if (0x20 <= c and c < 0x7f) {
            s.put(c);
        }
    }

    pub fn line(s: Screen, r: usize) []const u8 {
        return std.mem.trimEnd(u8, s.cells[r * s.cols ..][0..s.cols], " ");
    }
};

pub const Image = struct {
    width: usize,
    height: usize,
    rgb: []const u8,
};

pub fn parsePpm(data: []const u8) !Image {
    var it = std.mem.tokenizeAny(u8, data, " \t\r\n");
    if (!std.mem.eql(u8, it.next() orelse "", "P6")) return error.NotPpm;
    const w = try std.fmt.parseInt(usize, it.next() orelse return error.NotPpm, 10);
    const h = try std.fmt.parseInt(usize, it.next() orelse return error.NotPpm, 10);
    const maxval = it.next() orelse return error.NotPpm;
    if (!std.mem.eql(u8, maxval, "255")) return error.NotPpm;
    // One whitespace byte follows the maximum value.
    const start = it.index + 1;
    if (data.len < start or data.len - start < w * h * 3) return error.ShortPpm;
    return .{ .width = w, .height = h, .rgb = data[start..][0 .. w * h * 3] };
}

pub fn scaleFor(width: usize) usize {
    return if (1600 <= width) 2 else 1;
}

/// The character in a cell, or an error naming what is wrong with it.
pub fn decodeCell(img: Image, scale: usize, r: usize, c: usize) !u8 {
    var bits: [fh]u8 = @splat(0);
    for (0..fh * scale) |y| for (0..fw * scale) |x| {
        const px = (r * fh * scale + y) * img.width + c * fw * scale + x;
        const p = img.rgb[px * 3 ..][0..3];
        const lit = if (p[0] == 0xff and p[1] == 0xff and p[2] == 0xff)
            true
        else if (p[0] == 0 and p[1] == 0 and p[2] == 0)
            false
        else
            return error.PixelNeitherWhiteNorBlack;
        const bit = @as(u8, 0x80) >> @intCast(x / scale);
        const fy = y / scale;
        const was = bits[fy] & bit != 0;
        if (x % scale == 0 and y % scale == 0) {
            if (lit) bits[fy] |= bit;
        } else if (was != lit) return error.UnevenScaledPixel;
    };
    for (font.glyphs, 0..) |g, i| {
        if (std.mem.eql(u8, &g, &bits)) return font.first + @as(u8, @intCast(i));
    }
    return error.UnknownGlyph;
}

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 3) {
        std.debug.print("usage: fbcon-check <serial.log> <screen.ppm>\n", .{});
        return 2;
    }
    const log = try std.Io.Dir.cwd().readFileAlloc(io, args[1], arena, .unlimited);
    const ppm = try std.Io.Dir.cwd().readFileAlloc(io, args[2], arena, .unlimited);
    const img = try parsePpm(ppm);
    const scale = scaleFor(img.width);
    const cols = img.width / (fw * scale);
    const rows = img.height / (fh * scale);
    if (cols == 0 or rows < 2) return error.ScreenTooSmall;

    const start = std.mem.indexOf(u8, log, kernel_start) orelse {
        std.debug.print("fbcon-check: no kernel output in {s}\n", .{args[1]});
        return 1;
    };
    var want = try Screen.init(arena, cols, rows);
    for (log[start..]) |c| want.feed(c);

    var got = try Screen.init(arena, cols, rows);
    var bad: usize = 0;
    for (0..rows) |r| for (0..cols) |c| {
        got.cells[r * cols + c] = decodeCell(img, scale, r, c) catch |err| blk: {
            if (bad < 10) std.debug.print("fbcon-check: row {d} column {d}: {t}\n", .{ r, c, err });
            bad += 1;
            break :blk '#';
        };
    };
    var differ: usize = 0;
    var nonblank: usize = 0;
    for (0..rows) |r| {
        if (got.line(r).len != 0) nonblank += 1;
        if (!std.mem.eql(u8, got.line(r), want.line(r))) {
            if (differ < 10) std.debug.print("fbcon-check: row {d}\n  screen: \"{s}\"\n  serial: \"{s}\"\n", .{ r, got.line(r), want.line(r) });
            differ += 1;
        }
    }
    if (bad != 0 or differ != 0 or nonblank == 0) {
        std.debug.print("fbcon-check: {d}x{d} screen (scale {d}): {d} bad cells, {d} rows differ, {d} rows with text\n", .{ cols, rows, scale, bad, differ, nonblank });
        return 1;
    }
    std.debug.print("fbcon-check: {d}x{d} screen (scale {d}) matches the serial log, {d} rows with text, {s}\n", .{ cols, rows, scale, nonblank, if (want.wrapped) "output wrapped" else "whole output" });
    return 0;
}

test "rows wrap at the column limit, newline clears the next row" {
    var s = try Screen.init(std.testing.allocator, 4, 3);
    defer std.testing.allocator.free(s.cells);
    for ("abcd\nefghij\nk") |c| s.feed(c);
    // abcd fills row 0 exactly, so the newline does not leave a blank row;
    // efghij wraps from row 1 into row 2; k wraps to row 0 and row 1 is cleared.
    try std.testing.expectEqualStrings("k", s.line(0));
    try std.testing.expectEqualStrings("", s.line(1));
    try std.testing.expectEqualStrings("ij", s.line(2));
}

test "tabs, escapes and control characters" {
    var s = try Screen.init(std.testing.allocator, 20, 3);
    defer std.testing.allocator.free(s.cells);
    for ("\x1b[0m\x1b[32ma\tb\r\x01\xc3\x1b(c") |c| s.feed(c);
    try std.testing.expectEqualStrings("a       b?c", s.line(0));
}

test "a tab stops at the last column" {
    var s = try Screen.init(std.testing.allocator, 10, 3);
    defer std.testing.allocator.free(s.cells);
    for ("abcdefghi\tz") |c| s.feed(c);
    try std.testing.expectEqualStrings("abcdefghi ", s.cells[0..10]);
    try std.testing.expectEqualStrings("z", s.line(1));
}

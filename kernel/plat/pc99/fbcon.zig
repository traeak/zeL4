// SPDX-License-Identifier: GPL-2.0-only
//
// zeL4-only: framebuffer console, with no upstream counterpart (PLAN.md, M7
// step 4). With `fb_console` on the command line, every byte the kernel
// sends to the debug serial port is also drawn on the framebuffer that the
// boot loader describes in the Multiboot 2 framebuffer tag, so a machine
// without a serial port shows the kernel's and the root task's output.
// Serial output is unchanged.
//
// Screen model (tools/fbcon-check decodes screenshots with the same model):
// - White 8x16 glyphs (font.zig) on black, each pixel doubled when the
//   screen is at least 1600 pixels wide. cols and rows are the whole cells
//   that fit.
// - Printable ASCII is drawn; other bytes from 0x80 up are drawn as `?`.
//   `\r` and other control characters are dropped; `\t` moves to the next
//   multiple of 8 columns (not past the last); ANSI CSI sequences (ESC `[`,
//   parameters, a final byte from 0x40 to 0x7e) are dropped, as is any other
//   ESC with the byte after it.
// - A character that does not fit on the row goes to the start of the next
//   (the wrap happens when the character is drawn, so a full row followed by
//   `\n` does not leave an empty row).
// - `\n` moves to the start of the next row, wrapping from the last row to
//   the first instead of scrolling (reads from an uncached framebuffer are
//   slow), and clears that row and the one after it, so the blank row below
//   the cursor marks where the newest output ends.
//
// Output from before the framebuffer is known is kept (up to early.len
// bytes) and drawn when it is. Only a direct-RGB framebuffer of 24 or 32 bits
// per pixel is used; anything else leaves the console off, silently.
//
// Mapping: a framebuffer wholly below 4 GiB is drawn through PPTR_BASE at
// once: head.zig's boot page tables map the first 4 GiB there, and the
// kernel window maps it in every address space after that. One anywhere
// else (above 4 GiB with Above 4G Decoding; possibly above the kernel
// window's 510 GiB) gets its own mapping: map_kernel_window maps it with 2
// MiB pages in the kernel's device gigabyte (KDEV_BASE), from PD entry
// kdev_first_pd, which every address space shares, and the console starts
// (windowActive) once boot_sys has switched to the kernel's page tables;
// output until then is kept. A panic before that point is not drawn. The
// command-line option `fb_console_remap` takes this path for any
// framebuffer, so QEMU, whose framebuffers are all below 4 GiB, can test it.

const std = @import("std");
const font = @import("font.zig");
const hw = @import("hardware.zig");
const mb2 = @import("../../arch/x86/kernel/multiboot2.zig");

/// mapping: on, waiting for its own mapping (windowActive).
const State = enum(u8) { buffering, off, on, mapping };
var state: State = .buffering;

var early: [16384]u8 = @splat(0);
var early_len: usize = 0;

/// Highest physical address the boot page tables map at PPTR_BASE.
const boot_mapped_top: u64 = 1 << 32;
/// Physical addresses a 2 MiB page table entry can hold here (51 bits, the
/// generated pde_large_new's page_base_address field).
const phys_top: u64 = 1 << 51;
const large_page: u64 = 1 << 21;
/// The framebuffer's own mapping: PD entries of the device gigabyte from
/// here (512 MiB in), at most kdev_max_pages of them (up to entry 510).
/// Upstream uses entry 0 (the device page table), entry 1 (the kernel log
/// buffer) and entry 511 (the benchmark trace log); the last two are not
/// configured here, but stay free.
pub const kdev_first_pd = 256;
pub const kdev_max_pages = 255;
var map_paddr: u64 = 0;
var map_pages: usize = 0;
var map_offset: usize = 0;
/// Screens at least this wide get each font pixel doubled.
const scale2_width: u32 = 1600;
const fg: u32 = 0x00ffffff;

var base: usize = 0;
var pitch: usize = 0;
var bytes_pp: usize = 0;
var scale: usize = 1;
var cols: usize = 0;
var rows: usize = 0;
var col: usize = 0;
var row: usize = 0;
/// Cells drawn in each row since it was last cleared, so a newline clears
/// only those (clearing whole rows of a large uncached framebuffer is slow).
const max_rows = 1024;
var row_used: [max_rows]u16 = @splat(0);
/// 0: text; 1: after ESC; 2: inside a CSI sequence.
var esc: u8 = 0;
/// Set while drawing, so a panic raised inside the console does not re-enter it.
var busy: bool = false;

/// Decide, once the boot information has been read, whether the console is
/// on; draw what was kept until then.
pub fn setup(enabled: bool, remap: bool, info: *const mb2.multiboot2_fb_t) void {
    if (state != .buffering) return;
    state = .off;
    if (!enabled or !check(remap, info)) early_len = 0;
}

/// Validate the framebuffer and start the console, or prepare its own
/// mapping (state mapping); false leaves it off.
fn check(remap: bool, info: *const mb2.multiboot2_fb_t) bool {
    const addr = info.addr;
    const width = info.width;
    const height = info.height;
    if (info.type != 1) return false; // direct RGB
    bytes_pp = switch (info.bpp) {
        24 => 3,
        32 => 4,
        else => return false,
    };
    scale = if (scale2_width <= width) 2 else 1;
    const cw = font.width * scale;
    const ch = font.height * scale;
    if (@as(u64, info.pitch) < @as(u64, width) * bytes_pp) return false;
    const size = @as(u64, info.pitch) * height;
    if (addr == 0 or phys_top < size or phys_top - size < addr) return false;
    cols = width / cw;
    rows = height / ch;
    if (cols == 0 or rows < 2 or max_rows < rows) return false;
    pitch = info.pitch;

    if (!remap and size <= boot_mapped_top and addr <= boot_mapped_top - size) {
        start(hw.paddr_to_pptr(addr));
        return true;
    }
    map_paddr = addr & ~(large_page - 1);
    map_offset = addr - map_paddr;
    const pages = (map_offset + size + large_page - 1) / large_page;
    if (kdev_max_pages < pages) return false;
    map_pages = pages;
    state = .mapping;
    return true;
}

/// The mapping map_kernel_window is to make for the console, if any.
pub fn kdevMapping() ?struct { paddr: u64, pages: usize } {
    if (state != .mapping) return null;
    return .{ .paddr = map_paddr, .pages = map_pages };
}

/// Called once the kernel's page tables, with the console's mapping, are
/// in use.
pub fn windowActive() void {
    if (state != .mapping) return;
    start(hw.KDEV_BASE + kdev_first_pd * large_page + map_offset);
}

/// Clear the screen at `b` and draw what was kept.
fn start(b: usize) void {
    base = b;
    var y: usize = 0;
    while (y < rows) : (y += 1) clearCells(y, cols);
    col = 0;
    row = 0;
    esc = 0;
    state = .on;
    for (early[0..early_len]) |c| emit(c);
    early_len = 0;
}

/// One byte of debug output.
pub fn putchar(c: u8) void {
    switch (state) {
        .off => return,
        .buffering, .mapping => {
            if (early_len < early.len) {
                early[early_len] = c;
                early_len += 1;
            }
            return;
        },
        .on => {},
    }
    if (busy) return;
    busy = true;
    defer busy = false;
    emit(c);
}

fn emit(c: u8) void {
    if (esc == 1) {
        esc = if (c == '[') 2 else 0;
        return;
    }
    if (esc == 2) {
        if (0x40 <= c and c <= 0x7e) esc = 0;
        return;
    }
    switch (c) {
        0x1b => esc = 1,
        '\n' => newline(),
        '\t' => {
            glyph(' ');
            while (col % 8 != 0 and col < cols) glyph(' ');
        },
        else => {
            if (c < 0x20 or c == 0x7f) return;
            glyph(if (c <= font.last) c else '?');
        },
    }
}

fn glyph(c: u8) void {
    if (col == cols) newline();
    drawCell(row, col, &font.glyphs[c - font.first]);
    col += 1;
    if (row_used[row] < col) row_used[row] = @intCast(col);
}

fn newline() void {
    col = 0;
    row = (row + 1) % rows;
    clearRow(row);
    clearRow((row + 1) % rows);
}

fn putPixel(p: usize, v: u32) void {
    if (bytes_pp == 4) {
        @as(*volatile u32, @ptrFromInt(p)).* = v;
    } else {
        const b: *volatile [3]u8 = @ptrFromInt(p);
        b[0] = @truncate(v);
        b[1] = @truncate(v >> 8);
        b[2] = @truncate(v >> 16);
    }
}

fn drawCell(r: usize, c: usize, g: *const [font.height]u8) void {
    const x0 = c * font.width * scale;
    const y0 = r * font.height * scale;
    var dy: usize = 0;
    while (dy < font.height * scale) : (dy += 1) {
        const bits = g[dy / scale];
        var p = base + (y0 + dy) * pitch + x0 * bytes_pp;
        var dx: usize = 0;
        while (dx < font.width * scale) : (dx += 1) {
            const lit = bits & (@as(u8, 0x80) >> @intCast(dx / scale)) != 0;
            putPixel(p, if (lit) fg else 0);
            p += bytes_pp;
        }
    }
}

fn clearRow(r: usize) void {
    clearCells(r, row_used[r]);
    row_used[r] = 0;
}

/// Clear the first n cells of row r.
fn clearCells(r: usize, n: usize) void {
    const line_bytes = n * font.width * scale * bytes_pp;
    const y0 = r * font.height * scale;
    var dy: usize = 0;
    while (dy < font.height * scale) : (dy += 1) {
        const p = base + (y0 + dy) * pitch;
        var i: usize = 0;
        while (i < line_bytes) : (i += bytes_pp) putPixel(p + i, 0);
    }
}

// SPDX-License-Identifier: BSD-2-Clause
//
// M19 step 4: a picture by the card, the Mandelbrot set in a white frame, each thread a point. The same source runs on
// the CPU. Whole numbers only, with 24 bits behind the point.

const builtin = @import("builtin");
const std = @import("std");

pub const panic = std.debug.no_panic;

pub const group = 64;

/// What the program is given: where the points go, how many there are, and how many words a line has.
pub const Arguments = extern struct { out: u64, width: u32, height: u32, pitch: u32 };

const one = 1 << 24;
const most = 96;
const frame = 4;

fn times(a: i32, b: i32) i32 {
    return @truncate(@as(i64, a) *% b >> 24);
}

fn least(v: u32) u32 {
    return @min(255, v);
}

/// The colour of a point: red, green and blue from bit 16 down.
pub fn point(x: u32, y: u32, width: u32, height: u32) u32 {
    if (x < frame or y < frame or width -% frame <= x or height -% frame <= y) return 0xff_ffff;
    // The height is 2.5; the middle is at -0.625 and 0.
    const step: i32 = @intCast(one * 5 / 2 / height);
    const cx = (@as(i32, @bitCast(x)) -% @as(i32, @bitCast(width / 2))) *% step -% one * 5 / 8;
    const cy = (@as(i32, @bitCast(y)) -% @as(i32, @bitCast(height / 2))) *% step;
    var a: i32 = 0;
    var b: i32 = 0;
    for (0..most) |n| {
        const aa = times(a, a);
        const bb = times(b, b);
        if (4 * one < aa +% bb) {
            const k: u32 = @intCast(n);
            return least(11 * k) << 16 | least(5 * k) << 8 | least(60 + 9 * k);
        }
        b = 2 *% times(a, b) +% cy;
        a = aa -% bb +% cx;
    }
    return 0;
}

fn onCard(out: [*]addrspace(.global) volatile u32, width: u32, height: u32, pitch: u32) callconv(.amdgcn_kernel) void {
    const i = @workGroupId(0) * group + @workItemId(0);
    const y = i / width;
    // The last group may have threads without a point.
    if (height <= y) return;
    const x = i % width;
    out[y * pitch + x] = point(x, y, width, height);
}

comptime {
    if (builtin.cpu.arch == .amdgcn) @export(&onCard, .{ .name = "picture" });
}

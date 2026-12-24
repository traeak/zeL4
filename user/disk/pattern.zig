// SPDX-License-Identifier: BSD-2-Clause
//
// What is on the disk that user/disk reads: tools/diskimg writes it. Each
// sector starts with its number, and no two are the same.

const std = @import("std");

pub const sector = 512;
/// Not a round number, so that the last read of many is a short one.
pub const sectors = 4096 + 24;
/// QEMU is told to fail reads of this one, on the NVMe disk (build.zig).
pub const unreadable = 4003;

pub fn byteAt(number: u64, i: usize) u8 {
    if (i < 8) return @truncate(number >> @intCast(8 * i));
    var x = (number *% 0x9e37_79b9_7f4a_7c15) ^ (@as(u64, i / 8) *% 0xc2b2_ae3d_27d4_eb4f);
    x ^= x >> 29;
    x *%= 0xbf58_476d_1ce4_e5b9;
    x ^= x >> 32;
    return @truncate(x >> @intCast(8 * (i % 8)));
}

/// Whether these are the disk's sectors from that number on.
pub fn holds(data: []const volatile u8, first: u64) bool {
    for (data, 0..) |x, i| if (x != byteAt(first + i / sector, i % sector)) return false;
    return true;
}

test "no two sectors are the same" {
    var a: [sector]u8 = undefined;
    for (&a, 0..) |*x, i| x.* = byteAt(7, i);
    try std.testing.expect(holds(&a, 7));
    try std.testing.expect(!holds(&a, 8));
    // Nor when one is behind the other by some bytes.
    try std.testing.expect(!holds(a[8..], 7));
    a[511] ^= 1;
    try std.testing.expect(!holds(&a, 7));
}

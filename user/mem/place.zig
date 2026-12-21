// SPDX-License-Identifier: BSD-2-Clause
//
// Where the kernel puts the next object retyped from an untyped (M10
// step 2). seL4 keeps one watermark per untyped (its free index): a retype
// of objects of 2^b bytes starts at the watermark rounded up to 2^b, and
// moves it past them; nothing below it is reused until the untyped is
// revoked. Mirroring that lets the allocator know before the call whether
// an object fits. Pure, with host tests.

const std = @import("std");

pub const Untyped = struct {
    paddr: u64,
    size_bits: u6,
    /// Bytes from the start up to the watermark.
    watermark: u64 = 0,

    pub fn size(u: Untyped) u64 {
        return @as(u64, 1) << u.size_bits;
    }

    /// The offset of the next `count` objects of 2^obj_bits bytes, or null
    /// if they do not fit.
    pub fn place(u: Untyped, obj_bits: u6, count: u64) ?u64 {
        if (u.size_bits < obj_bits) return null;
        const align_mask = (@as(u64, 1) << obj_bits) - 1;
        const at = (u.watermark + align_mask) & ~align_mask;
        const need = count << obj_bits;
        if (u.size() < at or u.size() - at < need) return null;
        return at;
    }

    /// Record a retype that `place` allowed.
    pub fn commit(u: *Untyped, at: u64, obj_bits: u6, count: u64) void {
        u.watermark = at + (count << obj_bits);
    }
};

test "place: alignment and the end" {
    var u: Untyped = .{ .paddr = 0x100_0000, .size_bits = 14 };
    // An endpoint (16 bytes), then 4 KiB frames start at the next 4 KiB.
    try std.testing.expectEqual(@as(?u64, 0), u.place(4, 1));
    u.commit(0, 4, 1);
    try std.testing.expectEqual(@as(?u64, 0x1000), u.place(12, 1));
    // Three frames fit after it, a fourth does not.
    try std.testing.expectEqual(@as(?u64, 0x1000), u.place(12, 3));
    try std.testing.expectEqual(@as(?u64, null), u.place(12, 4));
    u.commit(0x1000, 12, 3);
    try std.testing.expectEqual(@as(?u64, null), u.place(4, 1));
    // An object larger than the untyped never fits.
    const small: Untyped = .{ .paddr = 0, .size_bits = 12 };
    try std.testing.expectEqual(@as(?u64, null), small.place(13, 1));
}

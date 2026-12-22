// SPDX-License-Identifier: BSD-2-Clause
//
// CSpace slot bookkeeping (M10 step 2): which slots of a range of a CNode
// are taken, one bit each, in memory the caller provides. Pure: it never
// talks to the kernel, so it has host tests. Single-threaded.

const std = @import("std");
const cast = @import("sel4_cast").cast;

pub const Slots = struct {
    /// The first slot of the range.
    start: u64,
    /// One bit per slot, set when taken; the range is bits.len * 64 slots.
    bits: []u64,
    /// Where the next search starts.
    hint: usize = 0,
    used: usize = 0,

    pub fn init(start: u64, bits: []u64) Slots {
        @memset(bits, 0);
        return .{ .start = start, .bits = bits };
    }

    pub fn capacity(s: *const Slots) usize {
        return s.bits.len * 64;
    }

    /// A free slot, now taken, or null when the range is full.
    pub fn alloc(s: *Slots) ?u64 {
        const n = s.capacity();
        var k: usize = 0;
        while (k < n) : (k += 1) {
            const i = (s.hint + k) % n;
            const word = &s.bits[i / 64];
            const mask = @as(u64, 1) << cast(u6, i % 64);
            if (word.* & mask == 0) {
                word.* |= mask;
                s.hint = (i + 1) % n;
                s.used += 1;
                return s.start + i;
            }
        }
        return null;
    }

    /// Give a slot back. The caller has emptied it (CNode delete).
    pub fn free(s: *Slots, slot: u64) void {
        std.debug.assert(s.start <= slot and slot < s.start + s.capacity());
        const i = cast(usize, slot - s.start);
        const mask = @as(u64, 1) << cast(u6, i % 64);
        std.debug.assert(s.bits[i / 64] & mask != 0);
        s.bits[i / 64] &= ~mask;
        s.used -= 1;
    }
};

test "slots: all of them once, then none, then the freed one" {
    var bits: [2]u64 = undefined;
    var s: Slots = .init(0x1000, &bits);
    var seen: [128]bool = @splat(false);
    for (0..128) |_| {
        const x = s.alloc().?;
        try std.testing.expect(0x1000 <= x and x < 0x1080);
        try std.testing.expect(!seen[x - 0x1000]);
        seen[x - 0x1000] = true;
    }
    try std.testing.expectEqual(@as(?u64, null), s.alloc());
    s.free(0x1041);
    try std.testing.expectEqual(@as(?u64, 0x1041), s.alloc());
    try std.testing.expectEqual(@as(usize, 128), s.used);
}

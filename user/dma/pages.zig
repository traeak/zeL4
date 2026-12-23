// SPDX-License-Identifier: BSD-2-Clause
//
// Which pages of a range of addresses are given out, and where a buffer can
// go that a device is to reach (M13). The addresses are those the device
// uses. Pure: it never talks to the kernel, so it has host tests.
// Single-threaded.

const std = @import("std");

pub const page = 4096;

/// What a device asks of a buffer's address.
pub const Limits = struct {
    /// How many address bits it has. One with fewer than an address needs may
    /// drop the upper ones and write somewhere else.
    address_bits: u7 = 64,
    /// A power of two. Buffers start at a page in any case.
    alignment: u64 = page,
    /// A power of two that no buffer may go across a multiple of, or 0.
    boundary: u64 = 0,

    fn valid(l: Limits) bool {
        return l.address_bits != 0 and l.address_bits <= 64 and @popCount(l.alignment) == 1 and @popCount(l.boundary) <= 1;
    }

    /// Whether the device can have len bytes at an address.
    pub fn allow(l: Limits, address: u64, len: u64) bool {
        const last = std.math.add(u64, address, len - 1) catch return false;
        if (l.address_bits < 64 and last >> @intCast(l.address_bits) != 0) return false;
        if (address & (l.alignment - 1) != 0) return false;
        return l.boundary == 0 or (address ^ last) & ~(l.boundary - 1) == 0;
    }
};

pub const Error = error{
    /// No length, or limits that are not powers of two.
    InvalidArgument,
    /// No place in the range is within the limits, even with all of it free.
    OutOfReach,
    /// There is one, but it is not free.
    OutOfPages,
};

pub const Range = struct {
    /// The address of the first page.
    base: u64,
    count: usize,
    /// One bit per page, set when taken.
    bits: []u64,
    used: usize = 0,
    /// Pages taken behind each buffer, so that no other begins at its end.
    guard: usize = 0,

    pub fn init(base: u64, count: usize, bits: []u64) Range {
        std.debug.assert(base & (page - 1) == 0 and count <= bits.len * 64);
        @memset(bits, 0);
        return .{ .base = base, .count = count, .bits = bits };
    }

    /// How many pages len bytes take.
    pub fn pages(len: u64) u64 {
        return if (len == 0) 0 else (len - 1) / page + 1;
    }

    pub fn address(r: *const Range, first: usize) u64 {
        return r.base + @as(u64, first) * page;
    }

    fn taken(r: *const Range, i: usize) bool {
        return r.bits[i / 64] >> @intCast(i % 64) & 1 != 0;
    }

    fn flip(r: *Range, first: usize, n: usize) void {
        for (first..first + n) |i| r.bits[i / 64] ^= @as(u64, 1) << @intCast(i % 64);
    }

    /// Take pages for len bytes, the lowest that will do. Returns the first.
    pub fn alloc(r: *Range, len: u64, limits: Limits) Error!usize {
        if (len == 0 or !limits.valid()) return error.InvalidArgument;
        if (r.count < pages(len)) return error.OutOfReach;
        const n = pages(len) + r.guard;
        if (r.count < n) return error.OutOfReach;
        var reachable = false;
        // Pages before this one can't be the first: one after them is taken.
        var from: usize = 0;
        for (0..r.count - @as(usize, @intCast(n)) + 1) |first| {
            if (!limits.allow(r.address(first), len)) continue;
            reachable = true;
            if (first < from) continue;
            for (first..first + @as(usize, @intCast(n))) |i| {
                if (r.taken(i)) from = i + 1;
            }
            if (first < from) continue;
            r.flip(first, @intCast(n));
            r.used += @intCast(n);
            return first;
        }
        return if (reachable) error.OutOfPages else error.OutOfReach;
    }

    /// Give back what alloc returned for this length.
    pub fn free(r: *Range, first: usize, len: u64) void {
        const n = @as(usize, @intCast(pages(len))) + r.guard;
        for (first..first + n) |i| std.debug.assert(r.taken(i));
        r.flip(first, n);
        r.used -= n;
    }

    /// Never give out a page that is free now.
    pub fn exclude(r: *Range, i: usize) void {
        std.debug.assert(!r.taken(i));
        r.flip(i, 1);
        r.used += 1;
    }
};

const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;

test "pages: the lowest free ones, and all of them" {
    var bits: [2]u64 = undefined;
    var r: Range = .init(0x10_0000, 70, &bits);
    try expectEqual(0, try r.alloc(1, .{}));
    try expectEqual(1, try r.alloc(page, .{}));
    try expectEqual(2, try r.alloc(page + 1, .{}));
    // Across the end of a word of bits.
    try expectEqual(4, try r.alloc(66 * page, .{}));
    try expectEqual(70, r.used);
    try expectError(error.OutOfPages, r.alloc(1, .{}));
    r.free(2, page + 1);
    try expectError(error.OutOfPages, r.alloc(3 * page, .{}));
    try expectEqual(2, try r.alloc(2 * page, .{}));
    r.free(1, 1);
    r.free(4, 66 * page);
    // Page 1 is too small for it.
    try expectEqual(4, try r.alloc(2 * page, .{}));
    try expectEqual(1, try r.alloc(1, .{}));
    try expectEqual(6, r.used);
    try expectEqual(0x10_4000, r.address(4));
}

test "pages: what can never be" {
    var bits: [1]u64 = undefined;
    var r: Range = .init(0x10_0000, 16, &bits);
    try expectError(error.InvalidArgument, r.alloc(0, .{}));
    try expectError(error.InvalidArgument, r.alloc(1, .{ .alignment = 0 }));
    try expectError(error.InvalidArgument, r.alloc(1, .{ .alignment = 0x3000 }));
    try expectError(error.InvalidArgument, r.alloc(1, .{ .boundary = 0x3000 }));
    try expectError(error.InvalidArgument, r.alloc(1, .{ .address_bits = 0 }));
    try expectError(error.InvalidArgument, r.alloc(1, .{ .address_bits = 65 }));
    try expectError(error.OutOfReach, r.alloc(16 * page + 1, .{}));
    try expectError(error.OutOfReach, r.alloc(~@as(u64, 0), .{}));
    try expectError(error.OutOfReach, r.alloc(page + 1, .{ .boundary = page }));
    try expectError(error.OutOfReach, r.alloc(1, .{ .alignment = 0x20_0000 }));
    try expectEqual(0, r.used);
    try expectEqual(0, try r.alloc(16 * page, .{}));
}

test "pages: address bits" {
    var bits: [1]u64 = undefined;
    // The last two pages below 28 bits, and two above.
    var r: Range = .init((1 << 28) - 2 * page, 4, &bits);
    const l: Limits = .{ .address_bits = 28 };
    try expectError(error.OutOfReach, r.alloc(2 * page + 1, l));
    try expectEqual(0, try r.alloc(2 * page, l));
    try expectError(error.OutOfPages, r.alloc(1, l));
    try expectEqual(2, try r.alloc(1, .{ .address_bits = 29 }));
    var high: Range = .init(1 << 28, 4, &bits);
    try expectError(error.OutOfReach, high.alloc(1, l));
    // The last page there is.
    var top: Range = .init(~@as(u64, page - 1), 1, &bits);
    try expectEqual(0, try top.alloc(page, .{}));
    const any: Limits = .{ .alignment = 1 };
    try std.testing.expect(!any.allow(~@as(u64, 0) - 6, 8));
    try std.testing.expect(any.allow(~@as(u64, 0) - 7, 8));
}

test "pages: alignment and boundary, by address and not by page number" {
    var bits: [1]u64 = undefined;
    var r: Range = .init(0x10_3000, 32, &bits);
    try expectEqual(0x10_4000, r.address(try r.alloc(1, .{ .alignment = 0x4000 })));
    try expectEqual(0x10_8000, r.address(try r.alloc(1, .{ .alignment = 0x4000 })));
    // A finer alignment than a page is a page's.
    try expectEqual(0x10_3000, r.address(try r.alloc(1, .{ .alignment = 16 })));
    // 5 to 7 are free, and 9 to 0xb and on: three pages not across 0x10_8000
    // go to the first, and the next three may not cross 0x10_c000.
    try expectEqual(0x10_5000, r.address(try r.alloc(3 * page, .{ .boundary = 0x8000 })));
    try expectEqual(0x10_9000, r.address(try r.alloc(3 * page, .{ .boundary = 0x4000 })));
    try expectEqual(0x10_c000, r.address(try r.alloc(2 * page, .{ .boundary = 0x4000 })));
    try expectEqual(0x11_0000, r.address(try r.alloc(3 * page, .{ .boundary = 0x4000 })));
    // Bytes count, not pages: a buffer may end where the boundary is.
    try expectEqual(0x10_e000, r.address(try r.alloc(2 * page, .{ .boundary = 0x1_0000 })));
}

test "pages: guards, and pages left out" {
    var bits: [1]u64 = undefined;
    var r: Range = .init(0x10_0000, 10, &bits);
    r.guard = 1;
    // The guard is not the device's, so its limits don't count for it.
    try expectEqual(0, try r.alloc(2 * page, .{ .boundary = 0x2000 }));
    try expectEqual(3, r.used);
    r.exclude(4);
    // Page 3 has no room for a guard.
    try expectEqual(5, try r.alloc(1, .{}));
    try expectError(error.OutOfPages, r.alloc(3 * page, .{}));
    try expectEqual(7, try r.alloc(2 * page, .{}));
    try expectError(error.OutOfPages, r.alloc(1, .{}));
    r.free(0, 2 * page);
    r.free(5, 1);
    r.free(7, 2 * page);
    try expectEqual(1, r.used);
    try expectError(error.OutOfReach, r.alloc(10 * page, .{}));
    try expectError(error.OutOfPages, r.alloc(9 * page, .{}));
}

test "pages: against a list of owners" {
    var bits: [3]u64 = undefined;
    var r: Range = .init(0xff0_0000, 150, &bits);
    var owner: [150]u8 = @splat(0);
    var lens: [40]u64 = @splat(0);
    var at: [40]usize = undefined;
    var prng: std.Random.DefaultPrng = .init(13);
    const random = prng.random();
    for (0..20000) |_| {
        const k = random.uintLessThan(usize, lens.len);
        if (lens[k] != 0) {
            r.free(at[k], lens[k]);
            for (&owner) |*o| if (o.* == k + 1) {
                o.* = 0;
            };
            lens[k] = 0;
            continue;
        }
        const len = random.intRangeAtMost(u64, 1, 12 * page);
        const l: Limits = .{
            .address_bits = random.intRangeAtMost(u7, 27, 30),
            .alignment = @as(u64, page) << random.uintLessThan(u6, 5),
            .boundary = if (random.boolean()) 0 else @as(u64, page) << random.uintLessThan(u6, 6),
        };
        const n: usize = @intCast(Range.pages(len));
        // The first place, looked for the slow way.
        var want: Error!usize = error.OutOfReach;
        for (0..150 - n + 1) |first| {
            if (!l.allow(r.address(first), len)) continue;
            if (std.mem.allEqual(u8, owner[first..][0..n], 0)) {
                want = first;
                break;
            }
            want = error.OutOfPages;
        }
        const got = r.alloc(len, l);
        try expectEqual(want, got);
        const first = got catch continue;
        @memset(owner[first..][0..n], @intCast(k + 1));
        lens[k] = len;
        at[k] = first;
        try expectEqual(150 - std.mem.count(u8, &owner, &.{0}), r.used);
    }
}

// SPDX-License-Identifier: BSD-2-Clause
//
// What the two network cards of user/net say to each other (M14). A card drops
// frames when it has no buffer for them, so each side sends no more than
// `window` that the other has not acknowledged, with its own frames or, if it has
// none to send, with short ones. Nothing is sent twice: on this wire nothing
// may be lost, and a frame that is missing is an error. Pure, with host tests.

const std = @import("std");

pub const total = 500;
/// Unanswered frames, and as many acknowledgements, have to fit in a ring.
pub const window = 8;
pub const shortest = 60;
pub const longest = 1514;
/// For experiments (IEEE 802), in the order on the wire.
const ether_type = [2]u8{ 0x88, 0xb5 };
const header = 24;

pub const Address = [6]u8;

pub const Error = error{
    /// The card should have kept it from us.
    NotForUs,
    /// One is missing, came twice, or came too early.
    OutOfOrder,
    WrongLength,
    WrongContents,
    /// It acknowledges what was not sent, or less than before.
    WrongAnswer,
};

/// Both ends of what is allowed first, and then anything between.
pub fn lengthOf(from: u8, number: u32) u16 {
    if (number < 4) return if (number % 2 == 0) shortest else longest;
    return shortest + @as(u16, @intCast(mix(from, number, 0) % (longest - shortest + 1)));
}

fn mix(from: u8, number: u32, i: usize) u64 {
    var x = (@as(u64, from) << 56 | @as(u64, number) << 24 | i) *% 0x9e37_79b9_7f4a_7c15;
    x ^= x >> 29;
    x *%= 0xbf58_476d_1ce4_e5b9;
    return x ^ x >> 32;
}

pub const Talk = struct {
    us: Address,
    them: Address,
    /// Of ours, sent and acknowledged; of theirs, received and acknowledged.
    sent: u32 = 0,
    acknowledged: u32 = 0,
    received: u32 = 0,
    told: u32 = 0,
    /// Lengths of theirs.
    least: u16 = std.math.maxInt(u16),
    most: u16 = 0,

    /// Write the next frame, and return its length, or null if there is nothing
    /// to say now.
    pub fn next(t: *Talk, to: *volatile [longest]u8) ?u16 {
        const data = t.sent < total and t.sent - t.acknowledged < window;
        if (!data and t.told == t.received) return null;
        const len = if (data) lengthOf(t.us[5], t.sent) else shortest;
        put(to, t.them, t.us, data, t.sent, t.received);
        for (to[header..len], header..) |*x, i| x.* = if (data) @truncate(mix(t.us[5], t.sent, i)) else 0;
        t.sent += @intFromBool(data);
        t.told = t.received;
        return len;
    }

    pub fn heard(t: *Talk, f: []const volatile u8) Error!void {
        if (f.len < shortest) return error.WrongLength;
        for (f[0..14], t.us ++ t.them ++ ether_type) |x, want| if (x != want) return error.NotForUs;
        const answer = wordOf(f[20..24]);
        if (answer < t.acknowledged or t.sent < answer) return error.WrongAnswer;
        t.acknowledged = answer;
        if (f[14] == 0) return if (f.len == shortest) {} else error.WrongLength;
        const n = wordOf(f[16..20]);
        if (n != t.received) return error.OutOfOrder;
        if (f.len != lengthOf(t.them[5], n)) return error.WrongLength;
        for (f[header..], header..) |x, i| if (x != @as(u8, @truncate(mix(t.them[5], n, i)))) return error.WrongContents;
        t.received += 1;
        t.least = @min(t.least, @as(u16, @intCast(f.len)));
        t.most = @max(t.most, @as(u16, @intCast(f.len)));
    }

    /// All was said, and heard, and they know.
    pub fn over(t: *const Talk) bool {
        return t.acknowledged == total and t.received == total and t.told == total;
    }
};

/// A frame that is not for the other card. Returns its length.
pub fn stray(to: *volatile [longest]u8, from: Address) u16 {
    put(to, .{ 2, 0, 0, 0, 0, 0x99 }, from, true, 0, 0);
    @memset(to[header..shortest], 0);
    return shortest;
}

fn put(to: *volatile [longest]u8, them: Address, us: Address, data: bool, n: u32, answer: u32) void {
    for (to[0..16], them ++ us ++ ether_type ++ [2]u8{ @intFromBool(data), 0 }) |*x, v| x.* = v;
    for (to[16..header], 0..) |*x, i| x.* = @truncate((if (i < 4) n else answer) >> @intCast(8 * (i % 4)));
}

fn wordOf(b: *const volatile [4]u8) u32 {
    var n: u32 = 0;
    for (0..4) |i| n |= @as(u32, b[i]) << @intCast(8 * i);
    return n;
}

// ---- host tests ----

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;

const a_address: Address = .{ 2, 0, 0, 0, 0, 0xa };
const b_address: Address = .{ 2, 0, 0, 0, 0, 0xb };

const Wire = struct {
    frames: [64][longest]u8 = undefined,
    lengths: [64]u16 = undefined,
    in: usize = 0,
    out: usize = 0,

    fn send(w: *Wire, t: *Talk) bool {
        const len = t.next(&w.frames[w.in % 64]) orelse return false;
        w.lengths[w.in % 64] = len;
        w.in += 1;
        return true;
    }
    fn deliver(w: *Wire, t: *Talk) !bool {
        if (w.in == w.out) return false;
        try t.heard(w.frames[w.out % 64][0..w.lengths[w.out % 64]]);
        w.out += 1;
        return true;
    }
};

test "all of it arrives, in any interleaving, and never more than a ring holds" {
    for (0..20) |seed| {
        var rng: std.Random.DefaultPrng = .init(seed);
        var a: Talk = .{ .us = a_address, .them = b_address };
        var b: Talk = .{ .us = b_address, .them = a_address };
        var to_a: Wire = .{};
        var to_b: Wire = .{};
        var idle: usize = 0;
        while (idle < 100) {
            const moved = switch (rng.random().uintLessThan(u8, 4)) {
                0 => to_b.send(&a),
                1 => to_a.send(&b),
                2 => try to_a.deliver(&a),
                else => try to_b.deliver(&b),
            };
            idle = if (moved) 0 else idle + 1;
            for ([_]*Wire{ &to_a, &to_b }) |w| try expect(w.in - w.out <= 2 * window);
        }
        try expect(a.over() and b.over());
        try expectEqual(shortest, a.least);
        try expectEqual(longest, b.most);
    }
}

test "what must not arrive" {
    var a: Talk = .{ .us = a_address, .them = b_address };
    var b: Talk = .{ .us = b_address, .them = a_address };
    var f: [longest]u8 = undefined;
    var g: [longest]u8 = undefined;
    const n = a.next(&f).?;
    const m = a.next(&g).?;
    try expectError(error.OutOfOrder, b.heard(g[0..m]));
    try expectError(error.WrongLength, b.heard(f[0 .. n - 1]));
    try expectError(error.NotForUs, a.heard(f[0..n]));
    var bad = f;
    bad[n - 1] ^= 1;
    try expectError(error.WrongContents, b.heard(bad[0..n]));
    bad = f;
    bad[20] = 1;
    try expectError(error.WrongAnswer, b.heard(bad[0..n]));
    try b.heard(f[0..n]);
    try expectError(error.OutOfOrder, b.heard(f[0..n]));
    try expectError(error.WrongLength, b.heard(g[0 .. m - 1]));
    const s = stray(&f, a_address);
    try expectError(error.NotForUs, b.heard(f[0..s]));
    // Their second frame says they have two of ours, the next one only one.
    try b.heard(g[0..m]);
    var h: [longest]u8 = undefined;
    const k = b.next(&h).?;
    try a.heard(h[0..k]);
    try expectEqual(2, a.acknowledged);
    const l = b.next(&h).?;
    h[20] = 1;
    try expectError(error.WrongAnswer, a.heard(h[0..l]));
}

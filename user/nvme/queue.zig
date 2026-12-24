// SPDX-License-Identifier: BSD-2-Clause
//
// A pair of NVMe queues (M14), written from the NVM Express Base Specification,
// revision 2.0: commands go in one ring, completions come back in another.
// Pure: it has the memory both sides use and never touches a register, so it
// has host tests. Single-threaded.
//
// The device writes the completions, and can write all of the memory. What is
// under way is kept beside it, and a completion of something else breaks the
// queues: nothing is believed until the controller was reset.

const std = @import("std");

pub const Error = error{
    /// The size is not from 2 to max, or the memory is short or not aligned.
    BadSize,
    /// As many commands are under way as can be.
    Full,
    /// The device completed what was not asked.
    Broken,
};

/// A command, but for its identifier.
pub const Command = struct {
    opcode: u8,
    namespace: u32 = 0,
    /// Where the data are (prps).
    data: [2]u64 = .{ 0, 0 },
    /// Command dwords 10 to 15.
    words: [6]u32 = @splat(0),
};

pub const Completion = struct {
    token: u16,
    /// 0 for success. Its low byte is the code, the three bits above that the
    /// type of code.
    status: u15,
    /// Command specific.
    result: u32,
};

pub const command_bytes = 64;
pub const completion_bytes = 16;

pub fn Pair(comptime max: u16) type {
    return struct {
        const Self = @This();

        commands: [*]align(4096) volatile [16]u32,
        completions: [*]align(4096) volatile [4]u32,
        size: u16,
        /// Where the next command goes, and the next completion is.
        tail: u16 = 0,
        head: u16 = 0,
        /// What a completion's phase bit is if it is new. The device turns it
        /// over each time it has filled the ring.
        phase: u1 = 1,
        /// By token.
        under_way: std.StaticBitSet(max) = .empty,
        broken: bool = false,

        /// Queues in this memory, which the device doesn't have yet.
        pub fn init(commands: []align(4096) volatile u8, completions: []align(4096) volatile u8, size: u16) Error!Self {
            if (size < 2 or max < size) return error.BadSize;
            if (commands.len < @as(usize, size) * command_bytes or completions.len < @as(usize, size) * completion_bytes) return error.BadSize;
            // Every phase bit is 0: nothing is new.
            @memset(completions, 0);
            return .{ .commands = @ptrCast(commands.ptr), .completions = @ptrCast(completions.ptr), .size = size };
        }

        /// Add a command. The caller then writes `tail` to its doorbell. The token
        /// comes back with the completion, and may be another's after that.
        pub fn add(q: *Self, c: Command) Error!u16 {
            if (q.broken) return error.Broken;
            // One entry stays free, or a full ring would look like an empty
            // one. The other ring is as large, so it never runs over.
            if (q.size - 1 <= q.under_way.count()) return error.Full;
            const token: u16 = @intCast(q.under_way.complement().findFirstSet().?);
            q.under_way.set(token);
            const w = [16]u32{
                @as(u32, token) << 16 | c.opcode, c.namespace,               0,                    0,
                0,                                0,                         @truncate(c.data[0]), @intCast(c.data[0] >> 32),
                @truncate(c.data[1]),             @intCast(c.data[1] >> 32), c.words[0],           c.words[1],
                c.words[2],                       c.words[3],                c.words[4],           c.words[5],
            };
            for (&q.commands[q.tail], w) |*to, from| to.* = from;
            q.tail = q.after(q.tail);
            return token;
        }

        /// The next completion, or null if there is none yet. After one, the
        /// caller writes `head` to the other doorbell.
        pub fn take(q: *Self) Error!?Completion {
            if (q.broken) return error.Broken;
            const e = &q.completions[q.head];
            // The rest of it counts only once this one is new.
            const last = @atomicLoad(u32, &e[3], .acquire);
            if (last >> 16 & 1 != q.phase) return null;
            const token: u16 = @truncate(last);
            if (q.size <= token or !q.under_way.isSet(token)) {
                q.broken = true;
                return error.Broken;
            }
            q.under_way.unset(token);
            const c: Completion = .{ .token = token, .status = @intCast(last >> 17), .result = e[0] };
            q.head = q.after(q.head);
            if (q.head == 0) q.phase ^= 1;
            return c;
        }

        fn after(q: *const Self, i: u16) u16 {
            return if (i + 1 == q.size) 0 else i + 1;
        }
    };
}

pub const page = 4096;

/// How many entries of a list prps needs at most for this many bytes.
pub fn listFor(len: u64) usize {
    return @intCast((len + page - 2) / page);
}

/// Say where len bytes from an address on are, which lie in one piece: the two
/// values of a command. The second one is the second page, or if there are more
/// where the list of them is. Null if the address is not a multiple of 4, there
/// is nothing, or the list is too short.
pub fn prps(address: u64, len: u64, list: []volatile u64, list_address: u64) ?[2]u64 {
    if (address % 4 != 0 or len == 0) return null;
    const last = std.math.add(u64, address, len - 1) catch return null;
    const first_page = address & ~@as(u64, page - 1);
    const more = ((last & ~@as(u64, page - 1)) - first_page) / page;
    if (more == 0) return .{ address, 0 };
    if (more == 1) return .{ address, first_page + page };
    if (list.len < more) return null;
    for (list[0..@intCast(more)], 1..) |*e, i| e.* = first_page + i * page;
    return .{ address, list_address };
}

// ---- host tests ----

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;

const Fake = struct {
    commands: [4096]u8 align(4096) = @splat(0xaa),
    /// Whatever was there before: all of them would look new.
    completions: [4096]u8 align(4096) = @splat(0xff),
    size: u16,
    at: u16 = 0,
    phase: u1 = 1,

    fn answer(f: *Fake, token: u16, status: u15, result: u32) void {
        const e = f.completions[@as(usize, f.at) * 16 ..][0..16];
        std.mem.writeInt(u32, e[0..4], result, .little);
        std.mem.writeInt(u32, e[12..16], @as(u32, status) << 17 | @as(u32, f.phase) << 16 | token, .little);
        f.at += 1;
        if (f.at == f.size) {
            f.at = 0;
            f.phase ^= 1;
        }
    }
    fn word(f: *Fake, entry: usize, i: usize) u32 {
        return std.mem.readInt(u32, f.commands[entry * 64 + 4 * i ..][0..4], .little);
    }
};

test "a command as the device reads it" {
    var f: Fake = .{ .size = 4 };
    var q: Pair(8) = try .init(&f.commands, &f.completions, 4);
    try expectEqual(null, try q.take());
    const a = try q.add(.{ .opcode = 6 });
    const token = try q.add(.{ .opcode = 2, .namespace = 1, .data = .{ 0x1_2000_3000, 0x4_5000_6000 }, .words = .{ 10, 11, 12, 13, 14, 15 } });
    try expect(a != token);
    try expectEqual(2, q.tail);
    const want = [16]u32{ @as(u32, token) << 16 | 2, 1, 0, 0, 0, 0, 0x2000_3000, 1, 0x5000_6000, 4, 10, 11, 12, 13, 14, 15 };
    for (want, 0..) |w, i| try expectEqual(w, f.word(1, i));
    try expectEqual(null, try q.take());
    f.answer(token, 0x4080, 77);
    try expectEqual(Completion{ .token = token, .status = 0x4080, .result = 77 }, (try q.take()).?);
    try expectEqual(1, q.head);
    try expectEqual(null, try q.take());
}

test "sizes that can't be" {
    var f: Fake = .{ .size = 8 };
    for ([_]u16{ 0, 1, 9 }) |n| try expectError(error.BadSize, Pair(8).init(&f.commands, &f.completions, n));
    try expectError(error.BadSize, Pair(8).init(f.commands[0..511], &f.completions, 8));
    try expectError(error.BadSize, Pair(8).init(&f.commands, f.completions[0..127], 8));
    _ = try Pair(8).init(f.commands[0..512], f.completions[0..128], 8);
}

test "full, in another order, and around the ring many times" {
    var f: Fake = .{ .size = 5 };
    var q: Pair(8) = try .init(&f.commands, &f.completions, 5);
    var rng: std.Random.DefaultPrng = .init(14);
    var held: [4]u16 = undefined;
    var n: usize = 0;
    var done: usize = 0;
    while (done < 10_000) {
        if (rng.random().boolean()) {
            const at = q.tail;
            if (q.add(.{ .opcode = 2, .namespace = @intCast(done) })) |token| {
                try expectEqual(@as(u32, @intCast(done)), f.word(at, 1));
                for (held[0..n]) |h| try expect(h != token);
                held[n] = token;
                n += 1;
            } else |e| {
                try expectEqual(error.Full, e);
                try expectEqual(4, n);
            }
        } else if (n != 0) {
            const k = rng.random().uintLessThan(usize, n);
            f.answer(held[k], 0, 0);
            try expectEqual(held[k], (try q.take()).?.token);
            try expectEqual(null, try q.take());
            n -= 1;
            held[k] = held[n];
            done += 1;
        }
    }
}

test "a device that completes what was not asked" {
    for ([_]u16{ 1, 4, 0xffff }) |wrong| {
        var f: Fake = .{ .size = 4 };
        var q: Pair(8) = try .init(&f.commands, &f.completions, 4);
        const token = try q.add(.{ .opcode = 2 });
        try expectEqual(0, token);
        f.answer(wrong, 0, 0);
        try expectError(error.Broken, q.take());
        f.answer(token, 0, 0);
        try expectError(error.Broken, q.take());
        try expectError(error.Broken, q.add(.{ .opcode = 2 }));
    }
    // Twice the same.
    var f: Fake = .{ .size = 4 };
    var q: Pair(8) = try .init(&f.commands, &f.completions, 4);
    const token = try q.add(.{ .opcode = 2 });
    f.answer(token, 0, 0);
    f.answer(token, 0, 0);
    _ = (try q.take()).?;
    try expectError(error.Broken, q.take());
}

test "where data are" {
    var list: [4]u64 = @splat(7);
    const at = 0x9000;
    try expectEqual([2]u64{ 0x1000, 0 }, prps(0x1000, 4096, &list, at).?);
    try expectEqual([2]u64{ 0x1ffc, 0 }, prps(0x1ffc, 4, &list, at).?);
    try expectEqual([2]u64{ 0x1ffc, 0x2000 }, prps(0x1ffc, 5, &list, at).?);
    try expectEqual([2]u64{ 0x1000, 0x2000 }, prps(0x1000, 8192, &list, at).?);
    try expectEqual([4]u64{ 7, 7, 7, 7 }, list);
    try expectEqual([2]u64{ 0x1000, at }, prps(0x1000, 8193, &list, at).?);
    try expectEqual([4]u64{ 0x2000, 0x3000, 7, 7 }, list);
    // As long as the list goes, from a page's last bytes on.
    try expectEqual([2]u64{ 0x1ffc, at }, prps(0x1ffc, 4 + 4 * 4096, &list, at).?);
    try expectEqual([4]u64{ 0x2000, 0x3000, 0x4000, 0x5000 }, list);
    try expectEqual(null, prps(0x1ffc, 5 + 4 * 4096, &list, at));
    try expectEqual(5, listFor(5 + 4 * 4096));
    try expectEqual(null, prps(0x1002, 512, &list, at));
    try expectEqual(null, prps(0x1000, 0, &list, at));
    try expectEqual(null, prps(~@as(u64, 3), 512, &list, at));
}

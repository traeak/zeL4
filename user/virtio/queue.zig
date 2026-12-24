// SPDX-License-Identifier: BSD-2-Clause
//
// The split virtqueue (M14), written from the Virtual I/O Device (VIRTIO)
// specification, version 1.2, section 2.7. Pure: it has the memory both sides
// use and never touches a register, so it has host tests. Single-threaded.
//
// The device can write all of that memory. So what must be right for the
// driver to go on, which entries are free and what was asked with each, is
// kept beside it, and what the device puts in the used ring is checked. After
// a wrong answer nothing it says is believed: the queue is broken until the
// device was reset and a new one made.

const std = @import("std");

pub const Error = error{
    /// The size is not a power of two or above max, or the memory is short.
    BadSize,
    /// No parts, one without a length, or one to read after one to write.
    BadParts,
    /// Not that many entries are free now.
    Full,
    /// The device answered what was not asked, or more than there was room for.
    Broken,
};

const Desc = extern struct { address: u64, len: u32, flags: u16, next: u16 };
const flag_next = 1;
const flag_write = 2;

/// A piece of memory in a request, by the device's address.
pub const Part = struct {
    address: u64,
    len: u32,
    /// Whether the device writes it. Those come after the ones it reads.
    write: bool,
};

/// An answer: which request, and how many bytes the device says it wrote. That
/// much is within the request's parts, but it may not be true.
pub const Done = struct { token: u16, written: u32 };

fn availableAt(size: usize) usize {
    return size * @sizeOf(Desc);
}

fn usedAt(size: usize) usize {
    return std.mem.alignForward(usize, availableAt(size) + 6 + 2 * size, 4);
}

/// The memory a queue of this many entries takes.
pub fn bytes(size: usize) usize {
    return usedAt(size) + 6 + 8 * size;
}

pub fn Queue(comptime max: u16) type {
    return struct {
        const Self = @This();
        const none = 0xffff;

        memory: [*]align(16) volatile u8,
        /// Where the device finds it.
        address: u64,
        size: u16,
        /// The entry after this one, in a request or in the free list.
        next: [max]u16 = undefined,
        /// By a request's first entry: how many it has, 0 if there is none,
        /// and how much of it the device may write.
        count: [max]u16 = @splat(0),
        room: [max]u32 = @splat(0),
        first_free: u16,
        free: u16,
        /// Of the available ring and of the used ring: they wrap.
        added: u16 = 0,
        taken: u16 = 0,
        in_flight: u16 = 0,
        broken: bool = false,

        /// A queue in this memory, which nobody uses and which has no answers.
        pub fn init(memory: []align(16) volatile u8, address: u64, size: u16) Error!Self {
            if (size == 0 or max < size or @popCount(size) != 1 or 0x8000 < size) return error.BadSize;
            if (memory.len < bytes(size) or address & 15 != 0) return error.BadSize;
            @memset(memory, 0);
            var q: Self = .{ .memory = memory.ptr, .address = address, .size = size, .first_free = 0, .free = size };
            for (0..size) |i| q.next[i] = if (i + 1 == size) none else @intCast(i + 1);
            // Interrupts are wanted: the available ring's flags stay 0.
            return q;
        }

        /// The addresses the device is told.
        pub fn descriptors(q: *const Self) u64 {
            return q.address;
        }
        pub fn available(q: *const Self) u64 {
            return q.address + availableAt(q.size);
        }
        pub fn used(q: *const Self) u64 {
            return q.address + usedAt(q.size);
        }

        fn at(q: *const Self, comptime T: type, offset: usize) *volatile T {
            return @ptrCast(@alignCast(q.memory + offset));
        }

        /// Ask the device something. The caller then rings its bell. The
        /// token comes back with the answer, and may be another's after that.
        pub fn add(q: *Self, parts: []const Part) Error!u16 {
            if (q.broken) return error.Broken;
            if (parts.len == 0) return error.BadParts;
            var room: u32 = 0;
            var writes = false;
            for (parts) |p| {
                if (p.len == 0 or writes and !p.write) return error.BadParts;
                writes = p.write;
                if (p.write) room = std.math.add(u32, room, p.len) catch return error.BadParts;
            }
            if (q.free < parts.len) return error.Full;

            const token = q.first_free;
            var i = token;
            for (parts, 1..) |p, n| {
                const last = n == parts.len;
                q.at(Desc, i * @sizeOf(Desc)).* = .{
                    .address = p.address,
                    .len = p.len,
                    .flags = @as(u16, if (last) 0 else flag_next) | @as(u16, if (p.write) flag_write else 0),
                    .next = if (last) 0 else q.next[i],
                };
                const after = q.next[i];
                if (last) q.next[i] = none;
                i = after;
            }
            q.first_free = i;
            q.free -= @intCast(parts.len);
            q.count[token] = @intCast(parts.len);
            q.room[token] = room;
            q.in_flight += 1;

            const ring = availableAt(q.size);
            q.at(u16, ring + 4 + 2 * @as(usize, q.added & (q.size - 1))).* = token;
            q.added +%= 1;
            // The device sees the request before it sees that there is one.
            @atomicStore(u16, q.at(u16, ring + 2), q.added, .release);
            return token;
        }

        /// The next answer, or null if there is none yet.
        pub fn take(q: *Self) Error!?Done {
            if (q.broken) return error.Broken;
            const ring = usedAt(q.size);
            const index = @atomicLoad(u16, q.at(u16, ring + 2), .acquire);
            const waiting = index -% q.taken;
            if (waiting == 0) return null;
            if (q.in_flight < waiting) return q.bad();

            const entry = ring + 4 + 8 * @as(usize, q.taken & (q.size - 1));
            const id = q.at(u32, entry).*;
            const written = q.at(u32, entry + 4).*;
            if (q.size <= id or q.count[id] == 0 or q.room[id] < written) return q.bad();

            const token: u16 = @intCast(id);
            var last = token;
            while (q.next[last] != none) last = q.next[last];
            q.next[last] = q.first_free;
            q.first_free = token;
            q.free += q.count[token];
            q.count[token] = 0;
            q.in_flight -= 1;
            q.taken +%= 1;
            return .{ .token = token, .written = written };
        }

        fn bad(q: *Self) Error {
            q.broken = true;
            return error.Broken;
        }
    };
}

// ---- host tests ----

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;

/// A device that answers what it is told to, by its own reading of the memory.
const Fake = struct {
    memory: [4096]u8 align(16) = @splat(0xaa),
    size: u16,
    seen: u16 = 0,
    answered: u16 = 0,

    const base = 0x10000;

    fn get(f: *Fake, comptime T: type, offset: usize) T {
        return std.mem.readInt(T, f.memory[offset..][0..@sizeOf(T)], .little);
    }
    fn put(f: *Fake, comptime T: type, offset: usize, v: T) void {
        std.mem.writeInt(T, f.memory[offset..][0..@sizeOf(T)], v, .little);
    }
    /// The next request's first entry, and its parts.
    fn request(f: *Fake, out: []Part) !struct { u16, []Part } {
        const ring = 16 * @as(usize, f.size);
        try expect(f.seen != f.get(u16, ring + 2));
        const head = f.get(u16, ring + 4 + 2 * @as(usize, f.seen % f.size));
        f.seen +%= 1;
        var i = head;
        for (out, 1..) |*p, n| {
            const d = 16 * @as(usize, i);
            const flags = f.get(u16, d + 12);
            p.* = .{ .address = f.get(u64, d), .len = f.get(u32, d + 8), .write = flags & 2 != 0 };
            if (flags & 1 == 0) return .{ head, out[0..n] };
            i = f.get(u16, d + 14);
            try expect(i < f.size);
        }
        return error.TooLong;
    }
    fn usedRing(f: *const Fake) usize {
        return std.mem.alignForward(usize, 18 * @as(usize, f.size) + 6, 4);
    }
    fn answer(f: *Fake, id: u32, written: u32) void {
        const e = f.usedRing() + 4 + 8 * @as(usize, f.answered % f.size);
        f.put(u32, e, id);
        f.put(u32, e + 4, written);
        f.answered +%= 1;
        f.put(u16, f.usedRing() + 2, f.answered);
    }
};

const three = [_]Part{
    .{ .address = 0x1000, .len = 16, .write = false },
    .{ .address = 0x2000, .len = 512, .write = true },
    .{ .address = 0x3000, .len = 1, .write = true },
};
const one = three[0..1];

test "where the parts of a queue are" {
    // Section 2.7: 16 bytes an entry, 6 + 2 * size, 6 + 8 * size, aligned to 4.
    try expectEqual(4096 + 6 + 512 + 2 + 6 + 2048, bytes(256));
    var f: Fake = .{ .size = 1 };
    const q: Queue(8) = try .init(&f.memory, Fake.base, 1);
    try expectEqual(Fake.base, q.descriptors());
    try expectEqual(Fake.base + 16, q.available());
    try expectEqual(Fake.base + 24, q.used());
    for (f.memory[0..bytes(1)]) |x| try expectEqual(0, x);
}

test "sizes that can't be" {
    var f: Fake = .{ .size = 8 };
    for ([_]u16{ 0, 3, 16 }) |n| try expectError(error.BadSize, Queue(8).init(&f.memory, Fake.base, n));
    try expectError(error.BadSize, Queue(8).init(f.memory[0 .. bytes(8) - 1], Fake.base, 8));
    try expectError(error.BadSize, Queue(8).init(&f.memory, Fake.base + 8, 8));
    _ = try Queue(8).init(f.memory[0..bytes(8)], Fake.base, 8);
}

test "a request goes there and its answer comes back" {
    var f: Fake = .{ .size = 8 };
    var q: Queue(8) = try .init(&f.memory, Fake.base, 8);
    try expectEqual(null, try q.take());
    const token = try q.add(&three);
    var room: [8]Part = undefined;
    const head, const parts = try f.request(&room);
    try expectEqual(token, head);
    try std.testing.expectEqualSlices(Part, &three, parts);
    try expectEqual(null, try q.take());
    f.answer(head, 513);
    try expectEqual(Done{ .token = token, .written = 513 }, (try q.take()).?);
    try expectEqual(null, try q.take());
    try expectEqual(8, q.free);
}

test "parts that can't be" {
    var f: Fake = .{ .size = 8 };
    var q: Queue(8) = try .init(&f.memory, Fake.base, 8);
    try expectError(error.BadParts, q.add(&.{}));
    try expectError(error.BadParts, q.add(&.{ three[1], three[0] }));
    try expectError(error.BadParts, q.add(&.{ three[0], .{ .address = 0, .len = 0, .write = true } }));
    const half: Part = .{ .address = 0, .len = 0x8000_0000, .write = true };
    try expectError(error.BadParts, q.add(&.{ half, half }));
    try expectEqual(8, q.free);
    try expectEqual(0, f.get(u16, 16 * 8 + 2));
}

test "full, and all of it to be had again" {
    var f: Fake = .{ .size = 8 };
    var q: Queue(8) = try .init(&f.memory, Fake.base, 8);
    _ = try q.add(&three);
    _ = try q.add(&three);
    try expectError(error.Full, q.add(&three));
    _ = try q.add(three[0..2]);
    try expectError(error.Full, q.add(one));
    var room: [8]Part = undefined;
    var heads: [3]u16 = undefined;
    for (&heads) |*h| h.*, _ = try f.request(&room);
    // Not in the order they were asked.
    for ([_]usize{ 1, 2, 0 }) |i| f.answer(heads[i], 0);
    for ([_]usize{ 1, 2, 0 }) |i| try expectEqual(heads[i], (try q.take()).?.token);
    var tokens: std.StaticBitSet(8) = .empty;
    for (0..8) |_| tokens.set(try q.add(one));
    try expectEqual(8, tokens.count());
}

test "often enough for every index to wrap" {
    var f: Fake = .{ .size = 4 };
    var q: Queue(8) = try .init(&f.memory, Fake.base, 4);
    var room: [8]Part = undefined;
    var rng: std.Random.DefaultPrng = .init(14);
    var held: [4]struct { head: u16, len: u32 } = undefined;
    var n: usize = 0;
    var asked: u32 = 0;
    while (asked < 150_000) {
        if (rng.random().boolean()) {
            const len = 1 + rng.random().uintLessThan(u32, 1000);
            const parts = [_]Part{ .{ .address = asked, .len = 8, .write = false }, .{ .address = asked, .len = len, .write = true } };
            if (q.add(&parts)) |token| {
                const head, const got = try f.request(&room);
                try expectEqual(token, head);
                try std.testing.expectEqualSlices(Part, &parts, got);
                for (held[0..n]) |h| try expect(h.head != head);
                held[n] = .{ .head = head, .len = len };
                n += 1;
                asked += 1;
            } else |e| {
                try expectEqual(error.Full, e);
                try expectEqual(2, n);
            }
        } else if (n != 0) {
            const k = rng.random().uintLessThan(usize, n);
            const h = held[k];
            n -= 1;
            held[k] = held[n];
            f.answer(h.head, h.len);
            try expectEqual(Done{ .token = h.head, .written = h.len }, (try q.take()).?);
        }
    }
}

test "a device that answers wrongly" {
    const Wrong = enum { outside, never_asked, not_the_first, too_much, twice, far_ahead, backwards };
    for (std.enums.values(Wrong)) |w| {
        var f: Fake = .{ .size = 8 };
        var q: Queue(8) = try .init(&f.memory, Fake.base, 8);
        const a = try q.add(&three);
        const b = try q.add(&three);
        switch (w) {
            .outside => f.answer(8, 0),
            .never_asked => f.answer(7, 0),
            .not_the_first => f.answer(a + 1, 0),
            .too_much => f.answer(a, 514),
            .twice => {
                f.answer(a, 0);
                f.answer(a, 0);
                try expectEqual(a, (try q.take()).?.token);
            },
            .far_ahead => f.put(u16, f.usedRing() + 2, 3),
            .backwards => f.put(u16, f.usedRing() + 2, 0xffff),
        }
        try expectError(error.Broken, q.take());
        // And from then on, whatever it says.
        f.answered = q.taken;
        f.answer(b, 0);
        try expectError(error.Broken, q.take());
        try expectError(error.Broken, q.add(one));
    }
}

test "a device that writes over the requests" {
    var f: Fake = .{ .size = 8 };
    var q: Queue(8) = try .init(&f.memory, Fake.base, 8);
    const token = try q.add(&three);
    @memset(f.memory[0 .. 16 * 8 + 6 + 16], 0xff);
    f.answer(token, 0);
    try expectEqual(token, (try q.take()).?.token);
    var tokens: std.StaticBitSet(8) = .empty;
    for (0..8) |_| tokens.set(try q.add(one));
    try expectEqual(8, tokens.count());
}

// SPDX-License-Identifier: BSD-2-Clause
//
// The rings of descriptors by which an Intel 82574 and its driver pass frames
// (M14), from its datasheet: legacy descriptors, one buffer for each frame.
// Pure: it never touches a register, so it has host tests. Single-threaded.
//
// The device can write all of this memory. What it says of a frame is checked,
// and where the buffers are is kept beside it.

const std = @import("std");

/// The address of the buffer, and the rest.
pub const Descriptor = [2]u64;
const done: u64 = 1 << 32;
const end_of_frame: u64 = 1 << 33;

pub const Error = error{
    /// Not a frame in one buffer, or longer than the buffer.
    BadFrame,
};

/// Frames that arrive, in order.
pub fn Receive(comptime size: u16, comptime buffer: u16) type {
    return struct {
        const Self = @This();

        ring: *align(16) volatile [size]Descriptor,
        /// Where the device finds the buffers, one behind the other.
        buffers: u64,
        next: u16 = 0,

        /// The device may have all but the last: one has to stay out, or a full
        /// ring would look like an empty one. So its tail starts there.
        pub const first_tail = size - 1;

        pub fn init(ring: *align(16) volatile [size]Descriptor, buffers: u64) Self {
            for (ring, 0..) |*d, i| d.* = .{ buffers + i * buffer, 0 };
            return .{ .ring = ring, .buffers = buffers };
        }

        pub const Frame = struct { index: u16, len: u16 };

        /// The next frame, or null. Its buffer is ours until give.
        pub fn take(r: *const Self) Error!?Frame {
            const word = @atomicLoad(u64, &r.ring[r.next][1], .acquire);
            if (word & done == 0) return null;
            const len: u16 = @truncate(word);
            const errors: u8 = @truncate(word >> 40);
            if (word & end_of_frame == 0 or errors != 0 or len == 0 or buffer < len) return error.BadFrame;
            return .{ .index = r.next, .len = len };
        }

        /// Let the device have that buffer again. Returns the new tail.
        pub fn give(r: *Self) u16 {
            const i = r.next;
            r.ring[i] = .{ r.buffers + @as(u64, i) * buffer, 0 };
            r.next = if (i + 1 == size) 0 else i + 1;
            return i;
        }
    };
}

/// Frames to send.
pub fn Transmit(comptime size: u16, comptime buffer: u16) type {
    return struct {
        const Self = @This();

        ring: *align(16) volatile [size]Descriptor,
        buffers: u64,
        tail: u16 = 0,
        /// The oldest that the device has, and how many it has.
        head: u16 = 0,
        under_way: u16 = 0,

        pub fn init(ring: *align(16) volatile [size]Descriptor, buffers: u64) Self {
            for (ring) |*d| d.* = .{ 0, 0 };
            return .{ .ring = ring, .buffers = buffers };
        }

        /// The buffer for the next frame, or null if the device has them all.
        pub fn free(r: *const Self) ?u16 {
            return if (r.under_way == size - 1) null else r.tail;
        }

        /// Send what is in that buffer. The caller then writes `tail` to the
        /// device.
        pub fn add(r: *Self, len: u16) void {
            std.debug.assert(r.under_way < size - 1 and len <= buffer);
            // The end of the frame; with a checksum; and say when it is done.
            const how: u64 = 1 | 2 | 8;
            r.ring[r.tail] = .{ r.buffers + @as(u64, r.tail) * buffer, how << 24 | len };
            r.tail = after(r.tail);
            r.under_way += 1;
        }

        /// Take back what was sent. Returns how many.
        pub fn reclaim(r: *Self) u16 {
            var n: u16 = 0;
            while (r.under_way != 0 and @atomicLoad(u64, &r.ring[r.head][1], .acquire) & done != 0) : (n += 1) {
                r.head = after(r.head);
                r.under_way -= 1;
            }
            return n;
        }

        fn after(i: u16) u16 {
            return if (i + 1 == size) 0 else i + 1;
        }
    };
}

// ---- host tests ----

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

test "receiving, around the ring" {
    var ring: [4]Descriptor align(16) = @splat(.{ 7, ~@as(u64, 0) });
    var r: Receive(4, 2048) = .init(&ring, 0x10_0000);
    for (ring, 0..) |d, i| try expectEqual(Descriptor{ 0x10_0000 + i * 2048, 0 }, d);
    try expectEqual(null, try r.take());
    for (0..11) |n| {
        const i = n % 4;
        // The device may write over the address too.
        ring[i] = .{ 99, done | end_of_frame | (60 + n) };
        const f = (try r.take()).?;
        try expectEqual(i, f.index);
        try expectEqual(60 + n, f.len);
        try expectEqual(i, r.give());
        try expectEqual(Descriptor{ 0x10_0000 + i * 2048, 0 }, ring[i]);
        try expectEqual(null, try r.take());
    }
}

test "frames that can't be" {
    for ([_]u64{ done | 60, done | end_of_frame, done | end_of_frame | 2049, done | end_of_frame | 1 << 40 | 60, done | end_of_frame | 1 << 47 | 60 }) |bad| {
        var ring: [4]Descriptor align(16) = undefined;
        const r: Receive(4, 2048) = .init(&ring, 0);
        ring[0][1] = bad;
        try std.testing.expectError(error.BadFrame, r.take());
    }
    var ring: [4]Descriptor align(16) = undefined;
    const r: Receive(4, 2048) = .init(&ring, 0);
    // The checksum and the VLAN tag are nothing to us.
    ring[0][1] = 0xffff << 48 | done | end_of_frame | 0xffff << 16 | 2048;
    try expectEqual(2048, (try r.take()).?.len);
}

test "sending, until the ring is full, and around it" {
    var ring: [4]Descriptor align(16) = @splat(.{ 7, ~@as(u64, 0) });
    var r: Transmit(4, 2048) = .init(&ring, 0x20_0000);
    try expectEqual(0, r.reclaim());
    for (0..3) |i| {
        try expectEqual(i, r.free().?);
        r.add(@intCast(60 + i));
        try expectEqual(Descriptor{ 0x20_0000 + i * 2048, 0x0b00_0000 | (60 + i) }, ring[i]);
    }
    try expectEqual(3, r.tail);
    try expectEqual(null, r.free());
    try expectEqual(0, r.reclaim());
    // The second is done before the first: that counts later.
    ring[1][1] |= done;
    try expectEqual(0, r.reclaim());
    ring[0][1] |= done;
    try expectEqual(2, r.reclaim());
    for (0..9) |_| {
        const i = r.free().?;
        r.add(1514);
        try expectEqual(0x20_0000 + @as(u64, i) * 2048, ring[i][0]);
        for (&ring) |*d| d[1] |= done;
        try expect(r.reclaim() != 0);
        try expectEqual(0, r.under_way);
        try expectEqual(r.tail, r.head);
    }
}

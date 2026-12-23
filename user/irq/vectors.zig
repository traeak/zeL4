// SPDX-License-Identifier: BSD-2-Clause
//
// Which interrupt vectors are given out, and the message that raises one.
// Pure: it never talks to the kernel, so it has host tests. Single-threaded.

const std = @import("std");
const Message = @import("pci").Message;

/// Vectors 0 to count - 1. One that was given back is the last to be given
/// out again: an interrupt may still be on its way.
pub fn Vectors(comptime count: u8) type {
    return struct {
        const Self = @This();

        taken: std.StaticBitSet(count) = .empty,
        /// Where the next search starts.
        next: u8 = 0,

        pub fn alloc(v: *Self) ?u8 {
            for (0..count) |k| {
                const i = (@as(usize, v.next) + k) % count;
                if (v.taken.isSet(i)) continue;
                v.taken.set(i);
                v.next = @intCast((i + 1) % count);
                return @intCast(i);
            }
            return null;
        }

        pub fn free(v: *Self, vector: u8) void {
            std.debug.assert(v.taken.isSet(vector));
            v.taken.unset(vector);
        }
    };
}

/// The write that raises a processor's vector (Intel's manual, volume 3,
/// "Message Signalled Interrupts"; AMD's volume 2 has the same): fixed
/// delivery, on an edge, to the local APIC with this ID.
pub fn message(apic: u8, vector: u8) Message {
    return .{ .address = 0xfee0_0000 | @as(u64, apic) << 12, .data = vector };
}

test "vectors: all of them once, then none, and a freed one last" {
    var v: Vectors(108) = .{};
    for (0..108) |i| try std.testing.expectEqual(@as(?u8, @intCast(i)), v.alloc());
    try std.testing.expectEqual(@as(?u8, null), v.alloc());
    v.free(107);
    v.free(5);
    try std.testing.expectEqual(@as(?u8, 5), v.alloc());
    v.free(5);
    try std.testing.expectEqual(@as(?u8, 107), v.alloc());
    try std.testing.expectEqual(@as(?u8, 5), v.alloc());
    try std.testing.expectEqual(@as(?u8, null), v.alloc());
}

test "vectors: messages" {
    try std.testing.expectEqual(Message{ .address = 0xfee0_0000, .data = 0x30 }, message(0, 0x30));
    try std.testing.expectEqual(Message{ .address = 0xfeef_f000, .data = 0x9b }, message(0xff, 0x9b));
}

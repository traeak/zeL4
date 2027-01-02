// SPDX-License-Identifier: BSD-2-Clause
//
// Sectors that can be read, and no others (M22): a whole disk's, or a partition's.
// user/gpt and user/fat read through this, so that what a disk says of itself never
// makes them ask for a sector outside the part they were given.

const std = @import("std");

pub const size = 512;
/// A whole number of these goes into one request, at most so many.
pub const most = 32;

pub const Error = error{
    /// Behind the last one.
    Outside,
    /// The disk could not, or there is none any more.
    ReadFailed,
};

pub const Sectors = struct {
    context: *anyopaque,
    /// Reads so many whole sectors as `into` has room for, `most` of them or fewer, from
    /// the disk's sector `first` on.
    readFn: *const fn (context: *anyopaque, first: u64, into: []u8) error{ReadFailed}!void,
    /// On the disk.
    first: u64 = 0,
    count: u64,

    /// `into` is a whole number of sectors long.
    pub fn read(s: Sectors, number: u64, into: []u8) Error!void {
        const n = into.len / size;
        if (!s.has(number, n)) return error.Outside;
        var done: usize = 0;
        while (done < n) {
            const now: usize = @min(n - done, most);
            try s.readFn(s.context, s.first + number + done, into[done * size ..][0 .. now * size]);
            done += now;
        }
    }

    /// Some of these, as all there is.
    pub fn part(s: Sectors, first: u64, count: u64) error{Outside}!Sectors {
        if (!s.has(first, count)) return error.Outside;
        return .{ .context = s.context, .readFn = s.readFn, .first = s.first + first, .count = count };
    }

    fn has(s: Sectors, first: u64, count: u64) bool {
        return first <= s.count and count <= s.count - first;
    }
};

test "no sector outside, nor by way of an overflow" {
    const Disk = struct {
        last: u64 = 0,
        requests: usize = 0,
        fn read(context: *anyopaque, first: u64, into: []u8) error{ReadFailed}!void {
            const d: *@This() = @ptrCast(@alignCast(context));
            d.requests += 1;
            d.last = first + into.len / size - 1;
            if (most * size < into.len) return error.ReadFailed;
        }
    };
    var disk: Disk = .{};
    var room: [33 * size]u8 = undefined;
    const all: Sectors = .{ .context = &disk, .readFn = Disk.read, .count = 100 };
    const some = try all.part(50, 40);
    try some.read(7, &room);
    try std.testing.expectEqual(@as(u64, 89), disk.last);
    try std.testing.expectEqual(@as(usize, 2), disk.requests);
    try std.testing.expectError(error.Outside, some.read(8, &room));
    try std.testing.expectError(error.Outside, some.read(std.math.maxInt(u64), room[0..size]));
    try std.testing.expectError(error.Outside, all.part(50, 51));
    try std.testing.expectError(error.Outside, all.part(1, std.math.maxInt(u64)));
    try std.testing.expectError(error.Outside, some.part(0, 41));
    try std.testing.expectEqual(@as(usize, 2), disk.requests);
}

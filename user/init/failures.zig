// SPDX-License-Identifier: BSD-2-Clause
//
// When to give a service up (M21 step 4): after three failures within a minute.
// Pure: the time is given, so it has host tests.

const std = @import("std");

pub const most = 3;
/// In microseconds.
pub const within = 60_000_000;

pub const Failures = struct {
    /// The last ones, the oldest first.
    at: [most - 1]?u64 = @splat(null),
    count: usize = 0,

    /// One more, at that time. Whether that is enough.
    pub fn add(f: *Failures, now: u64) bool {
        f.count += 1;
        const first = f.at[0];
        std.mem.copyForwards(?u64, f.at[0 .. most - 2], f.at[1..]);
        f.at[most - 2] = now;
        return if (first) |x| now -| x < within else false;
    }
};

const testing = std.testing;

test "three within a minute" {
    var f: Failures = .{};
    try testing.expect(!f.add(5));
    try testing.expect(!f.add(5));
    try testing.expect(f.add(5));
    try testing.expectEqual(3, f.count);
}

test "a minute is over" {
    var f: Failures = .{};
    try testing.expect(!f.add(1000));
    try testing.expect(!f.add(1000 + within / 2));
    // The first does not count any more, and the other two do.
    try testing.expect(!f.add(1000 + within));
    try testing.expect(f.add(1000 + within + within / 2 - 1));
    var g: Failures = .{};
    _ = g.add(1000);
    _ = g.add(2000);
    try testing.expect(g.add(1000 + within - 1));
}

test "now and then, for ever" {
    var f: Failures = .{};
    for (0..1000) |i| try testing.expect(!f.add(i * within / 2));
}

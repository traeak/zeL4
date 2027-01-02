// SPDX-License-Identifier: BSD-2-Clause
//
// Who wants to be woken when, and the PIT's counts (M21 step 3). Pure: the time is
// given, in ticks of the time stamp counter, so it has host tests.

const std = @import("std");

/// How many can wait at a time. Each client has one alarm.
pub const most = 24;

pub const Alarms = struct {
    at: [most]?u64 = @splat(null),

    /// In place of the one it had.
    pub fn set(a: *Alarms, client: usize, at: u64) void {
        a.at[client] = at;
    }

    /// Whether it had one.
    pub fn cancel(a: *Alarms, client: usize) bool {
        defer a.at[client] = null;
        return a.at[client] != null;
    }

    /// The first one: whose, and when. Of two at the same time, the one with the
    /// lower number.
    pub fn first(a: *const Alarms) ?struct { usize, u64 } {
        var found: ?struct { usize, u64 } = null;
        for (a.at, 0..) |x, i| if (x) |at| if (found == null or at < found.?[1]) {
            found = .{ i, at };
        };
        return found;
    }

    /// Whose time has come, the longest due first. It has none any more.
    pub fn due(a: *Alarms, now: u64) ?usize {
        const client, const at = a.first() orelse return null;
        if (now < at) return null;
        a.at[client] = null;
        return client;
    }

    pub fn waiting(a: *const Alarms) usize {
        var n: usize = 0;
        for (a.at) |x| n += @intFromBool(x != null);
        return n;
    }
};

/// Ticks of the time stamp counter, and microseconds.
pub const Rate = struct {
    /// Ticks in a millisecond.
    ticks: u64,

    /// Whole ones: never more than have passed.
    pub fn micros(r: Rate, n: u64) u64 {
        return n / r.ticks *| 1000 +| n % r.ticks * 1000 / r.ticks;
    }

    /// Not fewer than it takes, however many were asked for.
    pub fn ticksIn(r: Rate, us: u64) u64 {
        return us / 1000 *| r.ticks +| (us % 1000 * r.ticks + 999) / 1000;
    }
};

pub const pit_hz = 1_193_182;

/// What to load the PIT with so that it interrupts after so many microseconds, or
/// as late as it can, some 55 ms. It may be a little early; who looks at the time
/// then loads it again.
pub fn count(us: u64) u16 {
    const longest = 0xffff;
    if (longest * 1_000_000 / pit_hz <= us) return longest;
    return @intCast(us * pit_hz / 1_000_000 + 1);
}

const testing = std.testing;

test "in the order of their times" {
    var a: Alarms = .{};
    try testing.expectEqual(null, a.first());
    try testing.expectEqual(null, a.due(std.math.maxInt(u64)));
    a.set(3, 50);
    a.set(0, 70);
    a.set(15, 20);
    a.set(7, 50);
    try testing.expectEqual(4, a.waiting());
    // Not before it is time, and then at once.
    try testing.expectEqual(null, a.due(19));
    try testing.expectEqual(15, a.due(20).?);
    try testing.expectEqual(null, a.due(49));
    // All that are due, when nobody looked for long.
    try testing.expectEqual(3, a.due(1000).?);
    try testing.expectEqual(7, a.due(1000).?);
    try testing.expectEqual(0, a.due(1000).?);
    try testing.expectEqual(null, a.due(1000));
    try testing.expectEqual(0, a.waiting());
}

test "giving up, and another time" {
    var a: Alarms = .{};
    a.set(1, 10);
    a.set(2, 20);
    try testing.expect(a.cancel(1));
    try testing.expect(!a.cancel(1));
    a.set(2, 30);
    try testing.expectEqual(null, a.due(29));
    try testing.expectEqual(2, a.due(30).?);
    // Never, and what has long passed.
    a.set(4, std.math.maxInt(u64));
    a.set(5, 0);
    try testing.expectEqual(5, a.due(31).?);
    try testing.expectEqual(null, a.due(std.math.maxInt(u64) - 1));
}

test "as a list that is sorted each time" {
    var random: std.Random.DefaultPrng = .init(1);
    const r = random.random();
    var a: Alarms = .{};
    var other: [most]?u64 = @splat(null);
    var now: u64 = 0;
    for (0..20_000) |_| {
        const who = r.uintLessThan(usize, most);
        switch (r.uintLessThan(u8, 3)) {
            0 => {
                other[who] = now + r.uintLessThan(u64, 40);
                a.set(who, other[who].?);
            },
            1 => {
                try testing.expectEqual(other[who] != null, a.cancel(who));
                other[who] = null;
            },
            else => {
                now += r.uintLessThan(u64, 10);
                var before: u64 = 0;
                while (a.due(now)) |x| {
                    const at = other[x].?;
                    try testing.expect(at <= now and before <= at);
                    before = at;
                    other[x] = null;
                }
                for (other) |x| if (x) |at| try testing.expect(now < at);
            },
        }
    }
}

test "never too early" {
    for ([_]u64{ 1, 999, 1000, 2_999_997, 3_593_000, 5_800_001 }) |ticks| {
        const r: Rate = .{ .ticks = ticks };
        for ([_]u64{ 0, 1, 7, 999, 1000, 1001, 54_925, 1_000_000, 86_400_000_000 }) |us| {
            const n = r.ticksIn(us);
            // So many have passed then, and with one tick fewer they have not.
            try testing.expect(us <= r.micros(n));
            if (n != 0) try testing.expect(r.micros(n - 1) < us);
        }
        try testing.expectEqual(0, r.micros(0));
        // What nobody lives to see is no smaller number.
        try testing.expect(r.ticksIn(1 << 62) <= r.ticksIn(std.math.maxInt(u64)));
        try testing.expect(1 << 62 <= r.ticksIn(std.math.maxInt(u64)) or ticks < 1000);
    }
}

test "the PIT's counts" {
    try testing.expectEqual(1, count(0));
    try testing.expectEqual(2, count(1));
    try testing.expectEqual(1194, count(1000));
    try testing.expectEqual(0xffff, count(54_925));
    try testing.expectEqual(0xffff, count(std.math.maxInt(u64)));
    for (1..54_925) |us| {
        try testing.expect(count(us - 1) <= count(us));
        // Within a microsecond of it.
        const n: u64 = count(us);
        try testing.expect(us <= n * 1_000_000 / pit_hz + 1 and n * 1_000_000 / pit_hz <= us + 1);
    }
}

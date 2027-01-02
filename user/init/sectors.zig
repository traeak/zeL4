// SPDX-License-Identifier: BSD-2-Clause
//
// Two processes that user/init starts for a disk (M21 step 5). One reads it without a
// pause, and compares; the other has the disk's driver crash and hang meanwhile. The
// first notices only that another driver counts its requests from the start again.

const sel4 = @import("sel4");
const rt = @import("rt");
const disk = @import("disk");
const Time = @import("time").Time;
const pattern = @import("pattern");
const slots = @import("slots.zig");
const breaking = @import("break.zig");
const caps = sel4.caps;
const Word = caps.Word;
const print = rt.print;

pub const rt_process = true;
pub const panic = rt.panic;

comptime {
    _ = rt;
}

const time: Time = .{ .ep = .from(slots.time) };
const woken: caps.Notification = .from(slots.woken);
const client: disk.Client = .{ .ep = .from(slots.disks), .data = disk.msgs.data };

/// Sectors at a time, and how many: one behind them can't be read on some disks.
const each = disk.msgs.data_len / pattern.sector;
const some = pattern.unreadable / each * each;
/// So many microseconds in which no other driver comes are too many.
const patience = 120_000_000;

var failures: u64 = 0;

fn fail(comptime fmt: []const u8, args: anytype) void {
    print("  FAIL: " ++ fmt ++ "\n", args);
    failures += 1;
}

/// Read until so many other drivers have come, and then all of it once more. Then leave
/// the disk alone for a while, or not.
fn reader(others: usize, idles: bool) !void {
    const end = try time.now() + patience;
    var seen: usize = 0;
    var before: u64 = 0;
    var wrong: usize = 0;
    var passes: usize = 0;
    while (seen < others or passes < 2) {
        // The last pass begins when all have come.
        if (seen < others) passes = 0;
        if (end < try time.now()) return fail("other drivers: {d}", .{seen});
        var first: u64 = 0;
        while (first < some) : (first += each) {
            @memset(client.buffer(), 0);
            const a = client.ask(.read, first, each, 0);
            if (a.transfers < before) seen += 1;
            before = a.transfers;
            if (a.status != .ok) return fail("sector {d}: {d}", .{ first, @backingInt(a.status) });
            wrong += @intFromBool(!pattern.holds(client.buffer(), first));
        }
        passes += 1;
    }
    print("read on and on, with other drivers: {d}; wrong: {d}\n", .{ seen, wrong });
    if (wrong != 0) fail("they should all be right", .{});
    if (!idles) return;
    // For longer than a driver may leave it open whether it is well (main.zig). It has
    // nothing to do, and has to say so: else another one comes, and counts anew.
    try sleep(7_000_000);
    const a = client.ask(.read, 0, 1, 0);
    print("after a pause it is still the same: {s}\n", .{if (a.status == .ok and a.transfers == before + 1) "yes" else "no"});
    if (a.status != .ok or a.transfers != before + 1) fail("{d} transfers, and {d} before", .{ a.transfers, before });
}

fn sleep(us: u64) !void {
    const end = try time.now() + us;
    while (try time.now() < end) {
        try time.wakeAt(end);
        _ = woken.wait();
    }
}

fn breaker(how: Word) !void {
    for ([_]Word{ slots.how_crash, slots.how_hang }) |h| {
        if (how & h == 0) continue;
        // The reader has to have asked this one often enough to notice the next.
        const end = try time.now() + patience;
        while (true) {
            const a = client.ask(.size, 0, 0, 0);
            if (a.status != .ok) return fail("its size: {d}", .{@backingInt(a.status)});
            if (50 <= a.transfers) break;
            if (end < try time.now()) return fail("nobody reads", .{});
            try sleep(5_000);
        }
        const thread = slots.threads + slots.thread_only;
        if (h == slots.how_crash) {
            print("now the disk's driver crashes\n", .{});
            try breaking.crash(thread);
        } else {
            print("now the disk's driver hangs\n", .{});
            try breaking.hang(thread);
        }
        // The next one answers this.
        const a = client.ask(.size, 0, 0, 0);
        if (a.status != .ok or a.capacity != pattern.sectors) fail("its size: {d}", .{a.capacity});
    }
}

/// The argument: which one, and behind that what becomes of the driver (slots.zig).
pub fn main(arg: Word) void {
    rt.sayTo(rt.process.slot_parent);
    const how = arg >> 4 & 0xf;
    (if (arg & 0xf == 0) reader(@popCount(how), how & slots.how_hang == 0) else breaker(how)) catch |e| fail("error.{s}", .{@errorName(e)});
    rt.exit(failures);
}

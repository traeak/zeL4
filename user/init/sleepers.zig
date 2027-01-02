// SPDX-License-Identifier: BSD-2-Clause
//
// Programs that user/init starts together (M21 step 3), to see the time service at
// work: four that sleep until different times, and one of the least priority, which
// runs only when nobody else wants to. Nothing printed says how long anything took.
//
// The one that wakes first has the highest priority of the four. So they also say so
// in that order when all had to wait for the host.

const sel4 = @import("sel4");
const rt = @import("rt");
const Time = @import("time").Time;
const slots = @import("slots.zig");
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

const names = [_][]const u8{ "second", "fourth", "first", "third" };
/// After the time in the argument, in microseconds.
const after = [names.len]u64{ 40_000, 80_000, 20_000, 60_000 };
/// The one with the least priority.
const spare = names.len;

fn rdtsc() u64 {
    var hi: u32 = undefined;
    const lo = asm volatile ("rdtsc"
        : [lo] "={eax}" (-> u32),
          [hi] "={edx}" (hi),
    );
    return @as(u64, hi) << 32 | lo;
}

fn spin(us: u64) !void {
    const end = try time.now() + us;
    while (try time.now() < end) {}
}

var failures: u64 = 0;

fn fail(comptime what: []const u8) void {
    print("  FAIL: " ++ what ++ "\n", .{});
    failures += 1;
}

/// Sleep until then. By our own clock too that is not too early: the time service does
/// not fail while these run, or they would have to set their alarms again.
fn sleepUntil(at: u64) !void {
    const ticks = try time.ticks();
    // Ours first: held up between the two, we would seem to have slept too short.
    const from = rdtsc();
    const before = try time.now();
    try time.wakeAt(at);
    _ = woken.wait();
    const passed = rdtsc() - from;
    // Our first look at the clock was after the service's.
    if (passed / ticks + 1 < (at -| before) / 1000) fail("too early, by our clock");
    if (try time.now() < at) fail("too early");
}

fn sleeper(which: usize, base: u64) !void {
    const at = base + after[which];
    // It is before that, or there is nothing to see.
    try sleepUntil(at);
    print("{s} to wake\n", .{names[which]});
    switch (which) {
        0 => {
            // For longer than there is time, and not after all.
            try time.wakeIn(~@as(u64, 0));
            if (!try time.cancel()) fail("it had no alarm");
            if (try time.cancel()) fail("it had another alarm");
            const beyond: Time = .{ .ep = .from(slots.beyond) };
            if (beyond.wakeIn(1)) |_| fail("there was room") else |_| {}
        },
        1 => {
            // Given up in time; when the host was busy it may have been late for that.
            while (true) {
                try time.wakeIn(30_000);
                if (try time.cancel()) break;
                _ = woken.wait();
            }
            try spin(60_000);
            if (woken.poll() != 0) fail("woken all the same");
            print("one that gave up was not woken, and one too many was refused\n", .{});
        },
        3 => {
            // Short ones, one after the other: none gets lost.
            for (0..300) |i| {
                try time.wakeIn(i % 7 * 50);
                _ = woken.wait();
            }
        },
        else => {
            // It ends with one set, for a time at which all others sleep. Nobody is
            // to be woken then: the kernel would say that there is nobody.
            try time.wakeIn(8_000);
        },
    }
}

/// It runs: so nobody else does.
fn least() !void {
    print("all others sleep: the one with the least priority runs\n", .{});
    while ((try time.count()).waiting != 0) {}
    // One may still come of an alarm that was given up, the PIT being loaded.
    try spin(60_000);
    const before = (try time.count()).interrupts;
    try spin(150_000);
    const n = (try time.count()).interrupts - before;
    print("interrupts while nobody waits: {d}\n", .{n});
    if (n != 0) fail("there should be none");
    // And they come again.
    try sleepUntil(try time.now() + 120_000);
    if (try time.now() < 120_000 or (try time.count()).interrupts == before) fail("none came");
}

/// The argument: which one, and behind another four bits what the others' times count from.
pub fn main(arg: Word) void {
    rt.sayTo(rt.process.slot_parent);
    const which = arg & 0xf;
    (if (which == spare) least() else sleeper(which, arg >> 8)) catch fail("it was refused");
    rt.exit(failures);
}

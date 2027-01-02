// SPDX-License-Identifier: BSD-2-Clause
//
// A client of the services that fail (trial.zig; M21 step 4), which notices nothing but
// that one of them is not there any more. Then it has the time service crash, while it
// sleeps.

const sel4 = @import("sel4");
const rt = @import("rt");
const Time = @import("time").Time;
const slots = @import("slots.zig");
const crash = @import("break.zig").crash;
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
var failures: u64 = 0;

fn ask(which: usize, n: u64, there: bool) void {
    caps.setMR(0, n);
    const m = caps.Endpoint.from(slots.trials + which).call(caps.message(0, 1, 0));
    const gone = m.get_label() == rt.process.gone_label;
    const right = if (there) m.get_label() == 0 and m.get_length() == 1 and caps.getMR(0) == n + 1 else gone;
    print("trial {d}, asked: {s}\n", .{ which, if (gone) "there is none" else if (right) "the right answer" else "something else" });
    if (!right) {
        print("  FAIL: that is wrong\n", .{});
        failures += 1;
    }
}

fn overTime() !void {
    const before = try time.now();
    const end = before + 300_000;
    try time.wakeAt(end);
    print("now the time service crashes\n", .{});
    try crash(slots.threads + slots.thread_time);
    const after = try time.now();
    // It does not begin anew.
    if (after < before or before + 30_000_000 < after) {
        print("  FAIL: it was {d}, and is {d}\n", .{ before, after });
        failures += 1;
    } else print("the time goes on\n", .{});
    // The alarm is lost with it. We are signalled for that, and set it again.
    while (true) {
        _ = woken.wait();
        if (end <= try time.now()) break;
        try time.wakeAt(end);
    }
    print("and wakes who slept\n", .{});
}

pub fn main(_: Word) void {
    rt.sayTo(rt.process.slot_parent);
    ask(0, 41, true);
    ask(1, 7, true);
    ask(1, 8, true);
    ask(2, 1, true);
    ask(2, 2, false);
    ask(2, 3, false);
    ask(3, 4, false);
    overTime() catch |e| {
        print("  FAIL: error.{s}\n", .{@errorName(e)});
        failures += 1;
    };
    rt.exit(failures);
}

// SPDX-License-Identifier: BSD-2-Clause
//
// It has user/init know that time passes (M21 step 4). That one can't ask the time
// service itself: if the service crashed meanwhile, it would wait there for an answer,
// and not hear of the crash.

const sel4 = @import("sel4");
const rt = @import("rt");
const Time = @import("time").Time;
const slots = @import("slots.zig");
const caps = sel4.caps;
const Word = caps.Word;

pub const rt_process = true;
pub const panic = rt.panic;

comptime {
    _ = rt;
}

const parent: caps.Endpoint = .from(rt.process.slot_parent);
const woken: caps.Notification = .from(slots.woken);
const time: Time = .{ .ep = .from(slots.time) };

fn sleep(us: u64) !void {
    const end = try time.now() +| us;
    while (try time.now() < end) {
        try time.wakeAt(end);
        _ = woken.wait();
    }
}

pub fn main(_: Word) void {
    parent.send(caps.message(rt.process.ready_label, 0, 0));
    while (true) {
        _ = parent.call(caps.message(slots.label_tick, 0, 0));
        const us = caps.getMR(0);
        if (us == 0) {
            _ = woken.wait();
        } else sleep(us) catch {
            // There is no time service any more: nothing is watched from here on.
            while (true) _ = woken.wait();
        };
    }
}

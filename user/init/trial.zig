// SPDX-License-Identifier: BSD-2-Clause
//
// Services that fail, each in its own way, to see what becomes of them and of their
// clients (M21 step 4). They have no device. A call has one word, and the answer is the
// number after that.

const sel4 = @import("sel4");
const rt = @import("rt");
const slots = @import("slots.zig");
const caps = sel4.caps;
const Word = caps.Word;

pub const rt_process = true;
pub const panic = rt.panic;

comptime {
    _ = rt;
}

const parent: caps.Endpoint = .from(rt.process.slot_parent);
const door: caps.Endpoint = .from(slots.door);

fn crash() noreturn {
    while (true) @as(*volatile u8, @ptrFromInt(64)).* = 1;
}

/// As a bug would: it runs, and hears nobody.
fn hang() noreturn {
    while (true) asm volatile ("pause");
}

/// The argument: which one, and behind that how many of it there were before.
pub fn main(arg: Word) void {
    const before = arg >> 8;
    const which = arg & 0xff;
    switch (which) {
        0 => switch (before) {
            0 => crash(),
            1 => hang(),
            else => {},
        },
        3 => crash(),
        else => {},
    }
    parent.send(caps.message(rt.process.ready_label, 0, 0));
    var calls: usize = 0;
    while (true) {
        const m = door.recv();
        // A signal changes the badge only.
        if (m.badge == slots.badge_asked) {
            parent.send(caps.message(rt.process.alive_label, 0, 0));
            continue;
        }
        const n = caps.getMR(0);
        calls += 1;
        // With a call that has no answer yet.
        if (which == 1 and before == 0) hang();
        if (which == 2 and before != 1) crash();
        if (which == 2 and calls == 2) return;
        caps.setMR(0, n + 1);
        caps.reply(caps.message(0, 1, 0));
        // And while nobody asks.
        if (which == 1 and before == 1) crash();
    }
}

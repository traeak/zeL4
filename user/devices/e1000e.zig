// SPDX-License-Identifier: BSD-2-Clause
//
// A child of user/devices (M12 step 3): a process that has the registers of
// QEMU's `e1000e` and a notification it can wait on, and sleeps until the
// device interrupts. The interrupts are its parent's: which vector they are,
// the handler, and the MSI-X table that says what the device writes, and
// where. It then leaves the device interrupting, for its parent to stop (M12
// step 4), and tries to write to that table, a fault its parent gets.

const sel4 = @import("sel4");
const rt = @import("rt");
const caps = sel4.caps;
const Word = caps.Word;
const msgs = @import("e1000e_protocol.zig");
const regs = @import("e1000e_registers.zig");

pub const rt_process = true;
pub const panic = rt.panic;

comptime {
    _ = rt;
    if (msgs.slot_interrupt < rt.process.first_free) @compileError("the slot is taken");
}

const parent: caps.Endpoint = .from(rt.process.slot_parent);
const interrupt: caps.Notification = .from(msgs.slot_interrupt);

fn call(label: Word, words: []const Word) void {
    for (words, 0..) |w, i| caps.setMR(i, w);
    _ = parent.call(caps.message(label, words.len, 0));
}

fn reg(offset: usize) *volatile u32 {
    return regs.reg(msgs.registers, offset);
}

/// Sleep until the device says this is a cause.
fn sleep(cause: u32) void {
    var badges: Word = 0;
    var seen: u32 = 0;
    // An interrupt is a hint: only the device knows.
    while (seen & cause == 0) {
        badges |= interrupt.wait();
        seen |= reg(regs.causes).*;
    }
    call(msgs.label_interrupted, &.{ badges, seen & (regs.receive | regs.transmit) });
    // The device may have repeated it before it was asked.
    _ = interrupt.poll();
}

pub fn main(_: Word) void {
    const before = interrupt.poll();
    regs.reset(msgs.registers);
    call(msgs.label_quiet, &.{before});

    reg(regs.vectors).* = regs.receive_by_0_transmit_by_4;
    reg(regs.enable).* = regs.receive | regs.transmit;
    for ([_]u32{ regs.receive, regs.transmit, regs.receive }) |cause| {
        reg(regs.raise).* = cause;
        sleep(cause);
    }
    call(msgs.label_leaving, &.{});
    reg(regs.raise).* = regs.receive | regs.transmit;

    // Its parent maps a page there, and it goes on, to its end.
    @as(*volatile u32, @ptrFromInt(msgs.table)).* = 0;
}

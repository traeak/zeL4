// SPDX-License-Identifier: GPL-2.0-only
//
// Ported from seL4 src/object/interrupt.c:
//   Copyright 2014, General Dynamics C4 Systems
//
// M2 scope: the timer interrupt only. The IRQ state table, IRQ handler caps
// and notification delivery come with M3/M4; until then every IRQ other than
// the timer is treated as reserved.

const io = @import("../machine/io.zig");
const hw = @import("../plat/pc99/hardware.zig");
const irq = @import("../plat/pc99/interrupt.zig");
const kernel_stack = @import("../machine/stack.zig");

/// Timer ticks seen so far (M2 bring-up instrumentation).
pub var m2_ticks: u64 = 0;
const m2_report_ticks = 100;

/// M2 stand-in for timerTick(): the scheduler arrives in M3.
fn timerTick() void {
    m2_ticks += 1;
    if (m2_ticks == m2_report_ticks) {
        io.printf("zeL4: {d} timer ticks in the idle thread\n", .{m2_ticks});
        io.printf("zeL4: kernel stack high water: {d} of {d} bytes\n", .{ kernel_stack.highWater(), kernel_stack.size });
        io.printf("ZEL4-M2-IDLE-OK\n", .{});
    }
}

pub fn handleInterrupt(i: irq.irq_t) void {
    if (i > hw.maxIRQ) {
        io.printf("Received IRQ {d}, which is above the platforms maxIRQ of {d}\n", .{ i, hw.maxIRQ });
        irq.ackInterrupt(i);
        return;
    }
    if (i == hw.irq_timer) {
        timerTick();
        // resetTimer(): nothing to do for the periodic APIC timer.
    } else {
        irq.handleReservedIRQ(i);
    }
    irq.ackInterrupt(i);
}

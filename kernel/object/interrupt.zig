// SPDX-License-Identifier: GPL-2.0-only
//
// Ported from seL4 src/object/interrupt.c and
// src/arch/x86/object/interrupt.c (Arch_irqStateInit):
//   Copyright 2014, General Dynamics C4 Systems
//
// M3 scope: the IRQ state table and interrupt handling. IRQ control and
// handler invocations, and signal delivery, come with M4.

const config = @import("config");
const s = @import("structures");
const io = @import("../machine/io.zig");
const hw = @import("../plat/pc99/hardware.zig");
const irq = @import("../plat/pc99/interrupt.zig");
const st = @import("structures.zig");
const ks = @import("../model/statedata.zig");
const sd = @import("../arch/x86/model/statedata.zig");
const thread = @import("../kernel/thread.zig");

/// zeL4 debug statistic: timer ticks taken while a thread other than the
/// idle thread was running. halt() reports it, after upstream's output.
pub var zel4_user_timer_ticks: u64 = 0;

pub fn setIRQState(irqState: st.irq_state_t, i: irq.irq_t) void {
    ks.intStateIRQTable[i] = irqState;
    irq.maskInterrupt(irqState == st.IRQInactive, i);
}

pub fn Arch_irqStateInit() void {
    var i: usize = 0;
    while (i <= hw.maxIRQ) : (i += 1) {
        if (i == hw.irq_timer or (config.iommu and i == hw.irq_iommu)) {
            sd.x86KSIRQState[i] = s.x86_irq_state_t.irq_reserved_new();
        } else {
            sd.x86KSIRQState[i] = s.x86_irq_state_t.irq_free_new();
        }
    }
}

pub fn handleInterrupt(i: irq.irq_t) void {
    if (i > hw.maxIRQ) {
        // Out of range: handle it like an inactive interrupt (mask and ack).
        io.printf("Received IRQ {d}, which is above the platforms maxIRQ of {d}\n", .{ i, hw.maxIRQ });
        irq.maskInterrupt(true, i);
        irq.ackInterrupt(i);
        return;
    }
    switch (ks.intStateIRQTable[i]) {
        st.IRQSignal => @panic("IRQ signal delivery is not ported yet (M4)"),
        st.IRQTimer => {
            if (config.debug_build and ks.ksCurThread != ks.ksIdleThread) zel4_user_timer_ticks += 1;
            thread.timerTick();
            // resetTimer(): nothing to do for the periodic APIC timer.
        },
        st.IRQReserved => irq.handleReservedIRQ(i),
        st.IRQInactive => {
            // Shouldn't happen unless the hardware or platform code is
            // broken; masking it again should make it go away.
            irq.maskInterrupt(true, i);
            if (config.irq_reporting) io.printf("Received disabled IRQ: {d}\n", .{i});
        },
        else => @panic("Invalid IRQ state"),
    }
    // Every interrupt is acked, even an inactive one.
    irq.ackInterrupt(i);
}

// SPDX-License-Identifier: GPL-2.0-only
//
// Ported from seL4 include/plat/pc99/plat/machine/interrupt.h:
//   Copyright 2014, General Dynamics C4 Systems

const std = @import("std");
const config = @import("config");
const t = @import("../../types.zig");
const io = @import("../../machine/io.zig");
const hw = @import("hardware.zig");
const sd = @import("../../arch/x86/model/statedata.zig");
const apic = @import("../../arch/x86/kernel/apic.zig");

comptime {
    if (!config.irq_ioapic) @compileError("only IOAPIC interrupt delivery is ported");
}

pub const irq_t = t.word_t;

/// Briefly enable interrupts so one pending interrupt can be taken; the
/// nested-interrupt path records it in x86KSPendingInterrupt.
pub fn receivePendingIRQ() void {
    std.debug.assert(sd.x86KSPendingInterrupt == hw.int_invalid);
    asm volatile (
        \\sti
        \\nop
        \\cli
        ::: .{ .memory = true });
}

pub fn servicePendingIRQ() i64 {
    std.debug.assert(sd.x86KScurInterrupt == hw.int_invalid);
    std.debug.assert(sd.x86KSPendingInterrupt != hw.int_invalid);
    const ret = sd.x86KSPendingInterrupt;
    sd.x86KSPendingInterrupt = hw.int_invalid;
    return ret;
}

/// The IRQ currently being handled, or irqInvalid.
pub fn getActiveIRQ() irq_t {
    if (sd.x86KScurInterrupt == hw.int_invalid) {
        // Polling for an interrupt: take a pending one if there is one.
        if (sd.x86KSPendingInterrupt == hw.int_invalid) {
            receivePendingIRQ();
            if (sd.x86KSPendingInterrupt == hw.int_invalid) return hw.irqInvalid;
        }
        sd.x86KScurInterrupt = servicePendingIRQ();
    }
    return @intCast(sd.x86KScurInterrupt - hw.IRQ_INT_OFFSET);
}

pub fn isIRQPending() bool {
    return apic.apic_is_interrupt_pending();
}

pub fn ackInterrupt(irq: irq_t) void {
    _ = irq; // PIC acknowledgement is only needed with CONFIG_IRQ_PIC
    apic.apic_ack_active_interrupt();
    sd.x86KScurInterrupt = hw.int_invalid;
}

pub fn handleSpuriousIRQ() void {}

pub fn handleReservedIRQ(irq: irq_t) void {
    if (config.irq_reporting) io.printf("Received unhandled reserved IRQ: {d}\n", .{irq});
}

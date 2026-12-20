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
const ioapic = @import("ioapic.zig");
const vtd = @import("intel-vtd.zig");
const amdvi = @import("amd-vi.zig");
const s = @import("structures");

comptime {
    if (!config.irq_ioapic) @compileError("only IOAPIC interrupt delivery is ported");
}

pub const irq_t = t.word_t;

/// Briefly enable interrupts so one pending interrupt can be taken; the
/// nested-interrupt path records it in x86KSPendingInterrupt.
pub fn receivePendingIRQ() void {
    std.debug.assert(sd.ARCH_NODE_STATE().x86KSPendingInterrupt == hw.int_invalid);
    asm volatile (
        \\sti
        \\nop
        \\cli
        ::: .{ .memory = true });
}

pub fn servicePendingIRQ() i64 {
    std.debug.assert(sd.ARCH_NODE_STATE().x86KScurInterrupt == hw.int_invalid);
    std.debug.assert(sd.ARCH_NODE_STATE().x86KSPendingInterrupt != hw.int_invalid);
    const ret = sd.ARCH_NODE_STATE().x86KSPendingInterrupt;
    sd.ARCH_NODE_STATE().x86KSPendingInterrupt = hw.int_invalid;
    return ret;
}

/// The IRQ currently being handled, or irqInvalid.
pub fn getActiveIRQ() irq_t {
    if (sd.ARCH_NODE_STATE().x86KScurInterrupt == hw.int_invalid) {
        // Polling for an interrupt: take a pending one if there is one.
        if (sd.ARCH_NODE_STATE().x86KSPendingInterrupt == hw.int_invalid) {
            receivePendingIRQ();
            if (sd.ARCH_NODE_STATE().x86KSPendingInterrupt == hw.int_invalid) return hw.irqInvalid;
        }
        sd.ARCH_NODE_STATE().x86KScurInterrupt = servicePendingIRQ();
    }
    return @intCast(sd.ARCH_NODE_STATE().x86KScurInterrupt - hw.IRQ_INT_OFFSET);
}

pub fn isIRQPending() bool {
    return apic.apic_is_interrupt_pending();
}

pub fn ackInterrupt(irq: irq_t) void {
    _ = irq; // PIC acknowledgement is only needed with CONFIG_IRQ_PIC
    apic.apic_ack_active_interrupt();
    sd.ARCH_NODE_STATE().x86KScurInterrupt = hw.int_invalid;
}

pub fn handleSpuriousIRQ() void {}

pub fn updateIRQState(irq: irq_t, state: s.x86_irq_state_t) void {
    std.debug.assert(irq <= hw.maxIRQ);
    sd.x86KSIRQState[irq] = state;
}

pub fn maskInterrupt(disable: bool, irq: irq_t) void {
    if (hw.irq_isa_min <= irq and irq <= hw.irq_isa_max) {
        // Only CONFIG_IRQ_IOAPIC is ported: interrupts in the PIC range should
        // not arrive, but soldier on.
    } else if (hw.irq_user_min <= irq and irq <= hw.irq_user_max) {
        var state = sd.x86KSIRQState[irq];
        switch (state.get_irqType()) {
            .irq_ioapic => {
                const ioapic_id: u32 = @intCast(state.irq_ioapic_get_id());
                const pin: u32 = @intCast(state.irq_ioapic_get_pin());
                ioapic.ioapic_mask(disable, ioapic_id, pin);
                state = state.irq_ioapic_set_masked(@intFromBool(disable));
                updateIRQState(irq, state);
            },
            // MSI interrupts can not be disabled.
            .irq_msi => {},
            // A user may have ripped out a vector before the interrupt
            // reached the kernel: silently ignore.
            .irq_free => {},
            else => {},
        }
    } else {
        // Masking some other kind of interrupt source: shouldn't happen,
        // but soldier on.
    }
}

pub fn handleReservedIRQ(irq: irq_t) void {
    if (config.iommu and irq == hw.irq_iommu) {
        if (sd.x86KSamdVi) amdvi.amdvi_handle_fault() else vtd.vtd_handle_fault();
        return;
    }

    if (config.irq_reporting) io.printf("Received unhandled reserved IRQ: {d}\n", .{irq});
}

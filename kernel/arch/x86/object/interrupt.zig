// SPDX-License-Identifier: GPL-2.0-only
//
// Ported from seL4 src/arch/x86/object/interrupt.c (Arch_irqStateInit is in
// kernel/object/interrupt.zig, where the boot code already uses it) and
// include/plat/pc99/plat/machine/pci.h (the PCI limits):
//   Copyright 2014, General Dynamics C4 Systems

const std = @import("std");
const config = @import("config");
const s = @import("structures");
const api = @import("api");
const t = @import("../../../types.zig");
const f = @import("../../../api/failures.zig");
const io = @import("../../../machine/io.zig");
const hw = @import("../../../plat/pc99/hardware.zig");
const irq = @import("../../../plat/pc99/interrupt.zig");
const ioapic_m = @import("../../../plat/pc99/ioapic.zig");
const st = @import("../../../object/structures.zig");
const ks = @import("../../../model/statedata.zig");
const thread = @import("../../../kernel/thread.zig");
const cspace = @import("../../../kernel/cspace.zig");
const syscall = @import("../../../api/syscall.zig");
const cnode = @import("../../../object/cnode.zig");
const tcbo = @import("../../../object/tcb.zig");
const interrupt = @import("../../../object/interrupt.zig");

comptime {
    // With CONFIG_IRQ_PIC, Arch_checkIRQ accepts the ISA IRQs; only the
    // IOAPIC configuration is ported.
    if (!config.irq_ioapic) @compileError("only IOAPIC interrupt delivery is ported");
}

const irq_t = irq.irq_t;
const cte_t = st.cte_t;

pub const PCI_BUS_MAX = 255;
pub const PCI_DEV_MAX = 31;
pub const PCI_FUNC_MAX = 7;

/// For x86, IRQIssueIRQHandler is only allowed to issue a handler for IRQs
/// 0-15, the ISA IRQs, and only with the legacy PIC. Use
/// getIRQHandlerIOAPIC and getIRQHandlerMSI for the IRQs 16 <= irq.
pub fn Arch_checkIRQ(irq_w: t.word_t) f.exception_t {
    _ = irq_w;
    // (CONFIG_IRQ_PIC is off, CONFIG_IRQ_IOAPIC is on.)
    io.userError(@src(), "IRQControl: Illegal operation", .{});
    f.current_syscall_error.type = f.seL4_IllegalOperation;
    return .EXCEPTION_SYSCALL_ERROR;
}

fn Arch_invokeIRQControl(irq_v: irq_t, handlerSlot: *cte_t, controlSlot: *cte_t, irqState: s.x86_irq_state_t) f.exception_t {
    irq.updateIRQState(irq_v, irqState);
    return interrupt.invokeIRQControl(irq_v, handlerSlot, controlSlot);
}

fn invokeIssueIRQHandlerIOAPIC(
    irq_v: irq_t,
    ioapic: t.word_t,
    pin: t.word_t,
    level: t.word_t,
    polarity: t.word_t,
    vector: t.word_t,
    handlerSlot: *cte_t,
    controlSlot: *cte_t,
) f.exception_t {
    // All arguments have been range-checked by ioapic_decode_map_pin_to_vector.
    const irqState = s.x86_irq_state_t.irq_ioapic_new(@intCast(ioapic), @intCast(pin), @intCast(level), @intCast(polarity), 1);
    ioapic_m.ioapic_map_pin_to_vector(ioapic, pin, level, polarity, vector);
    return Arch_invokeIRQControl(irq_v, handlerSlot, controlSlot, irqState);
}

pub fn Arch_decodeIRQControlInvocation(invLabel: t.word_t, length: t.word_t, srcSlot: *cte_t, buffer: ?[*]t.word_t) f.exception_t {
    // (CONFIG_IRQ_IOAPIC is on.)

    // ensure we have a valid invocation before continuing any decoding
    if (invLabel != @backingInt(api.invocation_label_t.X86IRQIssueIRQHandlerIOAPIC) and
        invLabel != @backingInt(api.invocation_label_t.X86IRQIssueIRQHandlerMSI))
    {
        io.userError(@src(), "IRQControl: Illegal operation", .{});
        f.current_syscall_error.type = f.seL4_IllegalOperation;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    // check the common parameters

    if (length < 7 or tcbo.current_extra_caps.excaprefs[0] == null) {
        io.userError(@src(), "IRQControl: Truncated message", .{});
        f.current_syscall_error.type = f.seL4_TruncatedMessage;
        return .EXCEPTION_SYSCALL_ERROR;
    }
    const index = syscall.getSyscallArg(0, buffer);
    const depth = syscall.getSyscallArg(1, buffer);
    const cnodeCap = tcbo.current_extra_caps.excaprefs[0].?.cap;
    var irq_v: irq_t = syscall.getSyscallArg(6, buffer);
    if (hw.irq_user_max - hw.irq_user_min < irq_v) {
        io.userError(@src(), "IRQControl: Invalid irq {d} should be between 0-{d}", .{
            @as(i64, @bitCast(irq_v)), hw.irq_user_max - hw.irq_user_min,
        });
        f.current_syscall_error.type = f.seL4_RangeError;
        f.current_syscall_error.rangeErrorMin = 0;
        f.current_syscall_error.rangeErrorMax = hw.irq_user_max - hw.irq_user_min;
        return .EXCEPTION_SYSCALL_ERROR;
    }
    irq_v += hw.irq_user_min;

    if (interrupt.isIRQActive(irq_v)) {
        io.userError(@src(), "IRQControl: IRQ {d} is already active.", .{irq_v});
        f.current_syscall_error.type = f.seL4_RevokeFirst;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    const vector: t.word_t = irq_v + hw.IRQ_INT_OFFSET;

    const lu_ret = cspace.lookupTargetSlot(cnodeCap, index, depth);
    if (lu_ret.status != .EXCEPTION_NONE) {
        return lu_ret.status;
    }

    const destSlot = lu_ret.slot.?;

    const status = cnode.ensureEmptySlot(destSlot);
    if (status != .EXCEPTION_NONE) {
        return status;
    }

    switch (invLabel) {
        @backingInt(api.invocation_label_t.X86IRQIssueIRQHandlerIOAPIC) => {
            const ioapic = syscall.getSyscallArg(2, buffer);
            const pin = syscall.getSyscallArg(3, buffer);
            const level = syscall.getSyscallArg(4, buffer);
            const polarity = syscall.getSyscallArg(5, buffer);

            const status2 = ioapic_m.ioapic_decode_map_pin_to_vector(ioapic, pin, level, polarity, vector);
            if (status2 != .EXCEPTION_NONE) {
                return status2;
            }

            thread.setThreadState(ks.NODE_STATE().ksCurThread, st.ThreadState_Restart);
            return invokeIssueIRQHandlerIOAPIC(irq_v, ioapic, pin, level, polarity, vector, destSlot, srcSlot);
        },
        @backingInt(api.invocation_label_t.X86IRQIssueIRQHandlerMSI) => {
            const pci_bus = syscall.getSyscallArg(2, buffer);
            const pci_dev = syscall.getSyscallArg(3, buffer);
            const pci_func = syscall.getSyscallArg(4, buffer);
            const handle = syscall.getSyscallArg(5, buffer);
            // until we support msi interrupt remapping through vt-d we
            // ignore the vector and trust the user

            if (PCI_BUS_MAX < pci_bus) {
                f.current_syscall_error.type = f.seL4_RangeError;
                f.current_syscall_error.rangeErrorMin = 0;
                f.current_syscall_error.rangeErrorMax = PCI_BUS_MAX;
                return .EXCEPTION_SYSCALL_ERROR;
            }

            if (PCI_DEV_MAX < pci_dev) {
                f.current_syscall_error.type = f.seL4_RangeError;
                f.current_syscall_error.rangeErrorMin = 0;
                f.current_syscall_error.rangeErrorMax = PCI_DEV_MAX;
                return .EXCEPTION_SYSCALL_ERROR;
            }

            if (PCI_FUNC_MAX < pci_func) {
                f.current_syscall_error.type = f.seL4_RangeError;
                f.current_syscall_error.rangeErrorMin = 0;
                f.current_syscall_error.rangeErrorMax = PCI_FUNC_MAX;
                return .EXCEPTION_SYSCALL_ERROR;
            }

            // The bitfield setter keeps the low bits of the user's handle,
            // as C's conversion to the field does.
            const irqState = s.x86_irq_state_t.irq_msi_new(
                @intCast(pci_bus),
                @intCast(pci_dev),
                @intCast(pci_func),
                @truncate(handle),
            );

            thread.setThreadState(ks.NODE_STATE().ksCurThread, st.ThreadState_Restart);
            return Arch_invokeIRQControl(irq_v, destSlot, srcSlot, irqState);
        },
        // the check at the start of this function guarantees we do not get here
        else => @panic("IRQControl: Illegal operation"),
    }
}

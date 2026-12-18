// SPDX-License-Identifier: GPL-2.0-only
//
// Ported from seL4 src/object/interrupt.c and
// src/arch/x86/object/interrupt.c (Arch_irqStateInit; the rest of that file
// is in kernel/arch/x86/object/interrupt.zig):
//   Copyright 2014, General Dynamics C4 Systems

const std = @import("std");
const config = @import("config");
const s = @import("structures");
const api = @import("api");
const t = @import("../types.zig");
const f = @import("../api/failures.zig");
const io = @import("../machine/io.zig");
const hw = @import("../plat/pc99/hardware.zig");
const irq = @import("../plat/pc99/interrupt.zig");
const st = @import("structures.zig");
const ks = @import("../model/statedata.zig");
const sd = @import("../arch/x86/model/statedata.zig");
const thread = @import("../kernel/thread.zig");
const cspace = @import("../kernel/cspace.zig");
const syscall = @import("../api/syscall.zig");
const cnode = @import("cnode.zig");
const tcbo = @import("tcb.zig");
const notification = @import("notification.zig");
const ipi = @import("../smp/ipi.zig");
const arch_interrupt = @import("../arch/x86/object/interrupt.zig");

const irq_t = irq.irq_t;
const cte_t = st.cte_t;
const cap_t = st.cap_t;

/// zeL4 debug statistic: timer ticks taken while a thread other than the
/// idle thread was running. halt() reports it, after upstream's output.
pub var zel4_user_timer_ticks: u64 = 0;

pub fn decodeIRQControlInvocation(invLabel: t.word_t, length: t.word_t, srcSlot: *cte_t, buffer: ?[*]t.word_t) f.exception_t {
    if (invLabel == @backingInt(api.invocation_label_t.IRQIssueIRQHandler)) {
        if (length < 3 or tcbo.current_extra_caps.excaprefs[0] == null) {
            f.current_syscall_error.type = f.seL4_TruncatedMessage;
            return .EXCEPTION_SYSCALL_ERROR;
        }
        const irq_w = syscall.getSyscallArg(0, buffer);
        const irq_v: irq_t = irq_w; // CORE_IRQ_TO_IRQT(0, irq_w)
        const index = syscall.getSyscallArg(1, buffer);
        const depth = syscall.getSyscallArg(2, buffer);

        const cnodeCap = tcbo.current_extra_caps.excaprefs[0].?.cap;

        var status = arch_interrupt.Arch_checkIRQ(irq_w);
        if (status != .EXCEPTION_NONE) {
            return status;
        }

        if (isIRQActive(irq_v)) {
            f.current_syscall_error.type = f.seL4_RevokeFirst;
            io.userError(@src(), "Rejecting request for IRQ {d}. Already active.", .{@as(u32, @truncate(irq_v))});
            return .EXCEPTION_SYSCALL_ERROR;
        }

        const lu_ret = cspace.lookupTargetSlot(cnodeCap, index, depth);
        if (lu_ret.status != .EXCEPTION_NONE) {
            io.userError(@src(), "Target slot for new IRQ Handler cap invalid: cap {d}, IRQ {d}.", .{
                tcbo.getExtraCPtr(buffer, 0), @as(u32, @truncate(irq_v)),
            });
            return lu_ret.status;
        }
        const destSlot = lu_ret.slot.?;

        status = cnode.ensureEmptySlot(destSlot);
        if (status != .EXCEPTION_NONE) {
            io.userError(@src(), "Target slot for new IRQ Handler cap not empty: cap {d}, IRQ {d}.", .{
                tcbo.getExtraCPtr(buffer, 0), @as(u32, @truncate(irq_v)),
            });
            return status;
        }

        thread.setThreadState(ks.NODE_STATE().ksCurThread, st.ThreadState_Restart);
        return invokeIRQControl(irq_v, destSlot, srcSlot);
    } else {
        return arch_interrupt.Arch_decodeIRQControlInvocation(invLabel, length, srcSlot, buffer);
    }
}

pub fn invokeIRQControl(irq_v: irq_t, handlerSlot: *cte_t, controlSlot: *cte_t) f.exception_t {
    setIRQState(st.IRQSignal, irq_v);
    cnode.cteInsert(cap_t.irq_handler_cap_new(irq_v), controlSlot, handlerSlot);

    return .EXCEPTION_NONE;
}

pub fn decodeIRQHandlerInvocation(invLabel: t.word_t, irq_v: irq_t) f.exception_t {
    switch (invLabel) {
        @backingInt(api.invocation_label_t.IRQAckIRQ) => {
            thread.setThreadState(ks.NODE_STATE().ksCurThread, st.ThreadState_Restart);
            invokeIRQHandler_AckIRQ(irq_v);
            return .EXCEPTION_NONE;
        },
        @backingInt(api.invocation_label_t.IRQSetIRQHandler) => {
            if (tcbo.current_extra_caps.excaprefs[0] == null) {
                f.current_syscall_error.type = f.seL4_TruncatedMessage;
                return .EXCEPTION_SYSCALL_ERROR;
            }
            const ntfnCap = tcbo.current_extra_caps.excaprefs[0].?.cap;
            const slot = tcbo.current_extra_caps.excaprefs[0].?;

            if (ntfnCap.get_capType() != .notification_cap or
                ntfnCap.notification_cap_get_capNtfnCanSend() == 0)
            {
                if (ntfnCap.get_capType() != .notification_cap) {
                    io.userError(@src(), "IRQSetHandler: provided cap is not an notification capability.", .{});
                } else {
                    io.userError(@src(), "IRQSetHandler: caller does not have send rights on the endpoint.", .{});
                }
                f.current_syscall_error.type = f.seL4_InvalidCapability;
                f.current_syscall_error.invalidCapNumber = 0;
                return .EXCEPTION_SYSCALL_ERROR;
            }

            thread.setThreadState(ks.NODE_STATE().ksCurThread, st.ThreadState_Restart);
            invokeIRQHandler_SetIRQHandler(irq_v, ntfnCap, slot);
            return .EXCEPTION_NONE;
        },
        @backingInt(api.invocation_label_t.IRQClearIRQHandler) => {
            thread.setThreadState(ks.NODE_STATE().ksCurThread, st.ThreadState_Restart);
            invokeIRQHandler_ClearIRQHandler(irq_v);
            return .EXCEPTION_NONE;
        },
        else => {
            io.userError(@src(), "IRQHandler: Illegal operation.", .{});
            f.current_syscall_error.type = f.seL4_IllegalOperation;
            return .EXCEPTION_SYSCALL_ERROR;
        },
    }
}

pub fn invokeIRQHandler_AckIRQ(irq_v: irq_t) void {
    irq.maskInterrupt(false, irq_v);
}

pub fn invokeIRQHandler_SetIRQHandler(irq_v: irq_t, cap: cap_t, slot: *cte_t) void {
    const irqSlot = &ks.intStateIRQNode[irq_v];
    cnode.cteDeleteOne(irqSlot);
    cnode.cteInsert(cap, slot, irqSlot);
}

pub fn invokeIRQHandler_ClearIRQHandler(irq_v: irq_t) void {
    const irqSlot = &ks.intStateIRQNode[irq_v];
    cnode.cteDeleteOne(irqSlot);
}

pub fn deletingIRQHandler(irq_v: irq_t) void {
    const slot = &ks.intStateIRQNode[irq_v];
    cnode.cteDeleteOne(slot);
}

pub fn deletedIRQHandler(irq_v: irq_t) void {
    setIRQState(st.IRQInactive, irq_v);
}

pub fn handleInterrupt(irq_v: irq_t) void {
    if (hw.maxIRQ < irq_v) {
        // The interrupt number is out of range. Pretend it did not happen by
        // handling it like an inactive interrupt (mask and ack).
        io.printf("Received IRQ {d}, which is above the platforms maxIRQ of {d}\n", .{ @as(i32, @bitCast(@as(u32, @truncate(irq_v)))), hw.maxIRQ });
        irq.maskInterrupt(true, irq_v);
        irq.ackInterrupt(irq_v);
        return;
    }

    switch (ks.intStateIRQTable[irq_v]) {
        st.IRQSignal => {
            const cap = ks.intStateIRQNode[irq_v].cap;
            if (cap.get_capType() == .notification_cap and
                cap.notification_cap_get_capNtfnCanSend() != 0)
            {
                notification.sendSignal(@ptrFromInt(cap.notification_cap_get_capNtfnPtr()), cap.notification_cap_get_capNtfnBadge());
            } else {
                if (config.irq_reporting) io.printf("Undelivered IRQ: {d}\n", .{irq_v});
            }
            irq.maskInterrupt(true, irq_v);
        },
        st.IRQTimer => {
            if (config.debug_build and ks.NODE_STATE().ksCurThread != ks.NODE_STATE().ksIdleThread) zel4_user_timer_ticks += 1;
            thread.timerTick();
            // resetTimer(): nothing to do for the periodic APIC timer.
        },
        st.IRQReserved => irq.handleReservedIRQ(irq_v),
        st.IRQInactive => {
            // Shouldn't happen unless the hardware or platform code is
            // broken; masking it again should make it go away.
            irq.maskInterrupt(true, irq_v);
            if (config.irq_reporting) io.printf("Received disabled IRQ: {d}\n", .{irq_v});
        },
        else => |state| {
            // IRQIPI exists only with SMP; without it IRQReserved has its value.
            if (config.enable_smp_support and state == st.IRQIPI) {
                ipi.handleIPI(irq_v, true);
            } else @panic("Invalid IRQ state");
        },
    }
    // Every interrupt is acked, even an inactive one.
    irq.ackInterrupt(irq_v);
}

pub fn isIRQActive(irq_v: irq_t) bool {
    return ks.intStateIRQTable[irq_v] != st.IRQInactive;
}

pub fn setIRQState(irqState: st.irq_state_t, irq_v: irq_t) void {
    ks.intStateIRQTable[irq_v] = irqState;
    irq.maskInterrupt(irqState == st.IRQInactive, irq_v);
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

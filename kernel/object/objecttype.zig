// SPDX-License-Identifier: GPL-2.0-only
//
// Generic cap operations: object sizes, derivation, finalisation, region and
// object comparison, badges and rights, object creation and invocation
// dispatch. Ported from seL4 src/object/objecttype.c,
// include/object/objecttype.h and include/object/cap.h:
//   Copyright 2014, General Dynamics C4 Systems
//   Copyright 2020, Data61, CSIRO (ABN 41 687 119 230)
//
// The Arch_* counterparts live in kernel/arch/x86/object/objecttype.zig.

const std = @import("std");
const config = @import("config");
const s = @import("structures");
const shared = @import("shared_types");
const t = @import("../types.zig");
const st = @import("structures.zig");
const f = @import("../api/failures.zig");
const sel4 = @import("../api/sel4.zig");
const io = @import("../machine/io.zig");
const ks = @import("../model/statedata.zig");
const cnode = @import("cnode.zig");
const untyped = @import("untyped.zig");
const endpoint = @import("endpoint.zig");
const notification = @import("notification.zig");
const interrupt = @import("interrupt.zig");
const domain = @import("domain.zig");
const tcbo = @import("tcb.zig");
const thread = @import("../kernel/thread.zig");
const athread = @import("../arch/x86/kernel/thread.zig");
const arch_ot = @import("../arch/x86/object/objecttype.zig");

const cap_t = st.cap_t;
const cte_t = st.cte_t;
const tcb_t = st.tcb_t;
const endpoint_t = s.endpoint_t;
const notification_t = s.notification_t;

comptime {
    if (config.kernel_mcs) @compileError("MCS is not ported");
    if (config.vtx or config.iommu) @compileError("VT-x and IOMMU caps are not ported");
}

// ---- include/object/cap.h ----

pub const deriveCap_ret_t = struct {
    status: f.exception_t,
    cap: cap_t,
};

pub const finaliseCap_ret_t = struct {
    remainder: cap_t,
    /// Potential cap holding information for cleanup that needs to happen
    /// *after* a cap has been deleted, i.e. removed from its slot in emptySlot.
    cleanupInfo: cap_t,
};

// ---- src/object/objecttype.c ----

pub fn getObjectSize(t_: t.word_t, userObjSize: t.word_t) t.word_t {
    if (sel4.seL4_NonArchObjectTypeCount <= t_) {
        return arch_ot.Arch_getObjectSize(t_);
    } else {
        return switch (t_) {
            sel4.seL4_TCBObject => sel4.seL4_TCBBits,
            sel4.seL4_EndpointObject => sel4.seL4_EndpointBits,
            sel4.seL4_NotificationObject => sel4.seL4_NotificationBits,
            // Wraps for nonsensical user sizes; decodeUntypedInvocation
            // rejects wordBits <= userObjSize afterwards.
            sel4.seL4_CapTableObject => sel4.seL4_SlotBits +% userObjSize,
            sel4.seL4_UntypedObject => userObjSize,
            else => @panic("Invalid object type"),
        };
    }
}

pub fn deriveCap(slot: *cte_t, cap: cap_t) deriveCap_ret_t {
    var ret: deriveCap_ret_t = undefined;

    if (st.isArchCap(cap)) {
        return arch_ot.Arch_deriveCap(slot, cap);
    }

    switch (cap.get_capType()) {
        .zombie_cap => {
            ret.status = .EXCEPTION_NONE;
            ret.cap = cap_t.null_cap_new();
        },
        .irq_control_cap => {
            ret.status = .EXCEPTION_NONE;
            ret.cap = cap_t.null_cap_new();
        },
        .untyped_cap => {
            ret.status = cnode.ensureNoChildren(slot);
            if (ret.status != .EXCEPTION_NONE) {
                ret.cap = cap_t.null_cap_new();
            } else {
                ret.cap = cap;
            }
        },
        .reply_cap => {
            ret.status = .EXCEPTION_NONE;
            ret.cap = cap_t.null_cap_new();
        },
        else => {
            ret.status = .EXCEPTION_NONE;
            ret.cap = cap;
        },
    }

    return ret;
}

pub fn finaliseCap(cap: cap_t, final: bool, exposed: bool) finaliseCap_ret_t {
    var fc_ret: finaliseCap_ret_t = undefined;

    if (st.isArchCap(cap)) {
        return arch_ot.Arch_finaliseCap(cap, final);
    }

    switch (cap.get_capType()) {
        .endpoint_cap => {
            if (final) {
                endpoint.cancelAllIPC(@ptrFromInt(cap.endpoint_cap_get_capEPPtr()));
            }

            fc_ret.remainder = cap_t.null_cap_new();
            fc_ret.cleanupInfo = cap_t.null_cap_new();
            return fc_ret;
        },
        .notification_cap => {
            if (final) {
                const ntfn: *notification_t = @ptrFromInt(cap.notification_cap_get_capNtfnPtr());
                notification.unbindMaybeNotification(ntfn);
                notification.cancelAllSignals(ntfn);
            }
            fc_ret.remainder = cap_t.null_cap_new();
            fc_ret.cleanupInfo = cap_t.null_cap_new();
            return fc_ret;
        },
        // Non-MCS reply caps fall through to the null/domain case.
        .reply_cap, .null_cap, .domain_cap => {
            fc_ret.remainder = cap_t.null_cap_new();
            fc_ret.cleanupInfo = cap_t.null_cap_new();
            return fc_ret;
        },
        else => {},
    }

    if (exposed) {
        @panic("finaliseCap: failed to finalise immediately.");
    }

    switch (cap.get_capType()) {
        .cnode_cap => {
            if (final) {
                fc_ret.remainder = st.Zombie_new(
                    t.BIT(cap.cnode_cap_get_capCNodeRadix()),
                    cap.cnode_cap_get_capCNodeRadix(),
                    cap.cnode_cap_get_capCNodePtr(),
                );
                fc_ret.cleanupInfo = cap_t.null_cap_new();
                return fc_ret;
            }
        },
        .thread_cap => {
            if (final) {
                const tcb = st.TCB_PTR(cap.thread_cap_get_capTCBPtr());
                if (config.enable_smp_support) tcbo.remoteTCBStall(tcb);
                const cte_ptr = st.TCB_PTR_CTE_PTR(tcb, st.tcbCTable);
                notification.unbindNotification(tcb);
                thread.@"suspend"(tcb);
                if (config.debug_build) {
                    tcbo.tcbDebugRemove(tcb);
                }
                arch_ot.Arch_prepareThreadDelete(tcb);
                fc_ret.remainder = st.Zombie_new(
                    st.tcbArchCNodeEntries,
                    st.ZombieType_ZombieTCB,
                    st.CTE_REF(cte_ptr),
                );
                fc_ret.cleanupInfo = cap_t.null_cap_new();
                return fc_ret;
            }
        },
        .zombie_cap => {
            fc_ret.remainder = cap;
            fc_ret.cleanupInfo = cap_t.null_cap_new();
            return fc_ret;
        },
        .irq_handler_cap => {
            if (final) {
                const irq = IDX_TO_IRQT(cap.irq_handler_cap_get_capIRQ());

                interrupt.deletingIRQHandler(irq);

                fc_ret.remainder = cap_t.null_cap_new();
                fc_ret.cleanupInfo = cap;
                return fc_ret;
            }
        },
        else => {},
    }

    fc_ret.remainder = cap_t.null_cap_new();
    fc_ret.cleanupInfo = cap_t.null_cap_new();
    return fc_ret;
}

pub fn hasCancelSendRights(cap: cap_t) bool {
    return switch (cap.get_capType()) {
        .endpoint_cap => cap.endpoint_cap_get_capCanSend() != 0 and
            cap.endpoint_cap_get_capCanReceive() != 0 and
            cap.endpoint_cap_get_capCanGrantReply() != 0 and
            cap.endpoint_cap_get_capCanGrant() != 0,
        else => false,
    };
}

pub fn sameRegionAs(cap_a: cap_t, cap_b: cap_t) bool {
    switch (cap_a.get_capType()) {
        .untyped_cap => {
            if (cap_get_capIsPhysical(cap_b)) {
                const aBase = cap_a.untyped_cap_get_capPtr();
                const bBase = ptrWord(cap_get_capPtr(cap_b));

                const aTop = aBase +% t.MASK(cap_a.untyped_cap_get_capBlockSize());
                const bTop = bBase +% t.MASK(cap_get_capSizeBits(cap_b));

                return (aBase <= bBase) and (bTop <= aTop) and (bBase <= bTop);
            }
        },
        .endpoint_cap => {
            if (cap_b.get_capType() == .endpoint_cap) {
                return cap_a.endpoint_cap_get_capEPPtr() == cap_b.endpoint_cap_get_capEPPtr();
            }
        },
        .notification_cap => {
            if (cap_b.get_capType() == .notification_cap) {
                return cap_a.notification_cap_get_capNtfnPtr() == cap_b.notification_cap_get_capNtfnPtr();
            }
        },
        .cnode_cap => {
            if (cap_b.get_capType() == .cnode_cap) {
                return (cap_a.cnode_cap_get_capCNodePtr() == cap_b.cnode_cap_get_capCNodePtr()) and
                    (cap_a.cnode_cap_get_capCNodeRadix() == cap_b.cnode_cap_get_capCNodeRadix());
            }
        },
        .thread_cap => {
            if (cap_b.get_capType() == .thread_cap) {
                return cap_a.thread_cap_get_capTCBPtr() == cap_b.thread_cap_get_capTCBPtr();
            }
        },
        .reply_cap => {
            if (cap_b.get_capType() == .reply_cap) {
                return cap_a.reply_cap_get_capTCBPtr() == cap_b.reply_cap_get_capTCBPtr();
            }
        },
        .domain_cap => {
            if (cap_b.get_capType() == .domain_cap) {
                return true;
            }
        },
        .irq_control_cap => {
            if (cap_b.get_capType() == .irq_control_cap or
                cap_b.get_capType() == .irq_handler_cap or
                arch_ot.Arch_isIRQControlDescendant(cap_b))
            {
                return true;
            }
        },
        .irq_handler_cap => {
            if (cap_b.get_capType() == .irq_handler_cap) {
                return cap_a.irq_handler_cap_get_capIRQ() == cap_b.irq_handler_cap_get_capIRQ();
            }
        },
        else => {
            if (st.isArchCap(cap_a) and st.isArchCap(cap_b)) {
                return arch_ot.Arch_sameRegionAs(cap_a, cap_b);
            }
        },
    }

    return false;
}

pub fn sameObjectAs(cap_a: cap_t, cap_b: cap_t) bool {
    if (cap_a.get_capType() == .untyped_cap) {
        return false;
    }
    if (cap_a.get_capType() == .irq_control_cap) {
        return false;
    }
    if (st.isArchCap(cap_a) and st.isArchCap(cap_b)) {
        return arch_ot.Arch_sameObjectAs(cap_a, cap_b);
    }
    return sameRegionAs(cap_a, cap_b);
}

pub fn updateCapData(preserve: bool, newData: t.word_t, cap: cap_t) cap_t {
    if (st.isArchCap(cap)) {
        return arch_ot.Arch_updateCapData(preserve, newData, cap);
    }

    switch (cap.get_capType()) {
        .endpoint_cap => {
            if (!preserve and cap.endpoint_cap_get_capEPBadge() == 0) {
                return cap.endpoint_cap_set_capEPBadge(newData);
            } else {
                return cap_t.null_cap_new();
            }
        },
        .notification_cap => {
            if (!preserve and cap.notification_cap_get_capNtfnBadge() == 0) {
                return cap.notification_cap_set_capNtfnBadge(newData);
            } else {
                return cap_t.null_cap_new();
            }
        },
        .cnode_cap => {
            const w: shared.seL4_CNode_CapData_t = .{ .words = .{newData} };

            const guardSize = w.get_guardSize();

            if (t.seL4_WordBits < guardSize + cap.cnode_cap_get_capCNodeRadix()) {
                return cap_t.null_cap_new();
            } else {
                const guard = w.get_guard() & t.MASK(guardSize);
                var new_cap = cap.cnode_cap_set_capCNodeGuard(guard);
                new_cap = new_cap.cnode_cap_set_capCNodeGuardSize(guardSize);

                return new_cap;
            }
        },
        else => return cap,
    }
}

pub fn maskCapRights(cap_rights: shared.seL4_CapRights_t, cap: cap_t) cap_t {
    if (st.isArchCap(cap)) {
        return arch_ot.Arch_maskCapRights(cap_rights, cap);
    }

    switch (cap.get_capType()) {
        .null_cap,
        .domain_cap,
        .cnode_cap,
        .untyped_cap,
        .irq_control_cap,
        .irq_handler_cap,
        .zombie_cap,
        .thread_cap,
        => return cap,

        .endpoint_cap => {
            var new_cap = cap.endpoint_cap_set_capCanSend(cap.endpoint_cap_get_capCanSend() &
                cap_rights.get_capAllowWrite());
            new_cap = new_cap.endpoint_cap_set_capCanReceive(cap.endpoint_cap_get_capCanReceive() &
                cap_rights.get_capAllowRead());
            new_cap = new_cap.endpoint_cap_set_capCanGrant(cap.endpoint_cap_get_capCanGrant() &
                cap_rights.get_capAllowGrant());
            new_cap = new_cap.endpoint_cap_set_capCanGrantReply(cap.endpoint_cap_get_capCanGrantReply() &
                cap_rights.get_capAllowGrantReply());

            return new_cap;
        },
        .notification_cap => {
            var new_cap = cap.notification_cap_set_capNtfnCanSend(cap.notification_cap_get_capNtfnCanSend() &
                cap_rights.get_capAllowWrite());
            new_cap = new_cap.notification_cap_set_capNtfnCanReceive(cap.notification_cap_get_capNtfnCanReceive() &
                cap_rights.get_capAllowRead());

            return new_cap;
        },
        .reply_cap => {
            const new_cap = cap.reply_cap_set_capReplyCanGrant(cap.reply_cap_get_capReplyCanGrant() &
                cap_rights.get_capAllowGrant());
            return new_cap;
        },
        else => @panic("Invalid cap type"), // Sentinel for invalid enums
    }
}

pub fn createObject(t_: t.word_t, regionBase: *anyopaque, userSize: t.word_t, deviceMemory: bool) cap_t {
    // Handle architecture-specific objects.
    if (sel4.seL4_NonArchObjectTypeCount <= t_) {
        return arch_ot.Arch_createObject(t_, @intFromPtr(regionBase), userSize, deviceMemory);
    }

    // Create objects.
    switch (t_) {
        sel4.seL4_TCBObject => {
            const tcb = st.TCB_PTR(@intFromPtr(regionBase) + st.TCB_OFFSET);

            // Setup non-zero parts of the TCB.
            athread.Arch_initContext(&tcb.tcbArch.tcbContext);
            tcb.tcbTimeSlice = config.time_slice;
            tcb.tcbDomain = ks.ksCurDomain;
            // Initialize the new TCB to the current core
            if (config.enable_smp_support) tcb.tcbAffinity = ks.CURRENT_CPU_INDEX();
            if (config.debug_build) {
                const name: [*]u8 = st.tcbName(tcb);
                _ = strlcpy(name, "child of: '", st.TCB_NAME_LENGTH);
                _ = strlcat(name, st.tcbName(ks.NODE_STATE().ksCurThread), st.TCB_NAME_LENGTH);
                _ = strlcat(name, "'", st.TCB_NAME_LENGTH);
                tcbo.tcbDebugAppend(tcb);
            }

            return cap_t.thread_cap_new(st.TCB_REF(tcb));
        },
        sel4.seL4_EndpointObject => {
            return cap_t.endpoint_cap_new(0, 1, 1, 1, 1, @intFromPtr(regionBase));
        },
        sel4.seL4_NotificationObject => {
            return cap_t.notification_cap_new(0, 1, 1, @intFromPtr(regionBase));
        },
        sel4.seL4_CapTableObject => {
            return cap_t.cnode_cap_new(userSize, 0, 0, @intFromPtr(regionBase));
        },
        sel4.seL4_UntypedObject => {
            // No objects need to be created; instead, just insert caps into
            // the destination slots.
            return cap_t.untyped_cap_new(0, @intFromBool(deviceMemory), userSize, @intFromPtr(regionBase));
        },
        else => @panic("Invalid object type"),
    }
}

pub fn createNewObjects(
    t_: t.word_t,
    parent: *cte_t,
    destCNode: [*]cte_t,
    destOffset: t.word_t,
    destLength: t.word_t,
    regionBase: *anyopaque,
    userSize: t.word_t,
    deviceMemory: bool,
) void {
    // (ghost check that we're visiting less bytes than the max object size)
    const objectSize = getObjectSize(t_, userSize);

    // Create the objects.
    const nextFreeArea = @intFromPtr(regionBase);
    var i: t.word_t = 0;
    while (i < destLength) : (i += 1) {
        // Create the object.
        const cap = createObject(t_, @ptrFromInt(nextFreeArea + (i << @intCast(objectSize))), userSize, deviceMemory);

        // Insert the cap into the user's cspace.
        cnode.insertNewCap(parent, &destCNode[destOffset + i], cap);

        // Move along to the next region of memory. been merged into a formula of i
    }
}

pub fn decodeInvocation(
    invLabel: t.word_t,
    length: t.word_t,
    capIndex: t.word_t,
    slot: *cte_t,
    cap: cap_t,
    block: bool,
    call: bool,
    buffer: ?[*]t.word_t,
) f.exception_t {
    if (st.isArchCap(cap)) {
        return arch_ot.Arch_decodeInvocation(invLabel, length, capIndex, slot, cap, call, buffer);
    }

    switch (cap.get_capType()) {
        .null_cap => {
            io.userError(@src(), "Attempted to invoke a null cap #{d}.", .{capIndex});
            f.current_syscall_error.type = f.seL4_InvalidCapability;
            f.current_syscall_error.invalidCapNumber = 0;
            return .EXCEPTION_SYSCALL_ERROR;
        },
        .zombie_cap => {
            io.userError(@src(), "Attempted to invoke a zombie cap #{d}.", .{capIndex});
            f.current_syscall_error.type = f.seL4_InvalidCapability;
            f.current_syscall_error.invalidCapNumber = 0;
            return .EXCEPTION_SYSCALL_ERROR;
        },
        .endpoint_cap => {
            if (cap.endpoint_cap_get_capCanSend() == 0) {
                io.userError(@src(), "Attempted to invoke a read-only endpoint cap #{d}.", .{capIndex});
                f.current_syscall_error.type = f.seL4_InvalidCapability;
                f.current_syscall_error.invalidCapNumber = 0;
                return .EXCEPTION_SYSCALL_ERROR;
            }

            thread.setThreadState(ks.NODE_STATE().ksCurThread, st.ThreadState_Restart);
            return performInvocation_Endpoint(
                @ptrFromInt(cap.endpoint_cap_get_capEPPtr()),
                cap.endpoint_cap_get_capEPBadge(),
                cap.endpoint_cap_get_capCanGrant() != 0,
                cap.endpoint_cap_get_capCanGrantReply() != 0,
                block,
                call,
            );
        },
        .notification_cap => {
            if (cap.notification_cap_get_capNtfnCanSend() == 0) {
                io.userError(@src(), "Attempted to invoke a read-only notification cap #{d}.", .{capIndex});
                f.current_syscall_error.type = f.seL4_InvalidCapability;
                f.current_syscall_error.invalidCapNumber = 0;
                return .EXCEPTION_SYSCALL_ERROR;
            }

            thread.setThreadState(ks.NODE_STATE().ksCurThread, st.ThreadState_Restart);
            return performInvocation_Notification(
                @ptrFromInt(cap.notification_cap_get_capNtfnPtr()),
                cap.notification_cap_get_capNtfnBadge(),
            );
        },
        .reply_cap => {
            if (cap.reply_cap_get_capReplyMaster() != 0) {
                io.userError(@src(), "Attempted to invoke an invalid reply cap #{d}.", .{capIndex});
                f.current_syscall_error.type = f.seL4_InvalidCapability;
                f.current_syscall_error.invalidCapNumber = 0;
                return .EXCEPTION_SYSCALL_ERROR;
            }

            thread.setThreadState(ks.NODE_STATE().ksCurThread, st.ThreadState_Restart);
            return performInvocation_Reply(
                st.TCB_PTR(cap.reply_cap_get_capTCBPtr()),
                slot,
                cap.reply_cap_get_capReplyCanGrant() != 0,
            );
        },
        .thread_cap => return tcbo.decodeTCBInvocation(invLabel, length, cap, slot, call, buffer),
        .domain_cap => return domain.decodeDomainInvocation(invLabel, length, buffer),
        .cnode_cap => return cnode.decodeCNodeInvocation(invLabel, length, cap, buffer),
        .untyped_cap => return untyped.decodeUntypedInvocation(invLabel, length, slot, cap, call, buffer),
        .irq_control_cap => return interrupt.decodeIRQControlInvocation(invLabel, length, slot, buffer),
        .irq_handler_cap => return interrupt.decodeIRQHandlerInvocation(
            invLabel,
            IDX_TO_IRQT(cap.irq_handler_cap_get_capIRQ()),
        ),
        else => @panic("Invalid cap type"),
    }
}

pub fn performInvocation_Endpoint(ep: *endpoint_t, badge: t.word_t, canGrant: bool, canGrantReply: bool, block: bool, call: bool) f.exception_t {
    endpoint.sendIPC(block, call, badge, canGrant, canGrantReply, ks.NODE_STATE().ksCurThread, ep);

    return .EXCEPTION_NONE;
}

pub fn performInvocation_Notification(ntfn: *notification_t, badge: t.word_t) f.exception_t {
    notification.sendSignal(ntfn, badge);

    return .EXCEPTION_NONE;
}

pub fn performInvocation_Reply(thread_: *tcb_t, slot: *cte_t, canGrant: bool) f.exception_t {
    thread.doReplyTransfer(ks.NODE_STATE().ksCurThread, thread_, slot, canGrant);
    return .EXCEPTION_NONE;
}

pub fn cap_get_capSizeBits(cap: cap_t) t.word_t {
    return switch (cap.get_capType()) {
        .untyped_cap => cap.untyped_cap_get_capBlockSize(),
        .endpoint_cap => sel4.seL4_EndpointBits,
        .notification_cap => sel4.seL4_NotificationBits,
        .cnode_cap => cap.cnode_cap_get_capCNodeRadix() + sel4.seL4_SlotBits,
        .thread_cap => sel4.seL4_TCBBits,
        .zombie_cap => blk: {
            const @"type" = cap.zombie_cap_get_capZombieType();
            if (@"type" == st.ZombieType_ZombieTCB) {
                break :blk sel4.seL4_TCBBits;
            }
            break :blk st.ZombieType_ZombieCNode(@"type") + sel4.seL4_SlotBits;
        },
        .null_cap => 0,
        .domain_cap => 0,
        .reply_cap => 0,
        .irq_control_cap => 0,
        .irq_handler_cap => 0,
        else => st.cap_get_archCapSizeBits(cap),
    };
}

/// Returns whether or not this capability has memory associated with it.
/// Referring to this as 'being physical' is to match up with the Haskell
/// and abstract specifications.
pub fn cap_get_capIsPhysical(cap: cap_t) bool {
    return switch (cap.get_capType()) {
        .untyped_cap => true,
        .endpoint_cap => true,
        .notification_cap => true,
        .cnode_cap => true,
        .thread_cap => true,
        .zombie_cap => true,
        .domain_cap => false,
        .reply_cap => false,
        .irq_control_cap => false,
        .irq_handler_cap => false,
        else => st.cap_get_archCapIsPhysical(cap),
    };
}

pub fn cap_get_capPtr(cap: cap_t) ?*anyopaque {
    return switch (cap.get_capType()) {
        .untyped_cap => @ptrFromInt(cap.untyped_cap_get_capPtr()),
        .endpoint_cap => @ptrFromInt(cap.endpoint_cap_get_capEPPtr()),
        .notification_cap => @ptrFromInt(cap.notification_cap_get_capNtfnPtr()),
        .cnode_cap => @ptrFromInt(cap.cnode_cap_get_capCNodePtr()),
        .thread_cap => st.TCB_PTR_CTE_PTR(st.TCB_PTR(cap.thread_cap_get_capTCBPtr()), 0),
        .zombie_cap => @ptrFromInt(st.cap_zombie_cap_get_capZombiePtr(cap)),
        .domain_cap => null,
        .reply_cap => null,
        .irq_control_cap => null,
        .irq_handler_cap => null,
        else => st.cap_get_archCapPtr(cap),
    };
}

pub fn isCapRevocable(derivedCap: cap_t, srcCap: cap_t) bool {
    if (st.isArchCap(derivedCap)) {
        return st.Arch_isCapRevocable(derivedCap, srcCap);
    }
    return switch (derivedCap.get_capType()) {
        .endpoint_cap => derivedCap.endpoint_cap_get_capEPBadge() != srcCap.endpoint_cap_get_capEPBadge(),
        .notification_cap => derivedCap.notification_cap_get_capNtfnBadge() != srcCap.notification_cap_get_capNtfnBadge(),
        .irq_handler_cap => srcCap.get_capType() == .irq_control_cap,
        .untyped_cap => true,
        else => false,
    };
}

// ---- include/object/objecttype.h ----

pub fn postCapDeletion(cap: cap_t) void {
    if (cap.get_capType() == .irq_handler_cap) {
        const irq = IDX_TO_IRQT(cap.irq_handler_cap_get_capIRQ());
        interrupt.deletedIRQHandler(irq);
    } else if (st.isArchCap(cap)) {
        arch_ot.Arch_postCapDeletion(cap);
    }
}

// ---- helpers ----

/// include/machine/interrupt.h IDX_TO_IRQT (the identity on x86).
inline fn IDX_TO_IRQT(idx: t.word_t) t.word_t {
    return idx;
}

/// (word_t) of a possibly-NULL pointer.
inline fn ptrWord(p: ?*anyopaque) t.word_t {
    return if (p) |q| @intFromPtr(q) else 0;
}

/// src/string.c strlcpy.
fn strlcpy(dest: [*]u8, src: [*]const u8, size: t.word_t) t.word_t {
    var len: t.word_t = 0;
    while (len + 1 < size and src[len] != 0) : (len += 1) {
        dest[len] = src[len];
    }
    dest[len] = 0;
    return len;
}

/// src/string.c strlcat.
fn strlcat(dest: [*]u8, src_in: [*]const u8, size: t.word_t) t.word_t {
    var src = src_in;
    var len: t.word_t = 0;
    // get to the end of dest
    while (len < size and dest[len] != 0) : (len += 1) {}
    // check that dest was at least 'size' length to prevent inserting a
    // null byte when we shouldn't
    if (len < size) {
        while (len + 1 < size and src[0] != 0) : ({
            len += 1;
            src += 1;
        }) {
            dest[len] = src[0];
        }
        dest[len] = 0;
    }
    return len;
}

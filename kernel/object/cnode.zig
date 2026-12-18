// SPDX-License-Identifier: GPL-2.0-only
//
// CNode invocations and the capability derivation tree (MDB): insertion,
// moves, swaps, deletion, revocation and finalisation. Ported from seL4
// src/object/cnode.c and include/object/cnode.h:
//   Copyright 2014, General Dynamics C4 Systems

const std = @import("std");
const config = @import("config");
const api = @import("api");
const s = @import("structures");
const t = @import("../types.zig");
const st = @import("structures.zig");
const f = @import("../api/failures.zig");
const sel4 = @import("../api/sel4.zig");
const io = @import("../machine/io.zig");
const ks = @import("../model/statedata.zig");
const objecttype = @import("objecttype.zig");
const endpoint = @import("endpoint.zig");
const tcbo = @import("tcb.zig");
const cspace = @import("../kernel/cspace.zig");
const thread = @import("../kernel/thread.zig");
const preemption = @import("../model/preemption.zig");
const syscall = @import("../api/syscall.zig");
const arch_ot = @import("../arch/x86/object/objecttype.zig");

const cap_t = st.cap_t;
const cte_t = st.cte_t;
const tcb_t = st.tcb_t;
const L = api.invocation_label_t;

comptime {
    if (config.kernel_mcs) @compileError("MCS is not ported");
}

const finaliseSlot_ret_t = struct {
    status: f.exception_t,
    success: bool,
    cleanupInfo: cap_t,
};

const CNODE_LAST_INVOCATION = L.CNodeSaveCaller;

inline fn label(l: L) t.word_t {
    return @backingInt(l);
}

pub fn decodeCNodeInvocation(invLabel: t.word_t, length: t.word_t, cap: cap_t, buffer: ?[*]t.word_t) f.exception_t {
    // Haskell error: "decodeCNodeInvocation: invalid cap"
    std.debug.assert(cap.get_capType() == .cnode_cap);

    if (invLabel < label(L.CNodeRevoke) or label(CNODE_LAST_INVOCATION) < invLabel) {
        io.userError(@src(), "CNodeCap: Illegal Operation attempted.", .{});
        f.current_syscall_error.type = f.seL4_IllegalOperation;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    if (length < 2) {
        io.userError(@src(), "CNode operation: Truncated message.", .{});
        f.current_syscall_error.type = f.seL4_TruncatedMessage;
        return .EXCEPTION_SYSCALL_ERROR;
    }
    const index = syscall.getSyscallArg(0, buffer);
    const w_bits = syscall.getSyscallArg(1, buffer);

    var lu_ret = cspace.lookupTargetSlot(cap, index, w_bits);
    if (lu_ret.status != .EXCEPTION_NONE) {
        io.userError(@src(), "CNode operation: Target slot invalid.", .{});
        return lu_ret.status;
    }
    const destSlot = lu_ret.slot.?;

    if (label(L.CNodeCopy) <= invLabel and invLabel <= label(L.CNodeMutate)) {
        var newCap: cap_t = undefined;
        var isMove: bool = undefined;

        if (length < 4 or tcbo.current_extra_caps.excaprefs[0] == null) {
            io.userError(@src(), "CNode Copy/Mint/Move/Mutate: Truncated message.", .{});
            f.current_syscall_error.type = f.seL4_TruncatedMessage;
            return .EXCEPTION_SYSCALL_ERROR;
        }
        const srcIndex = syscall.getSyscallArg(2, buffer);
        const srcDepth = syscall.getSyscallArg(3, buffer);

        const srcRoot = tcbo.current_extra_caps.excaprefs[0].?.cap;

        const status = ensureEmptySlot(destSlot);
        if (status != .EXCEPTION_NONE) {
            io.userError(@src(), "CNode Copy/Mint/Move/Mutate: Destination not empty.", .{});
            return status;
        }

        lu_ret = cspace.lookupSourceSlot(srcRoot, srcIndex, srcDepth);
        if (lu_ret.status != .EXCEPTION_NONE) {
            io.userError(@src(), "CNode Copy/Mint/Move/Mutate: Invalid source slot.", .{});
            return lu_ret.status;
        }
        const srcSlot = lu_ret.slot.?;

        if (srcSlot.cap.get_capType() == .null_cap) {
            io.userError(@src(), "CNode Copy/Mint/Move/Mutate: Source slot invalid or empty.", .{});
            f.current_syscall_error.type = f.seL4_FailedLookup;
            f.current_syscall_error.failedLookupWasSource = true;
            f.current_lookup_fault = s.lookup_fault_t.missing_capability_new(srcDepth);
            return .EXCEPTION_SYSCALL_ERROR;
        }

        switch (invLabel) {
            label(L.CNodeCopy) => {
                if (length < 5) {
                    io.userError(@src(), "Truncated message for CNode Copy operation.", .{});
                    f.current_syscall_error.type = f.seL4_TruncatedMessage;
                    return .EXCEPTION_SYSCALL_ERROR;
                }

                const cap_rights = st.rightsFromWord(syscall.getSyscallArg(4, buffer));
                const srcCap = objecttype.maskCapRights(cap_rights, srcSlot.cap);
                const dc_ret = objecttype.deriveCap(srcSlot, srcCap);
                if (dc_ret.status != .EXCEPTION_NONE) {
                    io.userError(@src(), "Error deriving cap for CNode Copy operation.", .{});
                    return dc_ret.status;
                }
                newCap = dc_ret.cap;
                isMove = false;
            },
            label(L.CNodeMint) => {
                if (length < 6) {
                    io.userError(@src(), "CNode Mint: Truncated message.", .{});
                    f.current_syscall_error.type = f.seL4_TruncatedMessage;
                    return .EXCEPTION_SYSCALL_ERROR;
                }

                const cap_rights = st.rightsFromWord(syscall.getSyscallArg(4, buffer));
                const capData = syscall.getSyscallArg(5, buffer);
                const srcCap = objecttype.maskCapRights(cap_rights, srcSlot.cap);
                const dc_ret = objecttype.deriveCap(srcSlot, objecttype.updateCapData(false, capData, srcCap));
                if (dc_ret.status != .EXCEPTION_NONE) {
                    io.userError(@src(), "Error deriving cap for CNode Mint operation.", .{});
                    return dc_ret.status;
                }
                newCap = dc_ret.cap;
                isMove = false;
            },
            label(L.CNodeMove) => {
                newCap = srcSlot.cap;
                isMove = true;
            },
            label(L.CNodeMutate) => {
                if (length < 5) {
                    io.userError(@src(), "CNode Mutate: Truncated message.", .{});
                    f.current_syscall_error.type = f.seL4_TruncatedMessage;
                    return .EXCEPTION_SYSCALL_ERROR;
                }

                const capData = syscall.getSyscallArg(4, buffer);
                newCap = objecttype.updateCapData(true, capData, srcSlot.cap);
                isMove = true;
            },
            else => {
                std.debug.assert(false);
                return .EXCEPTION_NONE;
            },
        }

        if (newCap.get_capType() == .null_cap) {
            io.userError(@src(), "CNode Copy/Mint/Move/Mutate: Mutated cap would be invalid.", .{});
            f.current_syscall_error.type = f.seL4_IllegalOperation;
            return .EXCEPTION_SYSCALL_ERROR;
        }

        thread.setThreadState(ks.NODE_STATE().ksCurThread, st.ThreadState_Restart);
        if (isMove) {
            return invokeCNodeMove(newCap, srcSlot, destSlot);
        } else {
            return invokeCNodeInsert(newCap, srcSlot, destSlot);
        }
    }

    if (invLabel == label(L.CNodeRevoke)) {
        thread.setThreadState(ks.NODE_STATE().ksCurThread, st.ThreadState_Restart);
        return invokeCNodeRevoke(destSlot);
    }

    if (invLabel == label(L.CNodeDelete)) {
        thread.setThreadState(ks.NODE_STATE().ksCurThread, st.ThreadState_Restart);
        return invokeCNodeDelete(destSlot);
    }

    if (invLabel == label(L.CNodeSaveCaller)) {
        const status = ensureEmptySlot(destSlot);
        if (status != .EXCEPTION_NONE) {
            io.userError(@src(), "CNode SaveCaller: Destination slot not empty.", .{});
            return status;
        }

        thread.setThreadState(ks.NODE_STATE().ksCurThread, st.ThreadState_Restart);
        return invokeCNodeSaveCaller(destSlot);
    }

    if (invLabel == label(L.CNodeCancelBadgedSends)) {
        const destCap = destSlot.cap;

        if (!objecttype.hasCancelSendRights(destCap)) {
            io.userError(@src(), "CNode CancelBadgedSends: Target cap invalid.", .{});
            f.current_syscall_error.type = f.seL4_IllegalOperation;
            return .EXCEPTION_SYSCALL_ERROR;
        }
        thread.setThreadState(ks.NODE_STATE().ksCurThread, st.ThreadState_Restart);
        return invokeCNodeCancelBadgedSends(destCap);
    }

    if (invLabel == label(L.CNodeRotate)) {
        if (length < 8 or tcbo.current_extra_caps.excaprefs[0] == null or
            tcbo.current_extra_caps.excaprefs[1] == null)
        {
            f.current_syscall_error.type = f.seL4_TruncatedMessage;
            return .EXCEPTION_SYSCALL_ERROR;
        }
        const pivotNewData = syscall.getSyscallArg(2, buffer);
        const pivotIndex = syscall.getSyscallArg(3, buffer);
        const pivotDepth = syscall.getSyscallArg(4, buffer);
        const srcNewData = syscall.getSyscallArg(5, buffer);
        const srcIndex = syscall.getSyscallArg(6, buffer);
        const srcDepth = syscall.getSyscallArg(7, buffer);

        const pivotRoot = tcbo.current_extra_caps.excaprefs[0].?.cap;
        const srcRoot = tcbo.current_extra_caps.excaprefs[1].?.cap;

        lu_ret = cspace.lookupSourceSlot(srcRoot, srcIndex, srcDepth);
        if (lu_ret.status != .EXCEPTION_NONE) {
            return lu_ret.status;
        }
        const srcSlot = lu_ret.slot.?;

        lu_ret = cspace.lookupPivotSlot(pivotRoot, pivotIndex, pivotDepth);
        if (lu_ret.status != .EXCEPTION_NONE) {
            return lu_ret.status;
        }
        const pivotSlot = lu_ret.slot.?;

        if (pivotSlot == srcSlot or pivotSlot == destSlot) {
            io.userError(@src(), "CNode Rotate: Pivot slot the same as source or dest slot.", .{});
            f.current_syscall_error.type = f.seL4_IllegalOperation;
            return .EXCEPTION_SYSCALL_ERROR;
        }

        if (srcSlot != destSlot) {
            const status = ensureEmptySlot(destSlot);
            if (status != .EXCEPTION_NONE) {
                return status;
            }
        }

        if (srcSlot.cap.get_capType() == .null_cap) {
            f.current_syscall_error.type = f.seL4_FailedLookup;
            f.current_syscall_error.failedLookupWasSource = true;
            f.current_lookup_fault = s.lookup_fault_t.missing_capability_new(srcDepth);
            return .EXCEPTION_SYSCALL_ERROR;
        }

        if (pivotSlot.cap.get_capType() == .null_cap) {
            f.current_syscall_error.type = f.seL4_FailedLookup;
            f.current_syscall_error.failedLookupWasSource = false;
            f.current_lookup_fault = s.lookup_fault_t.missing_capability_new(pivotDepth);
            return .EXCEPTION_SYSCALL_ERROR;
        }

        const newSrcCap = objecttype.updateCapData(true, srcNewData, srcSlot.cap);
        const newPivotCap = objecttype.updateCapData(true, pivotNewData, pivotSlot.cap);

        if (newSrcCap.get_capType() == .null_cap) {
            io.userError(@src(), "CNode Rotate: Source cap invalid.", .{});
            f.current_syscall_error.type = f.seL4_IllegalOperation;
            return .EXCEPTION_SYSCALL_ERROR;
        }

        if (newPivotCap.get_capType() == .null_cap) {
            io.userError(@src(), "CNode Rotate: Pivot cap invalid.", .{});
            f.current_syscall_error.type = f.seL4_IllegalOperation;
            return .EXCEPTION_SYSCALL_ERROR;
        }

        thread.setThreadState(ks.NODE_STATE().ksCurThread, st.ThreadState_Restart);
        return invokeCNodeRotate(newSrcCap, newPivotCap, srcSlot, pivotSlot, destSlot);
    }

    return .EXCEPTION_NONE;
}

pub fn invokeCNodeRevoke(destSlot: *cte_t) f.exception_t {
    return cteRevoke(destSlot);
}

pub fn invokeCNodeDelete(destSlot: *cte_t) f.exception_t {
    return cteDelete(destSlot, true);
}

pub fn invokeCNodeCancelBadgedSends(cap: cap_t) f.exception_t {
    const badge = cap.endpoint_cap_get_capEPBadge();
    if (badge != 0) {
        const ep: *s.endpoint_t = @ptrFromInt(cap.endpoint_cap_get_capEPPtr());
        endpoint.cancelBadgedSends(ep, badge);
    }
    return .EXCEPTION_NONE;
}

pub fn invokeCNodeInsert(cap: cap_t, srcSlot: *cte_t, destSlot: *cte_t) f.exception_t {
    cteInsert(cap, srcSlot, destSlot);

    return .EXCEPTION_NONE;
}

pub fn invokeCNodeMove(cap: cap_t, srcSlot: *cte_t, destSlot: *cte_t) f.exception_t {
    cteMove(cap, srcSlot, destSlot);

    return .EXCEPTION_NONE;
}

pub fn invokeCNodeRotate(cap1: cap_t, cap2: cap_t, slot1: *cte_t, slot2: *cte_t, slot3: *cte_t) f.exception_t {
    if (slot1 == slot3) {
        cteSwap(cap1, slot1, cap2, slot2);
    } else {
        cteMove(cap2, slot2, slot3);
        cteMove(cap1, slot1, slot2);
    }

    return .EXCEPTION_NONE;
}

pub fn invokeCNodeSaveCaller(destSlot: *cte_t) f.exception_t {
    const srcSlot = st.TCB_PTR_CTE_PTR(ks.NODE_STATE().ksCurThread, st.tcbCaller);
    const cap = srcSlot.cap;

    switch (cap.get_capType()) {
        .null_cap => {
            io.userError(@src(), "CNode SaveCaller: Reply cap not present.", .{});
        },
        .reply_cap => {
            if (cap.reply_cap_get_capReplyMaster() == 0) {
                cteMove(cap, srcSlot, destSlot);
            }
        },
        else => @panic("caller capability must be null or reply"),
    }

    return .EXCEPTION_NONE;
}

/// If creating a child UntypedCap, don't allow new objects to be created in
/// the parent.
fn setUntypedCapAsFull(srcCap: cap_t, newCap: cap_t, srcSlot: *cte_t) void {
    if (srcCap.get_capType() == .untyped_cap and newCap.get_capType() == .untyped_cap) {
        if (srcCap.untyped_cap_get_capPtr() == newCap.untyped_cap_get_capPtr() and
            newCap.untyped_cap_get_capBlockSize() == srcCap.untyped_cap_get_capBlockSize())
        {
            srcSlot.cap.untyped_cap_ptr_set_capFreeIndex(st.MAX_FREE_INDEX(srcCap.untyped_cap_get_capBlockSize()));
        }
    }
}

pub fn cteInsert(newCap: cap_t, srcSlot: *cte_t, destSlot: *cte_t) void {
    const srcMDB = srcSlot.cteMDBNode;
    const srcCap = srcSlot.cap;

    const newCapIsRevocable: t.word_t = @intFromBool(objecttype.isCapRevocable(newCap, srcCap));

    var newMDB = srcMDB.set_mdbPrev(st.CTE_REF(srcSlot));
    newMDB = newMDB.set_mdbRevocable(newCapIsRevocable);
    newMDB = newMDB.set_mdbFirstBadged(newCapIsRevocable);

    // Haskell error: "cteInsert to non-empty destination"
    std.debug.assert(destSlot.cap.get_capType() == .null_cap);
    // Haskell error: "cteInsert: mdb entry must be empty"
    std.debug.assert(destSlot.cteMDBNode.get_mdbNext() == 0 and destSlot.cteMDBNode.get_mdbPrev() == 0);

    // Prevent parent untyped cap from being used again if creating a child
    // untyped from it.
    setUntypedCapAsFull(srcCap, newCap, srcSlot);

    destSlot.cap = newCap;
    destSlot.cteMDBNode = newMDB;
    srcSlot.cteMDBNode.ptr_set_mdbNext(st.CTE_REF(destSlot));
    if (newMDB.get_mdbNext() != 0) {
        st.CTE_PTR(newMDB.get_mdbNext()).cteMDBNode.ptr_set_mdbPrev(st.CTE_REF(destSlot));
    }
}

pub fn cteMove(newCap: cap_t, srcSlot: *cte_t, destSlot: *cte_t) void {
    // Haskell error: "cteMove to non-empty destination"
    std.debug.assert(destSlot.cap.get_capType() == .null_cap);
    // Haskell error: "cteMove: mdb entry must be empty"
    std.debug.assert(destSlot.cteMDBNode.get_mdbNext() == 0 and destSlot.cteMDBNode.get_mdbPrev() == 0);

    const mdb = srcSlot.cteMDBNode;
    destSlot.cap = newCap;
    srcSlot.cap = cap_t.null_cap_new();
    destSlot.cteMDBNode = mdb;
    srcSlot.cteMDBNode = st.nullMDBNode;

    const prev_ptr = mdb.get_mdbPrev();
    if (prev_ptr != 0)
        st.CTE_PTR(prev_ptr).cteMDBNode.ptr_set_mdbNext(st.CTE_REF(destSlot));

    const next_ptr = mdb.get_mdbNext();
    if (next_ptr != 0)
        st.CTE_PTR(next_ptr).cteMDBNode.ptr_set_mdbPrev(st.CTE_REF(destSlot));
}

pub fn capSwapForDelete(slot1: *cte_t, slot2: *cte_t) void {
    if (slot1 == slot2) {
        return;
    }

    const cap1 = slot1.cap;
    const cap2 = slot2.cap;

    cteSwap(cap1, slot1, cap2, slot2);
}

pub fn cteSwap(cap1: cap_t, slot1: *cte_t, cap2: cap_t, slot2: *cte_t) void {
    slot1.cap = cap2;
    slot2.cap = cap1;

    const mdb1 = slot1.cteMDBNode;

    var prev_ptr = mdb1.get_mdbPrev();
    if (prev_ptr != 0)
        st.CTE_PTR(prev_ptr).cteMDBNode.ptr_set_mdbNext(st.CTE_REF(slot2));

    var next_ptr = mdb1.get_mdbNext();
    if (next_ptr != 0)
        st.CTE_PTR(next_ptr).cteMDBNode.ptr_set_mdbPrev(st.CTE_REF(slot2));

    // Read only now: slot2 may be a neighbour of slot1, updated just above.
    const mdb2 = slot2.cteMDBNode;
    slot1.cteMDBNode = mdb2;
    slot2.cteMDBNode = mdb1;

    prev_ptr = mdb2.get_mdbPrev();
    if (prev_ptr != 0)
        st.CTE_PTR(prev_ptr).cteMDBNode.ptr_set_mdbNext(st.CTE_REF(slot1));

    next_ptr = mdb2.get_mdbNext();
    if (next_ptr != 0)
        st.CTE_PTR(next_ptr).cteMDBNode.ptr_set_mdbPrev(st.CTE_REF(slot1));
}

pub fn cteRevoke(slot: *cte_t) f.exception_t {
    // There is no need to check for a NullCap as NullCaps are always
    // accompanied by null mdb pointers.
    var nextPtr = slot.cteMDBNode.get_mdbNext();
    while (nextPtr != 0 and isMDBParentOf(slot, st.CTE_PTR(nextPtr))) : (nextPtr = slot.cteMDBNode.get_mdbNext()) {
        var status = cteDelete(st.CTE_PTR(nextPtr), true);
        if (status != .EXCEPTION_NONE) {
            return status;
        }

        status = preemption.preemptionPoint();
        if (status != .EXCEPTION_NONE) {
            return status;
        }
    }

    return .EXCEPTION_NONE;
}

pub fn cteDelete(slot: *cte_t, exposed: bool) f.exception_t {
    const fs_ret = finaliseSlot(slot, exposed);
    if (fs_ret.status != .EXCEPTION_NONE) {
        return fs_ret.status;
    }

    if (exposed or fs_ret.success) {
        emptySlot(slot, fs_ret.cleanupInfo);
    }
    return .EXCEPTION_NONE;
}

fn emptySlot(slot: *cte_t, cleanupInfo: cap_t) void {
    if (slot.cap.get_capType() != .null_cap) {
        const mdbNode = slot.cteMDBNode;
        const prev = mdbNode.get_mdbPrev();
        const next = mdbNode.get_mdbNext();

        if (prev != 0) {
            st.CTE_PTR(prev).cteMDBNode.ptr_set_mdbNext(next);
        }
        if (next != 0) {
            st.CTE_PTR(next).cteMDBNode.ptr_set_mdbPrev(prev);
        }
        if (next != 0) {
            const nextMDB = &st.CTE_PTR(next).cteMDBNode;
            nextMDB.ptr_set_mdbFirstBadged(@intFromBool(nextMDB.get_mdbFirstBadged() != 0 or
                mdbNode.get_mdbFirstBadged() != 0));
        }
        slot.cap = cap_t.null_cap_new();
        slot.cteMDBNode = st.nullMDBNode;

        objecttype.postCapDeletion(cleanupInfo);
    }
}

fn capRemovable(cap: cap_t, slot: *cte_t) bool {
    switch (cap.get_capType()) {
        .null_cap => return true,
        .zombie_cap => {
            const n = st.cap_zombie_cap_get_capZombieNumber(cap);
            const z_slot = st.cap_zombie_cap_get_capZombiePtr(cap);
            return n == 0 or (n == 1 and st.CTE_REF(slot) == z_slot);
        },
        else => @panic("finaliseCap should only return Zombie or NullCap"),
    }
}

fn capCyclicZombie(cap: cap_t, slot: *cte_t) bool {
    return cap.get_capType() == .zombie_cap and
        st.cap_zombie_cap_get_capZombiePtr(cap) == st.CTE_REF(slot);
}

fn finaliseSlot(slot: *cte_t, immediate: bool) finaliseSlot_ret_t {
    var ret: finaliseSlot_ret_t = undefined;

    while (slot.cap.get_capType() != .null_cap) {
        const final = isFinalCapability(slot);
        const fc_ret = objecttype.finaliseCap(slot.cap, final, false);

        if (capRemovable(fc_ret.remainder, slot)) {
            ret.status = .EXCEPTION_NONE;
            ret.success = true;
            ret.cleanupInfo = fc_ret.cleanupInfo;
            return ret;
        }

        slot.cap = fc_ret.remainder;

        if (!immediate and capCyclicZombie(fc_ret.remainder, slot)) {
            ret.status = .EXCEPTION_NONE;
            ret.success = false;
            ret.cleanupInfo = fc_ret.cleanupInfo;
            return ret;
        }

        var status = reduceZombie(slot, immediate);
        if (status != .EXCEPTION_NONE) {
            ret.status = status;
            ret.success = false;
            ret.cleanupInfo = cap_t.null_cap_new();
            return ret;
        }

        status = preemption.preemptionPoint();
        if (status != .EXCEPTION_NONE) {
            ret.status = status;
            ret.success = false;
            ret.cleanupInfo = cap_t.null_cap_new();
            return ret;
        }
    }
    ret.status = .EXCEPTION_NONE;
    ret.success = true;
    ret.cleanupInfo = cap_t.null_cap_new();
    return ret;
}

fn reduceZombie(slot: *cte_t, immediate: bool) f.exception_t {
    std.debug.assert(slot.cap.get_capType() == .zombie_cap);
    const ptr = st.cap_zombie_cap_get_capZombiePtr(slot.cap);
    const n = st.cap_zombie_cap_get_capZombieNumber(slot.cap);
    const @"type" = slot.cap.zombie_cap_get_capZombieType();

    // Haskell error: "reduceZombie: expected unremovable zombie"
    std.debug.assert(0 < n);

    if (immediate) {
        const endSlot = st.CTE_PTR(ptr + (n - 1) * @sizeOf(cte_t));

        const status = cteDelete(endSlot, false);
        if (status != .EXCEPTION_NONE) {
            return status;
        }

        switch (slot.cap.get_capType()) {
            .null_cap => {},
            .zombie_cap => {
                const ptr2 = st.cap_zombie_cap_get_capZombiePtr(slot.cap);

                if (ptr == ptr2 and
                    st.cap_zombie_cap_get_capZombieNumber(slot.cap) == n and
                    slot.cap.zombie_cap_get_capZombieType() == @"type")
                {
                    std.debug.assert(endSlot.cap.get_capType() == .null_cap);
                    slot.cap = st.cap_zombie_cap_set_capZombieNumber(slot.cap, n - 1);
                } else {
                    // Haskell error: "Expected new Zombie to be self-referential."
                    std.debug.assert(ptr2 == st.CTE_REF(slot) and ptr != st.CTE_REF(slot));
                }
            },
            else => @panic("Expected recursion to result in Zombie."),
        }
    } else {
        // Haskell error: "Cyclic zombie passed to unexposed reduceZombie"
        std.debug.assert(ptr != st.CTE_REF(slot));

        if (st.CTE_PTR(ptr).cap.get_capType() == .zombie_cap) {
            // Haskell error: "Moving self-referential Zombie aside."
            std.debug.assert(ptr != st.cap_zombie_cap_get_capZombiePtr(st.CTE_PTR(ptr).cap));
        }

        capSwapForDelete(st.CTE_PTR(ptr), slot);
    }
    return .EXCEPTION_NONE;
}

pub fn cteDeleteOne(slot: *cte_t) void {
    const cap_type = slot.cap.get_capType();
    if (cap_type != .null_cap) {
        const final = isFinalCapability(slot);
        const fc_ret = objecttype.finaliseCap(slot.cap, final, true);
        // Haskell error: "cteDeleteOne: cap should be removable"
        std.debug.assert(capRemovable(fc_ret.remainder, slot) and
            fc_ret.cleanupInfo.get_capType() == .null_cap);
        emptySlot(slot, cap_t.null_cap_new());
    }
}

pub fn insertNewCap(parent: *cte_t, slot: *cte_t, cap: cap_t) void {
    const next = parent.cteMDBNode.get_mdbNext();
    slot.cap = cap;
    slot.cteMDBNode = st.mdb_node_t.new(next, 1, 1, st.CTE_REF(parent));
    if (next != 0) {
        st.CTE_PTR(next).cteMDBNode.ptr_set_mdbPrev(st.CTE_REF(slot));
    }
    parent.cteMDBNode.ptr_set_mdbNext(st.CTE_REF(slot));
}

pub fn setupReplyMaster(thread_: *tcb_t) void {
    const slot = st.TCB_PTR_CTE_PTR(thread_, st.tcbReply);
    if (slot.cap.get_capType() == .null_cap) {
        // Haskell asserts that no reply caps exist for this thread here.
        // This cannot be translated.
        slot.cap = cap_t.reply_cap_new(1, 1, st.TCB_REF(thread_));
        slot.cteMDBNode = st.nullMDBNode;
        slot.cteMDBNode.ptr_set_mdbRevocable(1);
        slot.cteMDBNode.ptr_set_mdbFirstBadged(1);
    }
}

pub fn isMDBParentOf(cte_a: *cte_t, cte_b: *cte_t) bool {
    if (cte_a.cteMDBNode.get_mdbRevocable() == 0) {
        return false;
    }
    if (!objecttype.sameRegionAs(cte_a.cap, cte_b.cap)) {
        return false;
    }
    // Arch caps first, which is easier in the proofs. Arch_isMDBParentOf
    // returns true if both caps are not architecture specific.
    if (!arch_ot.Arch_isMDBParentOf(cte_a.cap, cte_b.cap, cte_b.cteMDBNode.get_mdbFirstBadged() != 0)) {
        return false;
    }
    switch (cte_a.cap.get_capType()) {
        .endpoint_cap => {
            const badge = cte_a.cap.endpoint_cap_get_capEPBadge();
            if (badge == 0) {
                return true;
            }
            return (badge == cte_b.cap.endpoint_cap_get_capEPBadge()) and
                cte_b.cteMDBNode.get_mdbFirstBadged() == 0;
        },
        .notification_cap => {
            const badge = cte_a.cap.notification_cap_get_capNtfnBadge();
            if (badge == 0) {
                return true;
            }
            return (badge == cte_b.cap.notification_cap_get_capNtfnBadge()) and
                cte_b.cteMDBNode.get_mdbFirstBadged() == 0;
        },
        else => return true,
    }
}

pub fn ensureNoChildren(slot: *cte_t) f.exception_t {
    if (slot.cteMDBNode.get_mdbNext() != 0) {
        const next = st.CTE_PTR(slot.cteMDBNode.get_mdbNext());
        if (isMDBParentOf(slot, next)) {
            f.current_syscall_error.type = f.seL4_RevokeFirst;
            return .EXCEPTION_SYSCALL_ERROR;
        }
    }

    return .EXCEPTION_NONE;
}

pub fn ensureEmptySlot(slot: *cte_t) f.exception_t {
    if (slot.cap.get_capType() != .null_cap) {
        f.current_syscall_error.type = f.seL4_DeleteFirst;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    return .EXCEPTION_NONE;
}

pub fn isFinalCapability(cte: *cte_t) bool {
    const mdb = cte.cteMDBNode;
    var prevIsSameObject: bool = undefined;

    if (mdb.get_mdbPrev() == 0) {
        prevIsSameObject = false;
    } else {
        const prev = st.CTE_PTR(mdb.get_mdbPrev());
        prevIsSameObject = objecttype.sameObjectAs(prev.cap, cte.cap);
    }

    if (prevIsSameObject) {
        return false;
    } else {
        if (mdb.get_mdbNext() == 0) {
            return true;
        } else {
            const next = st.CTE_PTR(mdb.get_mdbNext());
            return !objecttype.sameObjectAs(cte.cap, next.cap);
        }
    }
}

pub fn slotCapLongRunningDelete(slot: *cte_t) bool {
    if (slot.cap.get_capType() == .null_cap) {
        return false;
    } else if (!isFinalCapability(slot)) {
        return false;
    }
    return switch (slot.cap.get_capType()) {
        .thread_cap, .zombie_cap, .cnode_cap => true,
        else => false,
    };
}

/// This implementation is specialised to the (current) limit of one cap
/// receive slot.
pub fn getReceiveSlots(thread_: *tcb_t, buffer: ?[*]t.word_t) ?*cte_t {
    const buf = buffer orelse return null;

    const ct = loadCapTransfer(buf);
    const cptr = ct.ctReceiveRoot;

    const luc_ret = cspace.lookupCap(thread_, cptr);
    if (luc_ret.status != .EXCEPTION_NONE) {
        return null;
    }
    const cnode = luc_ret.cap;

    const lus_ret = cspace.lookupTargetSlot(cnode, ct.ctReceiveIndex, ct.ctReceiveDepth);
    if (lus_ret.status != .EXCEPTION_NONE) {
        return null;
    }
    const slot = lus_ret.slot.?;

    if (slot.cap.get_capType() != .null_cap) {
        return null;
    }

    return slot;
}

pub fn loadCapTransfer(buffer: [*]t.word_t) st.cap_transfer_t {
    const offset = sel4.seL4_MsgMaxLength + sel4.seL4_MsgMaxExtraCaps + 2;
    return st.capTransferFromWords(buffer + offset);
}

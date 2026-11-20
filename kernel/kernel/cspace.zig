// SPDX-License-Identifier: GPL-2.0-only
//
// Capability lookup. Ported from seL4 src/kernel/cspace.c and
// include/kernel/cspace.h:
//   Copyright 2014, General Dynamics C4 Systems

const std = @import("std");
const t = @import("../types.zig");
const st = @import("../object/structures.zig");
const f = @import("../api/failures.zig");
const s = @import("structures");
const ks = @import("../model/statedata.zig");

const cap_t = st.cap_t;
const cte_t = st.cte_t;
const tcb_t = st.tcb_t;

pub const lookupCap_ret_t = struct { status: f.exception_t, cap: cap_t };
pub const lookupCapAndSlot_ret_t = struct { status: f.exception_t, cap: cap_t, slot: ?*cte_t };
pub const lookupSlot_raw_ret_t = struct { status: f.exception_t, slot: ?*cte_t };
pub const lookupSlot_ret_t = struct { status: f.exception_t, slot: ?*cte_t };
pub const resolveAddressBits_ret_t = struct { status: f.exception_t, slot: ?*cte_t, bitsRemaining: t.word_t };

pub fn lookupCap(thread: *tcb_t, cPtr: t.word_t) lookupCap_ret_t {
    const lu_ret = lookupSlot(thread, cPtr);
    if (lu_ret.status != .EXCEPTION_NONE) return .{ .status = lu_ret.status, .cap = cap_t.null_cap_new() };
    return .{ .status = .EXCEPTION_NONE, .cap = lu_ret.slot.?.cap };
}

pub fn lookupCapAndSlot(thread: *tcb_t, cPtr: t.word_t) lookupCapAndSlot_ret_t {
    const lu_ret = lookupSlot(thread, cPtr);
    if (lu_ret.status != .EXCEPTION_NONE) {
        return .{ .status = lu_ret.status, .slot = null, .cap = cap_t.null_cap_new() };
    }
    return .{ .status = .EXCEPTION_NONE, .slot = lu_ret.slot, .cap = lu_ret.slot.?.cap };
}

pub fn lookupSlot(thread: *tcb_t, capptr: t.word_t) lookupSlot_raw_ret_t {
    const threadRoot = st.TCB_PTR_CTE_PTR(thread, st.tcbCTable).cap;
    const res_ret = resolveAddressBits(threadRoot, capptr, t.seL4_WordBits);
    return .{ .status = res_ret.status, .slot = res_ret.slot };
}

pub fn lookupSlotForCNodeOp(isSource: bool, root: cap_t, capptr: t.word_t, depth: t.word_t) lookupSlot_ret_t {
    var ret: lookupSlot_ret_t = .{ .status = .EXCEPTION_NONE, .slot = null };

    if (root.get_capType() != .cnode_cap) {
        f.current_syscall_error.type = f.seL4_FailedLookup;
        f.current_syscall_error.failedLookupWasSource = isSource;
        f.current_lookup_fault = s.lookup_fault_t.invalid_root_new();
        ret.status = .EXCEPTION_SYSCALL_ERROR;
        return ret;
    }

    if (depth < 1 or t.seL4_WordBits < depth) {
        f.current_syscall_error.type = f.seL4_RangeError;
        f.current_syscall_error.rangeErrorMin = 1;
        f.current_syscall_error.rangeErrorMax = t.seL4_WordBits;
        ret.status = .EXCEPTION_SYSCALL_ERROR;
        return ret;
    }
    const res_ret = resolveAddressBits(root, capptr, depth);
    if (res_ret.status != .EXCEPTION_NONE) {
        f.current_syscall_error.type = f.seL4_FailedLookup;
        f.current_syscall_error.failedLookupWasSource = isSource;
        // current_lookup_fault will have been set by resolveAddressBits
        ret.status = .EXCEPTION_SYSCALL_ERROR;
        return ret;
    }

    if (res_ret.bitsRemaining != 0) {
        f.current_syscall_error.type = f.seL4_FailedLookup;
        f.current_syscall_error.failedLookupWasSource = isSource;
        f.current_lookup_fault = s.lookup_fault_t.depth_mismatch_new(0, res_ret.bitsRemaining);
        ret.status = .EXCEPTION_SYSCALL_ERROR;
        return ret;
    }

    ret.slot = res_ret.slot;
    ret.status = .EXCEPTION_NONE;
    return ret;
}

pub fn lookupSourceSlot(root: cap_t, capptr: t.word_t, depth: t.word_t) lookupSlot_ret_t {
    return lookupSlotForCNodeOp(true, root, capptr, depth);
}

pub fn lookupTargetSlot(root: cap_t, capptr: t.word_t, depth: t.word_t) lookupSlot_ret_t {
    return lookupSlotForCNodeOp(false, root, capptr, depth);
}

pub fn lookupPivotSlot(root: cap_t, capptr: t.word_t, depth: t.word_t) lookupSlot_ret_t {
    return lookupSlotForCNodeOp(true, root, capptr, depth);
}

pub fn resolveAddressBits(nodeCap_in: cap_t, capptr: t.word_t, n_bits_in: t.word_t) resolveAddressBits_ret_t {
    var nodeCap = nodeCap_in;
    var n_bits = n_bits_in;
    var ret: resolveAddressBits_ret_t = .{ .status = .EXCEPTION_NONE, .slot = null, .bitsRemaining = n_bits };

    if (nodeCap.get_capType() != .cnode_cap) {
        f.current_lookup_fault = s.lookup_fault_t.invalid_root_new();
        ret.status = .EXCEPTION_LOOKUP_FAULT;
        return ret;
    }

    while (true) {
        const radixBits = nodeCap.cnode_cap_get_capCNodeRadix();
        const guardBits = nodeCap.cnode_cap_get_capCNodeGuardSize();
        const levelBits = radixBits + guardBits;
        // Haskell error: "All CNodes must resolve bits"
        std.debug.assert(levelBits != 0);
        const capGuard = nodeCap.cnode_cap_get_capCNodeGuard();

        // The MASK(wordRadix) avoids shifting by wordBits when n_bits is
        // wordBits and guardBits is 0.
        const guard = (capptr >> @intCast((n_bits -% guardBits) & t.MASK(ks.wordRadix))) & t.MASK(guardBits);
        if (n_bits < guardBits or guard != capGuard) {
            f.current_lookup_fault = s.lookup_fault_t.guard_mismatch_new(capGuard, n_bits, guardBits);
            ret.status = .EXCEPTION_LOOKUP_FAULT;
            return ret;
        }
        if (n_bits < levelBits) {
            f.current_lookup_fault = s.lookup_fault_t.depth_mismatch_new(levelBits, n_bits);
            ret.status = .EXCEPTION_LOOKUP_FAULT;
            return ret;
        }

        const offset = (capptr >> @intCast(n_bits - levelBits)) & t.MASK(radixBits);
        const slot: *cte_t = @ptrFromInt(nodeCap.cnode_cap_get_capCNodePtr() + offset * @sizeOf(cte_t));

        if (n_bits == levelBits) {
            ret.status = .EXCEPTION_NONE;
            ret.slot = slot;
            ret.bitsRemaining = 0;
            return ret;
        }

        n_bits -= levelBits;
        nodeCap = slot.cap;

        if (nodeCap.get_capType() != .cnode_cap) {
            ret.status = .EXCEPTION_NONE;
            ret.slot = slot;
            ret.bitsRemaining = n_bits;
            return ret;
        }
    }
}

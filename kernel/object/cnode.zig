// SPDX-License-Identifier: GPL-2.0-only
//
// Capability derivation tree. Ported from seL4 src/object/cnode.c:
//   Copyright 2014, General Dynamics C4 Systems
//
// M3 scope: insertion, which the boot code uses. CNode invocations, moves,
// deletion and revocation come with M4.

const std = @import("std");
const config = @import("config");
const t = @import("../types.zig");
const st = @import("structures.zig");
const objecttype = @import("objecttype.zig");

const cap_t = st.cap_t;
const cte_t = st.cte_t;

comptime {
    if (config.kernel_mcs) @compileError("MCS is not ported");
}

/// Prevent a parent untyped cap from being used again if creating a child
/// untyped from it.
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

    setUntypedCapAsFull(srcCap, newCap, srcSlot);

    destSlot.cap = newCap;
    destSlot.cteMDBNode = newMDB;
    srcSlot.cteMDBNode.ptr_set_mdbNext(st.CTE_REF(destSlot));
    if (newMDB.get_mdbNext() != 0) {
        st.CTE_PTR(newMDB.get_mdbNext()).cteMDBNode.ptr_set_mdbPrev(st.CTE_REF(destSlot));
    }
}

pub fn setupReplyMaster(thread: *st.tcb_t) void {
    const slot = st.TCB_PTR_CTE_PTR(thread, st.tcbReply);
    if (slot.cap.get_capType() == .null_cap) {
        // Haskell asserts that no reply caps exist for this thread here.
        // This cannot be translated.
        slot.cap = cap_t.reply_cap_new(1, 1, st.TCB_REF(thread));
        slot.cteMDBNode = st.nullMDBNode;
        slot.cteMDBNode.ptr_set_mdbRevocable(1);
        slot.cteMDBNode.ptr_set_mdbFirstBadged(1);
    }
}

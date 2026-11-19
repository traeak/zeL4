// SPDX-License-Identifier: GPL-2.0-only
//
// Kernel object layouts. Ported from seL4 include/object/structures.h and
// include/arch/x86/arch/object/structures.h:
//   Copyright 2014, General Dynamics C4 Systems
//
// Layouts are checked against the reference kernel's debug info (pahole) in
// the comptime asserts below.

const std = @import("std");
const config = @import("config");
const s = @import("structures");
const t = @import("../types.zig");
const sel4 = @import("../api/sel4.zig");
const sd = @import("../arch/x86/model/statedata.zig");

pub const cap_t = s.cap_t;
pub const mdb_node_t = s.mdb_node_t;

// ---- IRQ, ASID, endpoint and notification states ----

pub const irq_state_t = t.word_t;
pub const IRQInactive: irq_state_t = 0;
pub const IRQSignal: irq_state_t = 1;
pub const IRQTimer: irq_state_t = 2;
pub const IRQIPI: irq_state_t = 3;
pub const IRQReserved: irq_state_t = if (config.enable_smp_support) 4 else 3;

pub const asidHighBits = sel4.seL4_NumASIDPoolsBits;
pub const asidLowBits = sel4.seL4_ASIDPoolIndexBits;

pub const EPState_Idle = 0;
pub const EPState_Send = 1;
pub const EPState_Recv = 2;

pub const NtfnState_Idle = 0;
pub const NtfnState_Waiting = 1;
pub const NtfnState_Active = 2;

// ---- capability table entries ----

pub const cte_t = extern struct {
    cap: cap_t,
    cteMDBNode: mdb_node_t,
};

pub const nullMDBNode: mdb_node_t = mdb_node_t.new(0, 0, 0, 0);

pub inline fn CTE_PTR(r: t.word_t) *cte_t {
    return @ptrFromInt(r);
}

pub inline fn CTE_REF(p: ?*const cte_t) t.word_t {
    return @intFromPtr(p);
}

/// Slot `i` of the CNode at `cnode` (seL4 SLOT_PTR).
pub inline fn SLOT_PTR(cnode: t.pptr_t, i: t.word_t) *cte_t {
    return @ptrFromInt(cnode + i * @sizeOf(cte_t));
}

// ---- thread states ----

pub const ThreadState_Inactive: t.word_t = 0;
pub const ThreadState_Running: t.word_t = 1;
pub const ThreadState_Restart: t.word_t = 2;
pub const ThreadState_BlockedOnReceive: t.word_t = 3;
pub const ThreadState_BlockedOnSend: t.word_t = 4;
pub const ThreadState_BlockedOnReply: t.word_t = 5;
pub const ThreadState_BlockedOnNotification: t.word_t = 6;
pub const ThreadState_RunningVM: t.word_t = 7; // only with CONFIG_VTX
pub const ThreadState_IdleThreadState: t.word_t = if (config.vtx) 8 else 7;

// ---- TCBs ----

comptime {
    if (config.kernel_mcs) @compileError("MCS is not ported");
}

/// Slots of the CNode at the start of every TCB object (non-MCS).
pub const tcbCTable = 0;
pub const tcbVTable = 1;
pub const tcbReply = 2;
pub const tcbCaller = 3;
pub const tcbBuffer = 4;
pub const tcbCNodeEntries = 5;
/// x86 adds an EPT root slot with VT-x.
pub const tcbArchCNodeEntries = if (config.vtx) tcbCNodeEntries + 1 else tcbCNodeEntries;

/// A TCB object is two halves: CTEs (and, in debug builds, the debug_tcb_t)
/// in the first, the tcb_t in the second.
pub const TCB_SIZE_BITS = sel4.seL4_TCBBits - 1;
pub const TCB_CNODE_RADIX = 4;
pub const TCB_CNODE_SIZE_BITS = TCB_CNODE_RADIX + sel4.seL4_SlotBits;
pub const TCB_OFFSET = 1 << TCB_SIZE_BITS;

pub const dom_t = t.word_t;
pub const prio_t = t.word_t;

pub const tcb_t = extern struct {
    tcbArch: sd.arch_tcb_t,
    tcbState: s.thread_state_t,
    tcbFlags: t.word_t,
    tcbBoundNotification: ?*s.notification_t,
    tcbFault: s.seL4_Fault_t,
    tcbLookupFailure: s.lookup_fault_t,
    tcbDomain: dom_t,
    tcbMCP: prio_t,
    tcbPriority: prio_t,
    tcbTimeSlice: t.word_t,
    tcbFaultHandler: t.word_t,
    tcbIPCBuffer: t.word_t,
    tcbSchedNext: ?*tcb_t,
    tcbSchedPrev: ?*tcb_t,
    tcbEPNext: ?*tcb_t,
    tcbEPPrev: ?*tcb_t,
};

pub const tcb_queue_t = extern struct {
    head: ?*tcb_t,
    end: ?*tcb_t,
};

pub inline fn TCB_PTR(r: t.word_t) *tcb_t {
    return @ptrFromInt(r);
}

pub inline fn TCB_REF(p: *const tcb_t) t.word_t {
    return @intFromPtr(p);
}

/// Slot `i` of the CNode in the TCB object holding `p`.
pub inline fn TCB_PTR_CTE_PTR(p: *const tcb_t, i: t.word_t) *cte_t {
    return @ptrFromInt((@intFromPtr(p) & ~t.MASK(sel4.seL4_TCBBits)) + i * @sizeOf(cte_t));
}

/// Debug-build bookkeeping, after the TCB's CNode slots.
pub const debug_tcb_t = extern struct {
    tcbDebugNext: ?*tcb_t,
    tcbDebugPrev: ?*tcb_t,
    // followed by the thread name, filling the rest of the half
};

pub const TCB_NAME_LENGTH = TCB_OFFSET - tcbArchCNodeEntries * @sizeOf(cte_t) - @sizeOf(debug_tcb_t);

pub inline fn TCB_PTR_DEBUG_PTR(p: *const tcb_t) *debug_tcb_t {
    return @ptrCast(TCB_PTR_CTE_PTR(p, tcbArchCNodeEntries));
}

pub fn tcbName(p: *const tcb_t) *[TCB_NAME_LENGTH]u8 {
    return @ptrFromInt(@intFromPtr(TCB_PTR_DEBUG_PTR(p)) + @sizeOf(debug_tcb_t));
}

comptime {
    // Reference kernel: pahole -C tcb,cte,debug_tcb,tcb_queue.
    std.debug.assert(@sizeOf(cte_t) == 1 << sel4.seL4_SlotBits);
    std.debug.assert(@offsetOf(tcb_t, "tcbState") == 1024);
    std.debug.assert(@offsetOf(tcb_t, "tcbFlags") == 1048);
    std.debug.assert(@offsetOf(tcb_t, "tcbFault") == 1064);
    std.debug.assert(@offsetOf(tcb_t, "tcbDomain") == 1096);
    std.debug.assert(@offsetOf(tcb_t, "tcbTimeSlice") == 1120);
    std.debug.assert(@offsetOf(tcb_t, "tcbIPCBuffer") == 1136);
    std.debug.assert(@offsetOf(tcb_t, "tcbSchedNext") == 1144);
    std.debug.assert(@offsetOf(tcb_t, "tcbEPPrev") == 1168);
    std.debug.assert(@sizeOf(tcb_t) == 1176);
    std.debug.assert(@sizeOf(debug_tcb_t) == 16);
    std.debug.assert(@sizeOf(tcb_queue_t) == 16);
    // compile_asserts from structures.h
    std.debug.assert(TCB_CNODE_SIZE_BITS <= TCB_SIZE_BITS);
    std.debug.assert(1 << TCB_SIZE_BITS >= @sizeOf(tcb_t));
    std.debug.assert(1 << (TCB_SIZE_BITS - 1) < @sizeOf(tcb_t));
    std.debug.assert(@sizeOf(s.endpoint_t) == 1 << sel4.seL4_EndpointBits);
    std.debug.assert(@sizeOf(s.notification_t) == 1 << sel4.seL4_NotificationBits);
}

// ---- architecture-specific objects (x86_64) ----

/// Page-size codes in frame caps (seL4 vm_page_size_t).
pub const X86_SmallPage = 0;
pub const X86_LargePage = 1;
pub const X64_HugePage = 2;

/// Frame-cap mapping types.
pub const X86_MappingNone = 0;
pub const X86_MappingVSpace = 1;
pub const X86_MappingIOSpace = 2;
pub const X86_MappingEPT = 3;

/// vm_rights_t
pub const VMKernelOnly = 1;
pub const VMReadOnly = 2;
pub const VMReadWrite = 3;

pub const asid_t = t.word_t;
pub const asidInvalid: asid_t = 0;
pub const nASIDPools = 1 << asidHighBits;
pub const ASID_BITS = asidHighBits + asidLowBits;

pub inline fn ASID_LOW(a: asid_t) t.word_t {
    return a & t.MASK(asidLowBits);
}

pub inline fn ASID_HIGH(a: asid_t) t.word_t {
    return (a >> asidLowBits) & t.MASK(asidHighBits);
}

pub const asid_pool_t = extern struct {
    array: [1 << asidLowBits]s.asid_map_t,
};

comptime {
    std.debug.assert(@sizeOf(asid_pool_t) == 1 << sel4.seL4_ASIDPoolBits);
}

/// Odd cap types are architecture-specific.
pub inline fn isArchCap(cap: cap_t) bool {
    return @intFromEnum(cap.get_capType()) % 2 != 0;
}

/// The object a cap refers to (seL4 cap_get_capPtr), for the cap types the
/// boot code creates.
pub fn pptr_of_cap(cap: cap_t) t.pptr_t {
    return switch (cap.get_capType()) {
        .cnode_cap => cap.cnode_cap_get_capCNodePtr(),
        .pml4_cap => cap.pml4_cap_get_capPML4BasePtr(),
        .asid_pool_cap => cap.asid_pool_cap_get_capASIDPool(),
        .frame_cap => cap.frame_cap_get_capFBasePtr(),
        else => @panic("pptr_of_cap: cap type not handled yet"),
    };
}

/// Frame size in bits for a frame cap's capFSize (seL4 pageBitsForSize).
pub fn pageBitsForSize(pagesize: t.word_t) t.word_t {
    return switch (pagesize) {
        X86_SmallPage => sel4.seL4_PageBits,
        X86_LargePage => sel4.seL4_LargePageBits,
        X64_HugePage => sel4.seL4_HugePageBits,
        else => @panic("Invalid page size"),
    };
}

/// seL4 MAX_FREE_INDEX: an untyped's size in units of 2^seL4_MinUntypedBits.
pub inline fn MAX_FREE_INDEX(size_bits: t.word_t) t.word_t {
    return t.BIT(size_bits - sel4.seL4_MinUntypedBits);
}

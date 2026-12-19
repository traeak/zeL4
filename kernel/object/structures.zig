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
    /// cpu ID this thread is running on, 1 word (SMP only; no space on one
    /// core). Read it with tcbNode().
    tcbAffinity: if (config.enable_smp_support) t.word_t else [0]t.word_t,
    tcbSchedNext: ?*tcb_t,
    tcbSchedPrev: ?*tcb_t,
    tcbEPNext: ?*tcb_t,
    tcbEPPrev: ?*tcb_t,
};

pub const tcb_queue_t = extern struct {
    head: ?*tcb_t,
    end: ?*tcb_t,
};

/// The thread's node: SMP_TERNARY(tcb->tcbAffinity, 0).
pub inline fn tcbNode(p: *const tcb_t) t.word_t {
    return if (config.enable_smp_support) p.tcbAffinity else 0;
}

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
    // SMP has tcbAffinity (one word) before tcbSchedNext.
    const smp_word = if (config.enable_smp_support) 8 else 0;
    std.debug.assert(@offsetOf(tcb_t, "tcbAffinity") == 1144);
    std.debug.assert(@offsetOf(tcb_t, "tcbSchedNext") == 1144 + smp_word);
    std.debug.assert(@offsetOf(tcb_t, "tcbEPPrev") == 1168 + smp_word);
    std.debug.assert(@sizeOf(tcb_t) == 1176 + smp_word);
    std.debug.assert(@sizeOf(debug_tcb_t) == 16);
    std.debug.assert(@sizeOf(tcb_queue_t) == 16);
    // compile_asserts from structures.h
    std.debug.assert(TCB_CNODE_SIZE_BITS <= TCB_SIZE_BITS);
    std.debug.assert(@sizeOf(tcb_t) <= 1 << TCB_SIZE_BITS);
    std.debug.assert(1 << (TCB_SIZE_BITS - 1) < @sizeOf(tcb_t));
    std.debug.assert(@sizeOf(s.endpoint_t) == 1 << sel4.seL4_EndpointBits);
    std.debug.assert(@sizeOf(s.notification_t) == 1 << sel4.seL4_NotificationBits);
}

// ---- zombies (include/object/structures.h) ----

pub const ZombieType_ZombieTCB: t.word_t = t.BIT(6); // BIT(wordRadix)

pub inline fn ZombieType_ZombieCNode(n: t.word_t) t.word_t {
    return n & t.MASK(6); // MASK(wordRadix)
}

pub fn Zombie_new(number: t.word_t, @"type": t.word_t, ptr: t.word_t) cap_t {
    const mask: t.word_t = if (@"type" == ZombieType_ZombieTCB)
        t.MASK(TCB_CNODE_RADIX + 1)
    else
        t.MASK(@"type" + 1);
    return cap_t.zombie_cap_new((ptr & ~mask) | (number & mask), @"type");
}

pub fn cap_zombie_cap_get_capZombieBits(cap: cap_t) t.word_t {
    const @"type" = cap.zombie_cap_get_capZombieType();
    if (@"type" == ZombieType_ZombieTCB) return TCB_CNODE_RADIX;
    return ZombieType_ZombieCNode(@"type"); // cnode radix
}

pub fn cap_zombie_cap_get_capZombieNumber(cap: cap_t) t.word_t {
    const radix = cap_zombie_cap_get_capZombieBits(cap);
    return cap.zombie_cap_get_capZombieID() & t.MASK(radix + 1);
}

pub fn cap_zombie_cap_get_capZombiePtr(cap: cap_t) t.word_t {
    const radix = cap_zombie_cap_get_capZombieBits(cap);
    return cap.zombie_cap_get_capZombieID() & ~t.MASK(radix + 1);
}

pub fn cap_zombie_cap_set_capZombieNumber(cap: cap_t, n: t.word_t) cap_t {
    const radix = cap_zombie_cap_get_capZombieBits(cap);
    const ptr = cap.zombie_cap_get_capZombieID() & ~t.MASK(radix + 1);
    return cap.zombie_cap_set_capZombieID(ptr | (n & t.MASK(radix + 1)));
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
    return @backingInt(cap.get_capType()) % 2 != 0;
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

// ---- x86 cap helpers (include/arch/x86/arch/object/structures.h,
// include/arch/x86/arch/64/mode/object/structures.h and the vm_rights
// helpers of include/object/structures.h; no VT-x caps) ----

pub const vm_rights_t = t.word_t;

pub inline fn wordFromVMRights(vm_rights: vm_rights_t) t.word_t {
    return vm_rights;
}

pub inline fn vmRightsFromWord(w: t.word_t) vm_rights_t {
    return w;
}

pub inline fn vmAttributesFromWord(w: t.word_t) s.vm_attributes_t {
    return .{ .words = .{w} };
}

/// seL4 isVTableRoot (src/arch/x86/64/kernel/vspace.c).
pub fn isVTableRoot(cap: cap_t) bool {
    return cap.get_capType() == .pml4_cap;
}

pub fn cap_get_capMappedASID(cap: cap_t) asid_t {
    return switch (cap.get_capType()) {
        .pml4_cap => cap.pml4_cap_get_capPML4MappedASID(),
        .pdpt_cap => cap.pdpt_cap_get_capPDPTMappedASID(),
        .page_directory_cap => cap.page_directory_cap_get_capPDMappedASID(),
        else => @panic("Invalid arch cap type"),
    };
}

pub fn cap_get_modeCapSizeBits(cap: cap_t) t.word_t {
    return switch (cap.get_capType()) {
        .pml4_cap => sel4.seL4_PML4Bits,
        .pdpt_cap => sel4.seL4_PDPTBits,
        else => 0,
    };
}

pub fn cap_get_modeCapIsPhysical(cap: cap_t) bool {
    return switch (cap.get_capType()) {
        .pml4_cap, .pdpt_cap => true,
        else => false,
    };
}

pub fn cap_get_modeCapPtr(cap: cap_t) ?*anyopaque {
    return switch (cap.get_capType()) {
        .pml4_cap => @ptrFromInt(cap.pml4_cap_get_capPML4BasePtr()),
        .pdpt_cap => @ptrFromInt(cap.pdpt_cap_get_capPDPTBasePtr()),
        else => null,
    };
}

pub fn cap_get_archCapSizeBits(cap: cap_t) t.word_t {
    if (config.iommu) {
        switch (cap.get_capType()) {
            .io_space_cap => return 0,
            .io_page_table_cap => return sel4.seL4_IOPageTableBits,
            else => {},
        }
    }
    return switch (cap.get_capType()) {
        .frame_cap => pageBitsForSize(cap.frame_cap_get_capFSize()),
        .page_table_cap => sel4.seL4_PageTableBits,
        .page_directory_cap => sel4.seL4_PageDirBits,
        .io_port_cap => 0,
        .asid_control_cap => 0,
        .asid_pool_cap => sel4.seL4_ASIDPoolBits,
        else => cap_get_modeCapSizeBits(cap),
    };
}

pub fn cap_get_archCapIsPhysical(cap: cap_t) bool {
    if (config.iommu) {
        switch (cap.get_capType()) {
            .io_space_cap => return false,
            .io_page_table_cap => return true,
            else => {},
        }
    }
    return switch (cap.get_capType()) {
        .frame_cap => true,
        .page_table_cap => true,
        .page_directory_cap => true,
        .io_port_cap => false,
        .asid_control_cap => false,
        .asid_pool_cap => true,
        else => cap_get_modeCapIsPhysical(cap),
    };
}

pub fn cap_get_archCapPtr(cap: cap_t) ?*anyopaque {
    if (config.iommu) {
        switch (cap.get_capType()) {
            .io_space_cap => return null,
            .io_page_table_cap => return @ptrFromInt(cap.io_page_table_cap_get_capIOPTBasePtr()),
            else => {},
        }
    }
    return switch (cap.get_capType()) {
        .frame_cap => @ptrFromInt(cap.frame_cap_get_capFBasePtr()),
        .page_table_cap => @ptrFromInt(cap.page_table_cap_get_capPTBasePtr()),
        .page_directory_cap => @ptrFromInt(cap.page_directory_cap_get_capPDBasePtr()),
        .io_port_cap => null,
        .asid_control_cap => null,
        .asid_pool_cap => @ptrFromInt(cap.asid_pool_cap_get_capASIDPool()),
        else => cap_get_modeCapPtr(cap),
    };
}

pub fn Arch_isCapRevocable(derivedCap: cap_t, srcCap: cap_t) bool {
    return switch (derivedCap.get_capType()) {
        .io_port_cap => srcCap.get_capType() == .io_port_control_cap,
        else => false,
    };
}

/// seL4 MAX_FREE_INDEX: an untyped's size in units of 2^seL4_MinUntypedBits.
pub inline fn MAX_FREE_INDEX(size_bits: t.word_t) t.word_t {
    return t.BIT(size_bits - sel4.seL4_MinUntypedBits);
}

// ---- include/api/types.h inlines ----

pub const cap_transfer_t = struct {
    ctReceiveRoot: t.word_t,
    ctReceiveIndex: t.word_t,
    ctReceiveDepth: t.word_t,
};

pub const capTransferDataSize = 3;

pub inline fn rightsFromWord(w: t.word_t) @import("shared_types").seL4_CapRights_t {
    return .{ .words = .{w} };
}

pub inline fn wordFromRights(seL4_CapRights: @import("shared_types").seL4_CapRights_t) t.word_t {
    return seL4_CapRights.words[0] & t.MASK(sel4.seL4_CapRightsBits);
}

pub fn capTransferFromWords(wptr: [*]const t.word_t) cap_transfer_t {
    return .{
        .ctReceiveRoot = wptr[0],
        .ctReceiveIndex = wptr[1],
        .ctReceiveDepth = wptr[2],
    };
}

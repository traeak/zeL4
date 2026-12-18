// SPDX-License-Identifier: GPL-2.0-only
//
// x86 remote calls (SMP only). Ported from seL4 src/arch/x86/smp/ipi.c,
// include/arch/x86/arch/smp/ipi.h and include/arch/x86/arch/smp/ipi_inline.h:
//   Copyright 2020, Data61, CSIRO (ABN 41 687 119 230)
//
// Not ported: CONFIG_USE_LOGICAL_IDS (cluster addressing) and VT-x's calls.

const std = @import("std");
const config = @import("config");
const s = @import("structures");
const t = @import("../../../types.zig");
const hw = @import("../../../plat/pc99/hardware.zig");
const irq = @import("../../../plat/pc99/interrupt.zig");
const fpu = @import("../../../machine/fpu.zig");
const st = @import("../../../object/structures.zig");
const lock = @import("../../../smp/lock.zig");
const ipi = @import("../../../smp/ipi.zig");
const smp = @import("../64/model/smp.zig");
const mode_ipi = @import("../64/smp/ipi.zig");
const vspace = @import("../kernel/vspace.zig");
const m = @import("../machine.zig");

const word_t = t.word_t;

pub const IpiRemoteCall_t = enum(u32) {
    IpiRemoteCall_Stall,
    IpiRemoteCall_InvalidatePageStructureCacheASID,
    IpiRemoteCall_InvalidateTranslationSingle,
    IpiRemoteCall_InvalidateTranslationSingleASID,
    IpiRemoteCall_InvalidateTranslationAll,
    IpiRemoteCall_switchFpuOwner,
    IpiNumArchRemoteCall,
    /// The mode's calls (IpiModeRemoteCall_t) follow.
    _,
};

comptime {
    if (config.vtx) @compileError("VT-x's remote calls are not ported");
    if (config.use_logical_ids) @compileError("logical APIC IDs are not ported");
    // make sure all cpu IDs for number of core fit in bitwise word
    std.debug.assert(config.max_num_nodes <= t.seL4_WordBits);
}

pub fn handleRemoteCall(call: IpiRemoteCall_t, arg0: word_t, arg1: word_t, arg2: word_t, irqPath: bool) void {
    // we gets spurious irq_remote_call_ipi calls, e.g. when handling IPI
    // in lock while hardware IPI is pending. Guard against spurious IPIs!
    if (lock.clh_is_ipi_pending(smp.getCurrentCPUIndex())) {
        switch (call) {
            .IpiRemoteCall_Stall => ipi.ipiStallCoreCallback(irqPath),

            .IpiRemoteCall_InvalidatePageStructureCacheASID => vspace.invalidateLocalPageStructureCacheASID(arg0, arg1),

            .IpiRemoteCall_InvalidateTranslationSingle => vspace.invalidateLocalTranslationSingle(arg0),

            .IpiRemoteCall_InvalidateTranslationSingleASID => vspace.invalidateLocalTranslationSingleASID(arg0, arg1),

            .IpiRemoteCall_InvalidateTranslationAll => m.invalidateLocalTranslationAll(),

            .IpiRemoteCall_switchFpuOwner => fpu.switchLocalFpuOwner(@ptrFromInt(arg0)),

            else => mode_ipi.Mode_handleRemoteCall(@fromBackingInt(@backingInt(call)), arg0, arg1, arg2),
        }

        @atomicStore(word_t, &lock.big_kernel_lock.node[smp.getCurrentCPUIndex()].ipi, 0, .release);
        ipi.ipi_wait();
    }
}

pub fn ipi_send_mask(ipi_v: irq.irq_t, mask: word_t, isBlocking: bool) void {
    const interrupt_ipi = ipi_v + hw.IRQ_INT_OFFSET;

    ipi.generic_ipi_send_mask(interrupt_ipi, mask, isBlocking);
}

// ---- include/arch/x86/arch/smp/ipi_inline.h ----

pub inline fn doRemoteStall(cpu: word_t) void {
    ipi.doRemoteOp0Arg(.IpiRemoteCall_Stall, cpu);
}

pub inline fn doRemoteswitchFpuOwner(new_owner: ?*st.tcb_t, cpu: word_t) void {
    ipi.doRemoteOp1Arg(.IpiRemoteCall_switchFpuOwner, @intFromPtr(new_owner), cpu);
}

pub inline fn doRemoteInvalidatePageStructureCacheASID(root: t.paddr_t, asid: st.asid_t, mask: word_t) void {
    ipi.doRemoteMaskOp2Arg(.IpiRemoteCall_InvalidatePageStructureCacheASID, root, asid, mask);
}

pub inline fn doRemoteInvalidateTranslationSingle(vptr: t.vptr_t, mask: word_t) void {
    ipi.doRemoteMaskOp1Arg(.IpiRemoteCall_InvalidateTranslationSingle, vptr, mask);
}

pub inline fn doRemoteInvalidateTranslationSingleASID(vptr: t.vptr_t, asid: st.asid_t, mask: word_t) void {
    ipi.doRemoteMaskOp2Arg(.IpiRemoteCall_InvalidateTranslationSingleASID, vptr, asid, mask);
}

pub inline fn doRemoteInvalidateTranslationAll(mask: word_t) void {
    ipi.doRemoteMaskOp0Arg(.IpiRemoteCall_InvalidateTranslationAll, mask);
}

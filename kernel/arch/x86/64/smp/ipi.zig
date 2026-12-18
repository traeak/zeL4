// SPDX-License-Identifier: GPL-2.0-only
//
// x86_64 remote calls (SMP only). Ported from seL4 src/arch/x86/64/smp/ipi.c
// and include/arch/x86/arch/64/mode/smp/ipi.h:
//   Copyright 2020, Data61, CSIRO (ABN 41 687 119 230)
//
// Difference from upstream: the InvalidateASID call leaves an address space
// that is being deleted (see there).

const t = @import("../../../../types.zig");
const st = @import("../../../../object/structures.zig");
const ks = @import("../../../../model/statedata.zig");
const hw = @import("../../../../plat/pc99/hardware.zig");
const ipi = @import("../../../../smp/ipi.zig");
const arch_ipi = @import("../../smp/ipi.zig");
const vspace = @import("../../kernel/vspace.zig");

const word_t = t.word_t;

pub const IpiModeRemoteCall_t = enum(u32) {
    IpiRemoteCall_InvalidatePCID = @backingInt(arch_ipi.IpiRemoteCall_t.IpiNumArchRemoteCall),
    IpiRemoteCall_InvalidateASID,
    IpiNumModeRemoteCall,
    _,
};

inline fn remoteCall(call: IpiModeRemoteCall_t) arch_ipi.IpiRemoteCall_t {
    return @fromBackingInt(@backingInt(call));
}

pub fn Mode_handleRemoteCall(call: IpiModeRemoteCall_t, arg0: word_t, arg1: word_t, arg2: word_t) void {
    switch (call) {
        .IpiRemoteCall_InvalidatePCID => vspace.invalidateLocalPCID(arg0, arg1, arg2),

        .IpiRemoteCall_InvalidateASID => {
            const vspace_root: *vspace.vspace_root_t = @ptrFromInt(arg0);
            // zeL4: when the address space is being deleted, leave it.
            // Upstream only flushes here and calls setVMRoot on the deleting
            // core alone, so a thread running in it on this core runs on,
            // with page tables that can be freed and reused. If it stays
            // valid (flushPD, flushPDPT), setVMRoot changes nothing.
            if (hw.pptr_to_paddr(arg0) == vspace.getCurrentUserVSpaceRoot()) {
                vspace.setVMRoot(ks.NODE_STATE().ksCurThread);
            }
            vspace.invalidateLocalASID(vspace_root, arg1);
        },

        else => @panic("Invalid remote call"),
    }
}

pub inline fn doRemoteInvalidatePCID(type_: word_t, vaddr: word_t, asid: st.asid_t, mask: word_t) void {
    ipi.doRemoteMaskOp3Arg(remoteCall(.IpiRemoteCall_InvalidatePCID), type_, vaddr, asid, mask);
}

pub inline fn doRemoteInvalidateASID(vspace_root: *vspace.vspace_root_t, asid: st.asid_t, mask: word_t) void {
    ipi.doRemoteMaskOp2Arg(remoteCall(.IpiRemoteCall_InvalidateASID), @intFromPtr(vspace_root), asid, mask);
}

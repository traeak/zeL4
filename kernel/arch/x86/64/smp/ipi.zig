// SPDX-License-Identifier: GPL-2.0-only
//
// x86_64 remote calls (SMP only). Ported from seL4 src/arch/x86/64/smp/ipi.c
// and include/arch/x86/arch/64/mode/smp/ipi.h:
//   Copyright 2020, Data61, CSIRO (ABN 41 687 119 230)

const t = @import("../../../../types.zig");
const st = @import("../../../../object/structures.zig");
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

        .IpiRemoteCall_InvalidateASID => vspace.invalidateLocalASID(@ptrFromInt(arg0), arg1),

        else => @panic("Invalid remote call"),
    }
}

pub inline fn doRemoteInvalidatePCID(type_: word_t, vaddr: word_t, asid: st.asid_t, mask: word_t) void {
    ipi.doRemoteMaskOp3Arg(remoteCall(.IpiRemoteCall_InvalidatePCID), type_, vaddr, asid, mask);
}

pub inline fn doRemoteInvalidateASID(vspace_root: *vspace.vspace_root_t, asid: st.asid_t, mask: word_t) void {
    ipi.doRemoteMaskOp2Arg(remoteCall(.IpiRemoteCall_InvalidateASID), @intFromPtr(vspace_root), asid, mask);
}

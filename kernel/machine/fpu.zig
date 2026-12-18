// SPDX-License-Identifier: GPL-2.0-only
//
// FPU ownership. Ported from seL4 src/machine/fpu.c and
// include/machine/fpu.h:
//   Copyright 2020, Data61, CSIRO (ABN 41 687 119 230)
//
// The FPU is switched eagerly on thread switch (lazyFPURestore), unless the
// thread has seL4_TCBFlag_fpuDisabled, in which case FPU use faults.

const config = @import("config");
const sel4 = @import("../api/sel4.zig");
const st = @import("../object/structures.zig");
const ks = @import("../model/statedata.zig");
const afpu = @import("../arch/x86/machine/fpu.zig");
const ipi = @import("../arch/x86/smp/ipi.zig");

const tcb_t = st.tcb_t;

/// Switch the owner of the FPU on this core to `new_owner`.
pub fn switchLocalFpuOwner(new_owner: ?*tcb_t) void {
    afpu.enableFpu();
    if (ks.NODE_STATE().ksCurFPUOwner) |owner| afpu.saveFpuState(owner);
    if (new_owner) |owner| {
        afpu.loadFpuState(owner);
    } else {
        afpu.disableFpu();
    }
    ks.NODE_STATE().ksCurFPUOwner = new_owner;
}

pub fn switchFpuOwner(new_owner: ?*tcb_t, cpu: usize) void {
    if (config.enable_smp_support and cpu != ks.CURRENT_CPU_INDEX()) {
        ipi.doRemoteswitchFpuOwner(new_owner, cpu);
    } else {
        switchLocalFpuOwner(new_owner);
    }
}

/// Prepare for the deletion of `thread`.
pub fn fpuRelease(thread: *tcb_t) void {
    if (nativeThreadUsingFPU(thread)) switchFpuOwner(null, st.tcbNode(thread));
}

/// Whether `thread`'s state is the one in the FPU.
pub inline fn nativeThreadUsingFPU(thread: *const tcb_t) bool {
    return thread == ks.NODE_STATE_ON_CORE(st.tcbNode(thread)).ksCurFPUOwner;
}

pub inline fn lazyFPURestore(thread: *tcb_t) void {
    if (thread.tcbFlags & sel4.seL4_TCBFlag_fpuDisabled != 0) {
        afpu.disableFpu();
    } else if (nativeThreadUsingFPU(thread)) {
        afpu.enableFpu();
    } else {
        switchLocalFpuOwner(thread);
    }
}

comptime {
    if (!config.have_fpu) @compileError("only CONFIG_HAVE_FPU is ported");
}

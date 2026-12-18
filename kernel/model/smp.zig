// SPDX-License-Identifier: GPL-2.0-only
//
// Moving a thread to another node (SMP only). Ported from seL4
// src/model/smp.c (include/model/smp.h's ksSMP is in statedata.zig):
//   Copyright 2020, Data61, CSIRO (ABN 41 687 119 230)

const config = @import("config");
const t = @import("../types.zig");
const fpu = @import("../machine/fpu.zig");
const tcbo = @import("../object/tcb.zig");
const st = @import("../object/structures.zig");

pub fn migrateTCB(tcb: *st.tcb_t, new_core: t.word_t) void {
    if (new_core == tcb.tcbAffinity) {
        return;
    }
    if (config.debug_build) tcbo.tcbDebugRemove(tcb);
    // If the thread owns the FPU of the core it is currently running on (which
    // is not necessarily the core, that we are now running on), then release
    // that cores's FPU.
    if (config.have_fpu) fpu.fpuRelease(tcb);
    tcb.tcbAffinity = new_core;
    if (config.debug_build) tcbo.tcbDebugAppend(tcb);
}

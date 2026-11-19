// SPDX-License-Identifier: GPL-2.0-only
//
// Preemption points in long-running operations. Ported from seL4
// src/model/preemption.c and include/model/preemption.h:
//   Copyright 2014, General Dynamics C4 Systems

const config = @import("config");
const f = @import("../api/failures.zig");
const ks = @import("statedata.zig");
const irq = @import("../plat/pc99/interrupt.zig");

comptime {
    if (config.kernel_mcs) @compileError("MCS is not ported");
}

/// Possibly preempt the current thread to allow an interrupt to be handled.
pub fn preemptionPoint() f.exception_t {
    // Record that we have performed some work.
    ks.ksWorkUnitsCompleted +%= 1;

    // If we have performed a non-trivial amount of work since last time we
    // checked for preemption, and there is an interrupt pending, handle the
    // interrupt. Checking for pending IRQs on every call would be slow, as
    // callers tend to call us in a tight loop.
    if (ks.ksWorkUnitsCompleted >= config.max_num_work_units_per_preemption) {
        ks.ksWorkUnitsCompleted = 0;
        if (irq.isIRQPending()) {
            return .EXCEPTION_PREEMPTED;
        }
    }

    return .EXCEPTION_NONE;
}

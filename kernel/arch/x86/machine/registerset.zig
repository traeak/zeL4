// SPDX-License-Identifier: GPL-2.0-only
//
// x86 register sanitising. Ported from seL4 src/arch/x86/machine/registerset.c
// and include/arch/x86/arch/machine/cpu_registers.h (FLAGS_LOW, FLAGS_MASK):
//   Copyright 2020, Data61, CSIRO (ABN 41 687 119 230)
//
// Arch_initContext is in kernel/arch/x86/kernel/thread.zig.

const t = @import("../../../types.zig");
const sd = @import("../model/statedata.zig");
const m = @import("../machine.zig");
const mode = @import("../64/machine/registerset.zig");

pub const register_t = mode.register_t;

/// Bits in the FLAGS register that must be low.
const FLAGS_LOW: t.word_t = t.BIT(3) | t.BIT(5);
/// Only the first 12 bits of FLAGS are used, the rest should be zero.
const FLAGS_MASK: t.word_t = t.MASK(12);

/// Sanitise a register value a user supplied for another thread's context
/// (user-controlled: must never let a thread get privileged or
/// non-canonical state).
pub fn sanitiseRegister(reg: register_t, v_in: t.word_t, archInfo: bool) t.word_t {
    _ = archInfo;
    // First perform any mode specific sanitization
    var v = mode.Mode_sanitiseRegister(reg, v_in);
    if (reg == sd.FLAGS) {
        // Set architecturally defined high and low bits
        v |= m.FLAGS_HIGH;
        v &= ~FLAGS_LOW;
        // require user to have interrupts and no traps
        v |= m.FLAGS_IF;
        v &= ~m.FLAGS_TF;
        // remove any other bits that shouldn't be set
        v &= FLAGS_MASK;
    }
    return v;
}

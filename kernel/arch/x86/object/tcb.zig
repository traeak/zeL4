// SPDX-License-Identifier: GPL-2.0-only
//
// x86 TCB register transfer hooks. Ported from seL4 src/arch/x86/object/tcb.c:
//   Copyright 2014, General Dynamics C4 Systems

const t = @import("../../../types.zig");
const f = @import("../../../api/failures.zig");
const st = @import("../../../object/structures.zig");

const tcb_t = st.tcb_t;

pub fn Arch_decodeTransfer(flags: t.word_t) t.word_t {
    _ = flags;
    return 0;
}

pub fn Arch_performTransfer(arch: t.word_t, tcb_src: *tcb_t, tcb_dest: *tcb_t) f.exception_t {
    _ = arch;
    _ = tcb_src;
    _ = tcb_dest;
    return .EXCEPTION_NONE;
}

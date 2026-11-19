// SPDX-License-Identifier: GPL-2.0-only
//
// Fault message register tables. Ported from seL4 src/machine/registerset.c
// and include/machine/registerset.h:
//   Copyright 2014, General Dynamics C4 Systems
//   Copyright 2020, Data61, CSIRO (ABN 41 687 119 230)

const sd = @import("../arch/x86/model/statedata.zig");
const mode = @import("../arch/x86/64/machine/registerset.zig");

pub const register_t = mode.register_t;

/// MessageID_t
pub const MessageID_t = usize;
pub const MessageID_Syscall: MessageID_t = 0;
pub const MessageID_Exception: MessageID_t = 1;

pub const MAX_MSG_SIZE = @max(mode.n_syscallMessage, mode.n_exceptionMessage);

fn padded(comptime msg: []const register_t) [MAX_MSG_SIZE]register_t {
    // Unnamed entries are zero, as in the C initialiser.
    var r: [MAX_MSG_SIZE]register_t = @splat(0);
    for (msg, 0..) |reg, i| r[i] = reg;
    return r;
}

pub const fault_messages = [_][MAX_MSG_SIZE]register_t{
    padded(&mode.SYSCALL_MESSAGE),
    padded(&mode.EXCEPTION_MESSAGE),
};

pub const setRegister = sd.setRegister;
pub const getRegister = sd.getRegister;

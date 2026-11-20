// SPDX-License-Identifier: GPL-2.0-only
//
// x86_64 message and frame register lists. Ported from seL4
// src/arch/x86/64/machine/registerset.c and
// include/arch/x86/arch/64/mode/machine/registerset.h:
//   Copyright 2020, Data61, CSIRO (ABN 41 687 119 230)
//
// The register indices (enum _register) and Mode_initContext are already in
// kernel/arch/x86/model/statedata.zig and kernel/arch/x86/kernel/thread.zig.

const std = @import("std");
const t = @import("../../../../types.zig");
const sel4 = @import("../../../../api/sel4.zig");
const sd = @import("../../model/statedata.zig");

/// seL4 register_t: an index into user_context_t.registers.
pub const register_t = usize;

// enum messageSizes
pub const n_msgRegisters = sel4.seL4_FastMessageRegisters;
pub const n_frameRegisters = 18;
pub const n_gpRegisters = 2;
pub const n_exceptionMessage = 3;
pub const n_syscallMessage = 18;

/// SYSCALL_MESSAGE, indexed by seL4_UnknownSyscall_*.
pub const SYSCALL_MESSAGE = [n_syscallMessage]register_t{
    sd.RAX, sd.RBX,     sd.RCX, sd.RDX,   sd.RSI, sd.RDI, sd.RBP,
    sd.R8,  sd.R9,      sd.R10, sd.R11,   sd.R12, sd.R13, sd.R14,
    sd.R15, sd.FaultIP, sd.RSP, sd.FLAGS,
};

/// EXCEPTION_MESSAGE, indexed by seL4_UserException_*.
pub const EXCEPTION_MESSAGE = [n_exceptionMessage]register_t{ sd.FaultIP, sd.RSP, sd.FLAGS };

pub const msgRegisters = [_]register_t{ sd.R10, sd.R8, sd.R9, sd.R15 };

pub const frameRegisters = [_]register_t{
    sd.FaultIP, sd.RSP, sd.FLAGS, sd.RAX, sd.RBX, sd.RCX, sd.RDX, sd.RSI, sd.RDI, sd.RBP,
    sd.R8,      sd.R9,  sd.R10,   sd.R11, sd.R12, sd.R13, sd.R14, sd.R15,
};

pub const gpRegisters = [_]register_t{ sd.FS_BASE, sd.GS_BASE };

comptime {
    std.debug.assert(msgRegisters.len == n_msgRegisters);
    std.debug.assert(frameRegisters.len == n_frameRegisters);
    std.debug.assert(gpRegisters.len == n_gpRegisters);
    // consistency with libsel4 (src/api/faults.c)
    std.debug.assert(n_syscallMessage == sel4.seL4_UnknownSyscall_Syscall);
    std.debug.assert(n_exceptionMessage == sel4.seL4_UserException_Number);
    std.debug.assert(n_exceptionMessage + 1 == sel4.seL4_UserException_Code);
    std.debug.assert(sel4.seL4_UnknownSyscall_FLAGS == 17 and sel4.seL4_UserException_FLAGS == 2);
}

pub fn Mode_sanitiseRegister(reg: register_t, v_in: t.word_t) t.word_t {
    var v = v_in;
    if (reg == sd.FaultIP or reg == sd.NextIP or reg == sd.FS_BASE or reg == sd.GS_BASE) {
        // ensure instruction address is canonical
        if (0x00007fffffffffff < v and v < 0xffff800000000000) {
            // no way to guess what the user wanted so give them zero
            v = 0;
        }
    }
    return v;
}

// SPDX-License-Identifier: GPL-2.0-only
//
// Fault messages and fault replies. Ported from seL4 src/api/faults.c and
// include/api/faults.h (non-MCS, no hardware debug API):
//   Copyright 2020, Data61, CSIRO (ABN 41 687 119 230)
//
// The current_fault/current_lookup_fault globals are in kernel/api/failures.zig.

const std = @import("std");
const s = @import("structures");
const t = @import("../types.zig");
const sel4 = @import("sel4.zig");
const st = @import("../object/structures.zig");
const tcbo = @import("../object/tcb.zig");
const rs = @import("../machine/registerset.zig");
const sd = @import("../arch/x86/model/statedata.zig");
const mode = @import("../arch/x86/64/machine/registerset.zig");
const ars = @import("../arch/x86/machine/registerset.zig");
const athread = @import("../arch/x86/kernel/thread.zig");
const afaults = @import("../arch/x86/api/faults.zig");
const vspace = @import("../arch/x86/kernel/vspace.zig");

const tcb_t = st.tcb_t;
const word_t = t.word_t;
const setMR = tcbo.setMR;

comptime {
    // consistency with libsel4
    std.debug.assert(@intFromEnum(s.lookup_fault_tag_t.invalid_root) + 1 == sel4.seL4_InvalidRoot);
    std.debug.assert(@intFromEnum(s.lookup_fault_tag_t.missing_capability) + 1 == sel4.seL4_MissingCapability);
    std.debug.assert(@intFromEnum(s.lookup_fault_tag_t.depth_mismatch) + 1 == sel4.seL4_DepthMismatch);
    std.debug.assert(@intFromEnum(s.lookup_fault_tag_t.guard_mismatch) + 1 == sel4.seL4_GuardMismatch);
}

pub fn setMRs_lookup_failure(receiver: *tcb_t, receiveIPCBuffer: ?[*]word_t, luf: s.lookup_fault_t, offset: word_t) word_t {
    const lufType = luf.get_lufType();
    const i = setMR(receiver, receiveIPCBuffer, offset, @intFromEnum(lufType) + 1);

    // check constants match libsel4
    if (offset == sel4.seL4_CapFault_LookupFailureType) {
        std.debug.assert(offset + 1 == sel4.seL4_CapFault_BitsLeft);
        std.debug.assert(offset + 2 == sel4.seL4_CapFault_DepthMismatch_BitsFound);
        std.debug.assert(offset + 2 == sel4.seL4_CapFault_GuardMismatch_GuardFound);
        std.debug.assert(offset + 3 == sel4.seL4_CapFault_GuardMismatch_BitsFound);
    } else {
        std.debug.assert(offset == 1);
    }

    switch (lufType) {
        .invalid_root => return i,
        .missing_capability => return setMR(receiver, receiveIPCBuffer, offset + 1, luf.missing_capability_get_bitsLeft()),
        .depth_mismatch => {
            _ = setMR(receiver, receiveIPCBuffer, offset + 1, luf.depth_mismatch_get_bitsLeft());
            return setMR(receiver, receiveIPCBuffer, offset + 2, luf.depth_mismatch_get_bitsFound());
        },
        .guard_mismatch => {
            _ = setMR(receiver, receiveIPCBuffer, offset + 1, luf.guard_mismatch_get_bitsLeft());
            _ = setMR(receiver, receiveIPCBuffer, offset + 2, luf.guard_mismatch_get_guardFound());
            return setMR(receiver, receiveIPCBuffer, offset + 3, luf.guard_mismatch_get_bitsFound());
        },
        else => @panic("Invalid lookup failure"),
    }
}

/// Copy a fault handler's reply into the faulting thread's registers,
/// sanitised (the values are user-controlled).
fn copyMRsFaultReply(sender: *tcb_t, receiver: *tcb_t, id: rs.MessageID_t, length: word_t) void {
    const archInfo = athread.Arch_getSanitiseRegisterInfo(receiver);

    var i: word_t = 0;
    while (i < @min(length, mode.n_msgRegisters)) : (i += 1) {
        const r = rs.fault_messages[id][i];
        const v = rs.getRegister(sender, mode.msgRegisters[i]);
        rs.setRegister(receiver, r, ars.sanitiseRegister(r, v, archInfo));
    }

    if (i < length) {
        if (vspace.lookupIPCBuffer(false, sender)) |sendBuf| {
            while (i < length) : (i += 1) {
                const r = rs.fault_messages[id][i];
                const v = sendBuf[i + 1];
                rs.setRegister(receiver, r, ars.sanitiseRegister(r, v, archInfo));
            }
        }
    }
}

fn copyMRsFault(sender: *tcb_t, receiver: *tcb_t, id: rs.MessageID_t, length: word_t, receiveIPCBuffer: ?[*]word_t) void {
    var i: word_t = 0;
    while (i < @min(length, mode.n_msgRegisters)) : (i += 1) {
        rs.setRegister(receiver, mode.msgRegisters[i], rs.getRegister(sender, rs.fault_messages[id][i]));
    }

    if (receiveIPCBuffer) |buf| {
        while (i < length) : (i += 1) {
            buf[i + 1] = rs.getRegister(sender, rs.fault_messages[id][i]);
        }
    }
}

/// Whether the faulting thread `receiver` restarts after `sender`'s reply.
pub fn handleFaultReply(receiver: *tcb_t, sender: *tcb_t) bool {
    // These lookups are moved inward from doReplyTransfer
    const tag = sel4.messageInfoFromWord(rs.getRegister(sender, sd.msgInfoRegister));
    const label = tag.get_label();
    const length = tag.get_length();
    const fault = receiver.tcbFault;

    switch (fault.get_seL4_FaultType()) {
        .CapFault => return true,
        .UnknownSyscall => {
            copyMRsFaultReply(sender, receiver, rs.MessageID_Syscall, @min(length, mode.n_syscallMessage));
            return label == 0;
        },
        .UserException => {
            copyMRsFaultReply(sender, receiver, rs.MessageID_Exception, @min(length, mode.n_exceptionMessage));
            return label == 0;
        },
        else => return afaults.Arch_handleFaultReply(receiver, sender, @intFromEnum(fault.get_seL4_FaultType())),
    }
}

pub fn setMRs_fault(sender: *tcb_t, receiver: *tcb_t, receiveIPCBuffer: ?[*]word_t) word_t {
    switch (sender.tcbFault.get_seL4_FaultType()) {
        .CapFault => {
            _ = setMR(receiver, receiveIPCBuffer, sel4.seL4_CapFault_IP, athread.getRestartPC(sender));
            _ = setMR(receiver, receiveIPCBuffer, sel4.seL4_CapFault_Addr, sender.tcbFault.CapFault_get_address());
            _ = setMR(receiver, receiveIPCBuffer, sel4.seL4_CapFault_InRecvPhase, sender.tcbFault.CapFault_get_inReceivePhase());
            return setMRs_lookup_failure(receiver, receiveIPCBuffer, sender.tcbLookupFailure, sel4.seL4_CapFault_LookupFailureType);
        },
        .UnknownSyscall => {
            copyMRsFault(sender, receiver, rs.MessageID_Syscall, mode.n_syscallMessage, receiveIPCBuffer);
            return setMR(receiver, receiveIPCBuffer, mode.n_syscallMessage, sender.tcbFault.UnknownSyscall_get_syscallNumber());
        },
        .UserException => {
            copyMRsFault(sender, receiver, rs.MessageID_Exception, mode.n_exceptionMessage, receiveIPCBuffer);
            _ = setMR(receiver, receiveIPCBuffer, mode.n_exceptionMessage, sender.tcbFault.UserException_get_number());
            return setMR(receiver, receiveIPCBuffer, mode.n_exceptionMessage + 1, sender.tcbFault.UserException_get_code());
        },
        else => return afaults.Arch_setMRs_fault(sender, receiver, receiveIPCBuffer, @intFromEnum(sender.tcbFault.get_seL4_FaultType())),
    }
}

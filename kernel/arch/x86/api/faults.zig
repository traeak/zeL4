// SPDX-License-Identifier: GPL-2.0-only
//
// x86 fault messages. Ported from seL4 src/arch/x86/api/faults.c:
//   Copyright 2020, Data61, CSIRO (ABN 41 687 119 230)
//
// handleKernelException (also in faults.c) is in kernel/arch/x86/64/c_traps.zig.

const s = @import("structures");
const t = @import("../../../types.zig");
const sel4 = @import("../../../api/sel4.zig");
const st = @import("../../../object/structures.zig");
const tcbo = @import("../../../object/tcb.zig");
const athread = @import("../kernel/thread.zig");

const tcb_t = st.tcb_t;

pub fn Arch_handleFaultReply(receiver: *tcb_t, sender: *tcb_t, faultType: t.word_t) bool {
    _ = receiver;
    _ = sender;
    switch (faultType) {
        @intFromEnum(s.seL4_Fault_tag_t.VMFault) => return true,
        else => @panic("Invalid fault"),
    }
}

pub fn Arch_setMRs_fault(sender: *tcb_t, receiver: *tcb_t, receiveIPCBuffer: ?[*]t.word_t, faultType: t.word_t) t.word_t {
    switch (faultType) {
        @intFromEnum(s.seL4_Fault_tag_t.VMFault) => {
            _ = tcbo.setMR(receiver, receiveIPCBuffer, sel4.seL4_VMFault_IP, athread.getRestartPC(sender));
            _ = tcbo.setMR(receiver, receiveIPCBuffer, sel4.seL4_VMFault_Addr, sender.tcbFault.VMFault_get_address());
            _ = tcbo.setMR(receiver, receiveIPCBuffer, sel4.seL4_VMFault_PrefetchFault, sender.tcbFault.VMFault_get_instructionFault());
            return tcbo.setMR(receiver, receiveIPCBuffer, sel4.seL4_VMFault_FSR, sender.tcbFault.VMFault_get_FSR());
        },
        else => @panic("Invalid fault"),
    }
}

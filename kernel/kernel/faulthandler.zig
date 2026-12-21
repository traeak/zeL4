// SPDX-License-Identifier: GPL-2.0-only
//
// Fault delivery. Ported from seL4 src/kernel/faulthandler.c and
// include/kernel/faulthandler.h (non-MCS):
//   Copyright 2014, General Dynamics C4 Systems

const config = @import("config");
const s = @import("structures");
const t = @import("../types.zig");
const f = @import("../api/failures.zig");
const st = @import("../object/structures.zig");
const io = @import("../machine/io.zig");
const cspace = @import("cspace.zig");
const kthread = @import("thread.zig");
const tcbo = @import("../object/tcb.zig");
const endpoint = @import("../object/endpoint.zig");
const athread = @import("../arch/x86/kernel/thread.zig");
const vspace = @import("../arch/x86/kernel/vspace.zig");

const tcb_t = st.tcb_t;

inline fn EP_PTR(r: t.word_t) *s.endpoint_t {
    return @ptrFromInt(r);
}

comptime {
    if (@import("config").kernel_mcs) @compileError("MCS is not ported");
}

pub fn handleFault(tptr: *tcb_t) void {
    const fault = f.current_fault;
    const status = sendFaultIPC(tptr);
    if (status != .EXCEPTION_NONE) {
        handleDoubleFault(tptr, fault);
    }
}

pub fn sendFaultIPC(tptr: *tcb_t) f.exception_t {
    const original_lookup_fault = f.current_lookup_fault;

    const handlerCPtr = tptr.tcbFaultHandler;
    const lu_ret = cspace.lookupCap(tptr, handlerCPtr);
    if (lu_ret.status != .EXCEPTION_NONE) {
        f.current_fault = s.seL4_Fault_t.CapFault_new(handlerCPtr, 0);
        return .EXCEPTION_FAULT;
    }
    const handlerCap = lu_ret.cap;

    if (handlerCap.get_capType() == .endpoint_cap and
        handlerCap.endpoint_cap_get_capCanSend() != 0 and
        (handlerCap.endpoint_cap_get_capCanGrant() != 0 or
            handlerCap.endpoint_cap_get_capCanGrantReply() != 0))
    {
        tptr.tcbFault = f.current_fault;
        if (f.current_fault.get_seL4_FaultType() == .CapFault) {
            tptr.tcbLookupFailure = original_lookup_fault;
        }
        endpoint.sendIPC(true, true, handlerCap.endpoint_cap_get_capEPBadge(), handlerCap.endpoint_cap_get_capCanGrant() != 0, true, tptr, EP_PTR(handlerCap.endpoint_cap_get_capEPPtr()));

        return .EXCEPTION_NONE;
    } else {
        f.current_fault = s.seL4_Fault_t.CapFault_new(handlerCPtr, 0);
        f.current_lookup_fault = s.lookup_fault_t.missing_capability_new(0);

        return .EXCEPTION_FAULT;
    }
}

/// printf("%p", v): seL4's printf prints 0x and minimal hex digits, or "0"
/// for zero (as the reference kernel's output shows).
fn printPtr(v: t.word_t) void {
    if (v == 0) {
        io.printf("0", .{});
    } else {
        io.printf("0x{x}", .{v});
    }
}

fn print_fault(fault: s.seL4_Fault_t) void {
    switch (fault.get_seL4_FaultType()) {
        .NullFault => io.printf("null fault", .{}),
        .CapFault => {
            io.printf("cap fault in {s} phase at address ", .{if (fault.CapFault_get_inReceivePhase() != 0) "receive" else "send"});
            printPtr(fault.CapFault_get_address());
        },
        .VMFault => {
            io.printf("vm fault on {s} at address ", .{if (fault.VMFault_get_instructionFault() != 0) "code" else "data"});
            printPtr(fault.VMFault_get_address());
            io.printf(" with status ", .{});
            printPtr(fault.VMFault_get_FSR());
        },
        .UnknownSyscall => {
            io.printf("unknown syscall ", .{});
            printPtr(fault.UnknownSyscall_get_syscallNumber());
        },
        .UserException => {
            io.printf("user exception ", .{});
            printPtr(fault.UserException_get_number());
            io.printf(" code ", .{});
            printPtr(fault.UserException_get_code());
        },
        else => io.printf("unknown fault", .{}),
    }
}

/// The second fault, ex2, is stored in the global current_fault.
pub fn handleDoubleFault(tptr: *tcb_t, ex1: s.seL4_Fault_t) void {
    const ex2 = f.current_fault;
    io.printf("Caught ", .{});
    print_fault(ex2);
    io.printf("\nwhile trying to handle:\n", .{});
    print_fault(ex1);
    if (config.debug_build) {
        io.printf("\nin thread ", .{});
        printPtr(@intFromPtr(tptr));
        io.printf(" \"{s}\" ", .{tcbo.threadName(tptr)});
    }

    io.printf("at address ", .{});
    printPtr(athread.getRestartPC(tptr));
    io.printf("\n", .{});
    io.printf("With stack:\n", .{});
    vspace.Arch_userStackTrace(tptr);

    kthread.setThreadState(tptr, st.ThreadState_Inactive);
}

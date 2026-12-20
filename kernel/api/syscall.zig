// SPDX-License-Identifier: GPL-2.0-only
//
// Ported from seL4 src/api/syscall.c, include/api/syscall.h,
// include/api/debug.h and src/arch/x86/idle.c (halt), non-MCS:
//   Copyright 2014, General Dynamics C4 Systems

const std = @import("std");
const config = @import("config");
const api = @import("api");
const s = @import("structures");
const t = @import("../types.zig");
const io = @import("../machine/io.zig");
const hw = @import("../plat/pc99/hardware.zig");
const irq = @import("../plat/pc99/interrupt.zig");
const interrupt = @import("../object/interrupt.zig");
const sel4 = @import("sel4.zig");
const st = @import("../object/structures.zig");
const tcbq = @import("../object/tcb.zig");
const endpoint = @import("../object/endpoint.zig");
const notification = @import("../object/notification.zig");
const objecttype = @import("../object/objecttype.zig");
const ks = @import("../model/statedata.zig");
const sd = @import("../arch/x86/model/statedata.zig");
const mode_rs = @import("../arch/x86/64/machine/registerset.zig");
const athread = @import("../arch/x86/kernel/thread.zig");
const vspace = @import("../arch/x86/kernel/vspace.zig");
const thread = @import("../kernel/thread.zig");
const cspace = @import("../kernel/cspace.zig");
const faulthandler = @import("../kernel/faulthandler.zig");
const f = @import("failures.zig");
const ipi = @import("../smp/ipi.zig");

comptime {
    if (config.kernel_mcs) @compileError("MCS system calls are not ported");
    if (config.enable_benchmarks) @compileError("benchmark syscalls are not ported");
    if (config.dangerous_code_injection or config.kernel_x86_dangerous_msr or config.set_tls_base_self)
        @compileError("SysDebugRun, the dangerous MSR syscalls and SysSetTLSBase are not ported");
}

const tcb_t = st.tcb_t;
const word_t = t.word_t;

/// A syscall number as the word user space passes.
inline fn sysWord(sys: api.syscall_t) word_t {
    return @bitCast(@as(i64, @backingInt(sys)));
}

// ---- include/api/syscall.h ----

pub fn getSyscallArg(i: word_t, ipc_buffer: ?[*]word_t) word_t {
    if (i < mode_rs.n_msgRegisters) {
        return sd.getRegister(ks.NODE_STATE().ksCurThread, mode_rs.msgRegisters[i]);
    }

    std.debug.assert(ipc_buffer != null);
    return ipc_buffer.?[i + 1];
}

// ---- src/api/syscall.c ----

fn checkInterrupt(was_interrupt_entry: bool) void {
    const i = irq.getActiveIRQ();
    if (i != hw.irqInvalid) {
        interrupt.handleInterrupt(i);
    } else {
        if (config.irq_reporting and was_interrupt_entry) {
            io.userError(@src(), "Spurious interrupt!", .{});
        }
        irq.handleSpuriousIRQ();
    }
}

// The Haskell function 'handleEvent' is split into 'handleXXX' variants for
// each event causing a kernel entry.

pub fn handleInterruptEntry() f.exception_t {
    checkInterrupt(true);
    thread.schedule();
    thread.activateThread();
    return .EXCEPTION_NONE;
}

/// Handles everything outside the standard syscall numbers, including the
/// debug calls in debug builds.
pub fn handleUnknownSyscall(w: word_t) f.exception_t {
    if (config.enable_smp_support) {
        if (config.debug_build and w == sysWord(.SysDebugGetThreadAffinity)) {
            const cptr = sd.getRegister(ks.NODE_STATE().ksCurThread, sd.capRegister);
            const lu_ret = cspace.lookupCapAndSlot(ks.NODE_STATE().ksCurThread, cptr);
            // ensure we got a TCB cap
            if (lu_ret.cap.get_capType() != .thread_cap) {
                io.userError(@src(), "SysDebugGetThreadAffinity: cap is not a TCB, halting", .{});
                halt();
            }
            const affinity = st.TCB_PTR(lu_ret.cap.thread_cap_get_capTCBPtr()).tcbAffinity;
            sd.setRegister(ks.NODE_STATE().ksCurThread, sd.capRegister, affinity);
            return .EXCEPTION_NONE;
        }
        if (config.debug_build and w == sysWord(.SysDebugSendIPI)) return ipi.handle_SysDebugSendIPI();
    }
    if (config.printing) {
        if (w == sysWord(.SysDebugPutChar)) {
            io.kernel_putchar(@truncate(sd.getRegister(ks.NODE_STATE().ksCurThread, sd.capRegister)));
            return .EXCEPTION_NONE;
        }
        if (w == sysWord(.SysDebugDumpScheduler)) {
            if (config.debug_build) debug_dumpScheduler();
            return .EXCEPTION_NONE;
        }
    }
    if (config.debug_build) {
        if (w == sysWord(.SysDebugHalt)) {
            const tptr = ks.NODE_STATE().ksCurThread;
            io.printf("Debug halt syscall from user thread {f} \"{s}\"\n", .{ fmtPtr(@intFromPtr(tptr)), tcbq.threadName(tptr) });
            halt();
        }
        if (w == sysWord(.SysDebugSnapshot)) {
            const tptr = ks.NODE_STATE().ksCurThread;
            io.printf("Debug snapshot syscall from user thread {f} \"{s}\"\n", .{ fmtPtr(@intFromPtr(tptr)), tcbq.threadName(tptr) });
            @panic("debug_capDL is not ported (capDL)");
        }
        if (w == sysWord(.SysDebugCapIdentify)) {
            const cptr = sd.getRegister(ks.NODE_STATE().ksCurThread, sd.capRegister);
            const lu_ret = cspace.lookupCapAndSlot(ks.NODE_STATE().ksCurThread, cptr);
            const cap_type: word_t = @backingInt(lu_ret.cap.get_capType());
            sd.setRegister(ks.NODE_STATE().ksCurThread, sd.capRegister, cap_type);
            return .EXCEPTION_NONE;
        }

        if (w == sysWord(.SysDebugNameThread)) {
            // This is a syscall meant to aid debugging, so if anything goes
            // wrong then assume the system is completely misconfigured and
            // halt.
            const cptr = sd.getRegister(ks.NODE_STATE().ksCurThread, sd.capRegister);
            const lu_ret = cspace.lookupCapAndSlot(ks.NODE_STATE().ksCurThread, cptr);
            // ensure we got a TCB cap
            if (lu_ret.cap.get_capType() != .thread_cap) {
                io.userError(@src(), "SysDebugNameThread: cap is not a TCB, halting", .{});
                halt();
            }
            // Add 1 to the IPC buffer to skip the message info word. (Upstream
            // tests the pointer after adding 1, so a missing buffer is never
            // caught there and the kernel faults reading address 8.)
            const ipc_buffer = vspace.lookupIPCBuffer(true, ks.NODE_STATE().ksCurThread) orelse {
                io.userError(@src(), "SysDebugNameThread: Failed to lookup IPC buffer, halting", .{});
                halt();
            };
            const name: [*]const u8 = @ptrCast(ipc_buffer + 1);
            // ensure the name isn't too long
            const max = sel4.seL4_MsgMaxLength * @sizeOf(word_t);
            const len = std.mem.indexOfScalar(u8, name[0..max], 0) orelse max;
            if (len == max) {
                io.userError(@src(), "SysDebugNameThread: Name too long, halting", .{});
                halt();
            }
            tcbq.setThreadName(st.TCB_PTR(lu_ret.cap.thread_cap_get_capTCBPtr()), name[0..len]);
            return .EXCEPTION_NONE;
        }
    }

    f.current_fault = s.seL4_Fault_t.UnknownSyscall_new(w);
    faulthandler.handleFault(ks.NODE_STATE().ksCurThread);

    thread.schedule();
    thread.activateThread();

    return .EXCEPTION_NONE;
}

pub fn handleUserLevelFault(w_a: word_t, w_b: word_t) f.exception_t {
    f.current_fault = s.seL4_Fault_t.UserException_new(w_a, w_b);
    faulthandler.handleFault(ks.NODE_STATE().ksCurThread);

    thread.schedule();
    thread.activateThread();

    return .EXCEPTION_NONE;
}

/// `vm_faultType` is a vm_fault_type_t: X86DataFault (0) or
/// X86InstructionFault (1).
pub fn handleVMFaultEvent(vm_faultType: word_t) f.exception_t {
    const status = vspace.handleVMFault(ks.NODE_STATE().ksCurThread, vm_faultType);
    if (status != .EXCEPTION_NONE) {
        faulthandler.handleFault(ks.NODE_STATE().ksCurThread);
    }

    thread.schedule();
    thread.activateThread();

    return .EXCEPTION_NONE;
}

fn handleInvocation(isCall: bool, isBlocking: bool) f.exception_t {
    const thread_ = ks.NODE_STATE().ksCurThread;

    const info = sel4.messageInfoFromWord(sd.getRegister(thread_, sd.msgInfoRegister));
    const cptr = sd.getRegister(thread_, sd.capRegister);

    // faulting section
    const lu_ret = cspace.lookupCapAndSlot(thread_, cptr);

    if (lu_ret.status != .EXCEPTION_NONE) {
        io.userError(@src(), "Invocation of invalid cap #{d}.", .{cptr});
        f.current_fault = s.seL4_Fault_t.CapFault_new(cptr, 0);

        if (isBlocking) {
            faulthandler.handleFault(thread_);
        }

        return .EXCEPTION_NONE;
    }

    const buffer = vspace.lookupIPCBuffer(false, thread_);

    var status = tcbq.lookupExtraCaps(thread_, buffer, info);

    if (status != .EXCEPTION_NONE) {
        io.userError(@src(), "Lookup of extra caps failed.", .{});
        if (isBlocking) {
            faulthandler.handleFault(thread_);
        }
        return .EXCEPTION_NONE;
    }

    // Syscall error/Preemptible section
    var length = info.get_length();
    if (mode_rs.n_msgRegisters < length and buffer == null) {
        // If no IPC buffer is present the kernel truncates the maximum
        // message length to n_msgRegisters. The kernel truncates rather than
        // returns because not all message transfer points in the kernel are
        // allowed to return an error.
        io.userError(@src(), "Warning: No IPC buffer for thread. Truncating message length to: {d}.", .{mode_rs.n_msgRegisters});
        length = mode_rs.n_msgRegisters;
    }
    status = objecttype.decodeInvocation(info.get_label(), length, cptr, lu_ret.slot.?, lu_ret.cap, isBlocking, isCall, buffer);

    if (status == .EXCEPTION_PREEMPTED) {
        return status;
    }

    if (status == .EXCEPTION_SYSCALL_ERROR) {
        if (isCall) {
            endpoint.replyFromKernel_error(thread_);
        }
        return .EXCEPTION_NONE;
    }

    if (thread_.tcbState.get_tsType() == st.ThreadState_Restart) {
        if (isCall) {
            endpoint.replyFromKernel_success_empty(thread_);
        }
        thread.setThreadState(thread_, st.ThreadState_Running);
    }

    return .EXCEPTION_NONE;
}

fn handleReply() void {
    const callerSlot = st.TCB_PTR_CTE_PTR(ks.NODE_STATE().ksCurThread, st.tcbCaller);
    const callerCap = callerSlot.cap;

    switch (callerCap.get_capType()) {
        .reply_cap => {
            if (callerCap.reply_cap_get_capReplyMaster() == 0) {
                const caller = st.TCB_PTR(callerCap.reply_cap_get_capTCBPtr());
                // Haskell error: "handleReply: caller must not be the current thread"
                std.debug.assert(caller != ks.NODE_STATE().ksCurThread);
                thread.doReplyTransfer(ks.NODE_STATE().ksCurThread, caller, callerSlot, callerCap.reply_cap_get_capReplyCanGrant() != 0);
                return;
            }
        },
        // Do nothing when no caller is pending
        .null_cap => return,
        else => {},
    }

    @panic("handleReply: invalid caller cap");
}

fn handleRecv(isBlocking: bool) void {
    const epCPtr = sd.getRegister(ks.NODE_STATE().ksCurThread, sd.capRegister);

    const lu_ret = cspace.lookupCap(ks.NODE_STATE().ksCurThread, epCPtr);

    if (lu_ret.status != .EXCEPTION_NONE) {
        // current_lookup_fault has been set by lookupCap
        f.current_fault = s.seL4_Fault_t.CapFault_new(epCPtr, 1);
        faulthandler.handleFault(ks.NODE_STATE().ksCurThread);
        return;
    }

    switch (lu_ret.cap.get_capType()) {
        .endpoint_cap => {
            if (lu_ret.cap.endpoint_cap_get_capCanReceive() == 0) {
                f.current_lookup_fault = s.lookup_fault_t.missing_capability_new(0);
                f.current_fault = s.seL4_Fault_t.CapFault_new(epCPtr, 1);
                faulthandler.handleFault(ks.NODE_STATE().ksCurThread);
                return;
            }

            tcbq.deleteCallerCap(ks.NODE_STATE().ksCurThread);
            endpoint.receiveIPC(ks.NODE_STATE().ksCurThread, lu_ret.cap, isBlocking);
        },
        .notification_cap => {
            const ntfnPtr: *s.notification_t = @ptrFromInt(lu_ret.cap.notification_cap_get_capNtfnPtr());
            const boundTCB: ?*tcb_t = @ptrFromInt(ntfnPtr.ptr_get_ntfnBoundTCB());
            if (lu_ret.cap.notification_cap_get_capNtfnCanReceive() == 0 or
                (boundTCB != null and boundTCB != ks.NODE_STATE().ksCurThread))
            {
                f.current_lookup_fault = s.lookup_fault_t.missing_capability_new(0);
                f.current_fault = s.seL4_Fault_t.CapFault_new(epCPtr, 1);
                faulthandler.handleFault(ks.NODE_STATE().ksCurThread);
                return;
            }

            notification.receiveSignal(ks.NODE_STATE().ksCurThread, lu_ret.cap, isBlocking);
        },
        else => {
            f.current_lookup_fault = s.lookup_fault_t.missing_capability_new(0);
            f.current_fault = s.seL4_Fault_t.CapFault_new(epCPtr, 1);
            faulthandler.handleFault(ks.NODE_STATE().ksCurThread);
        },
    }
}

fn handleYield() void {
    tcbq.tcbSchedDequeue(ks.NODE_STATE().ksCurThread);
    tcbq.tcbSchedAppend(ks.NODE_STATE().ksCurThread);
    thread.rescheduleRequired();
}

pub fn handleSyscall(syscall: api.syscall_t) f.exception_t {
    switch (syscall) {
        .SysSend => {
            const ret = handleInvocation(false, true);
            if (ret != .EXCEPTION_NONE) {
                checkInterrupt(false);
            }
        },
        .SysNBSend => {
            const ret = handleInvocation(false, false);
            if (ret != .EXCEPTION_NONE) {
                checkInterrupt(false);
            }
        },
        .SysCall => {
            const ret = handleInvocation(true, true);
            if (ret != .EXCEPTION_NONE) {
                checkInterrupt(false);
            }
        },
        .SysRecv => handleRecv(true),
        .SysReply => handleReply(),
        .SysReplyRecv => {
            handleReply();
            handleRecv(true);
        },
        .SysNBRecv => handleRecv(false),
        .SysYield => handleYield(),
        else => @panic("Invalid syscall"),
    }

    thread.schedule();
    thread.activateThread();

    return .EXCEPTION_NONE;
}

// ---- halt (src/arch/x86/idle.c) ----

/// Stop the kernel: the idle loop with interrupts disabled. Prints why the
/// kernel was last entered, as upstream's debug builds do.
pub fn halt() noreturn {
    asm volatile ("cli" ::: .{ .memory = true });
    if (config.printing) {
        io.printf("halting...", .{});
        if (config.debug_build) {
            debug_printKernelEntryReason();
            // zeL4 only, after everything upstream prints.
            const stack = @import("../machine/stack.zig");
            io.printf("\nzeL4: {d} timer ticks in user threads; kernel stack high water {d} of {d} bytes\n", .{
                interrupt.zel4_user_timer_ticks, stack.highWater(ks.CURRENT_CPU_INDEX()), stack.size,
            });
            if (0 < interrupt.zel4_user_timer_ticks) io.printf("ZEL4-USER-TICKS-OK\n", .{});
            const fastpath = @import("../fastpath/fastpath.zig");
            io.printf("zeL4: fastpath: {d} calls, {d} reply-receives\n", .{ fastpath.zel4_calls, fastpath.zel4_reply_recvs });
            if (0 < fastpath.zel4_calls and 0 < fastpath.zel4_reply_recvs) io.printf("ZEL4-FASTPATH-OK\n", .{});
        }
    }
    asm volatile ("jmp idle_thread");
    unreachable;
}

// ---- include/api/debug.h ----

/// seL4 printf's %p: 0x and minimal hex digits, or "0" (as the reference
/// kernel's output shows).
const PtrFmt = struct {
    v: word_t,
    pub fn format(self: PtrFmt, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.v == 0) {
            try w.writeAll("0");
        } else {
            try w.print("0x{x}", .{self.v});
        }
    }
};

fn fmtPtr(v: word_t) PtrFmt {
    return .{ .v = v };
}

pub fn debug_printKernelEntryReason() void {
    const e = ks.ksKernelEntry;
    io.printf("\nKernel entry via ", .{});
    switch (@as(ks.entry_type_t, @fromBackingInt(@intCast(e.path)))) {
        .Entry_Interrupt => io.printf("Interrupt, irq {d}\n", .{e.word()}),
        .Entry_UnknownSyscall => io.printf("Unknown syscall, word: {d}", .{e.word()}),
        .Entry_VMFault => io.printf("VM Fault, fault type: {d}\n", .{e.word()}),
        .Entry_UserLevelFault => io.printf("User level fault, number: {d}", .{e.word()}),
        .Entry_Syscall => {
            io.printf("Syscall, number: {d}, {s}\n", .{ e.syscallNo(), syscallName(e.syscallNo()) });
            const n: i64 = -@as(i64, e.syscallNo());
            if (n == @backingInt(api.syscall_t.SysSend) or n == @backingInt(api.syscall_t.SysNBSend) or n == @backingInt(api.syscall_t.SysCall)) {
                io.printf("Cap type: {d}, Invocation tag: {d}\n", .{ e.capType(), e.invocationTag() });
            }
        },
        .Entry_VMExit => io.printf("VMExit\n", .{}),
        else => io.printf("Unknown ({d})\n", .{e.path}),
    }
}

/// seL4's syscall_names[], indexed by -syscall: the standard syscalls
/// without the "Sys" prefix.
fn syscallName(no: u4) []const u8 {
    const info = @typeInfo(api.syscall_t).@"enum";
    inline for (info.field_names, info.field_values) |name, value| {
        if (api.SYSCALL_MIN <= value and value <= api.SYSCALL_MAX and -value == no) return name[3..];
    }
    return "(null)";
}

pub fn debug_printTCB(tcb: *tcb_t) void {
    const state: []const u8 = switch (tcb.tcbState.get_tsType()) {
        st.ThreadState_Inactive => "inactive",
        st.ThreadState_Running => "running",
        st.ThreadState_Restart => "restart",
        st.ThreadState_BlockedOnReceive => "blocked on recv",
        st.ThreadState_BlockedOnSend => "blocked on send",
        st.ThreadState_BlockedOnReply => "blocked on reply",
        st.ThreadState_BlockedOnNotification => "blocked on ntfn",
        st.ThreadState_IdleThreadState => "idle",
        else => @panic("Unknown thread state"),
    };

    // 40: (arbitrary) max print-length of name
    // 16: max length of state
    // 18: length of `0x + max 64 bit number'
    // 4:  length of "Prio" header
    // 4:  length of "Core" header
    // 4:  length of "Dom" header, but +1 for consistency with Prio/Core headers
    io.printf("{s:<40}   {s:<16}   {f}   {d:>4}", .{
        tcbq.threadName(tcb), state, PtrFmt18{ .v = athread.getRestartPC(tcb) }, tcb.tcbPriority,
    });
    if (config.enable_smp_support) io.printf("   {d:>4}", .{tcb.tcbAffinity});
    if (1 < config.num_domains) io.printf("   {d:>4}", .{tcb.tcbDomain});
    io.printf("\n", .{});
}

/// %-18p: the pointer, left-justified in 18 columns.
const PtrFmt18 = struct {
    v: word_t,
    pub fn format(self: PtrFmt18, w: *std.Io.Writer) std.Io.Writer.Error!void {
        var buf: [18]u8 = undefined;
        // seL4's printf prints %p as 0x and minimal hex digits, or "0".
        const str = if (self.v == 0)
            "0"
        else
            std.fmt.bufPrint(&buf, "0x{x}", .{self.v}) catch unreachable;
        try w.writeAll(str);
        try w.splatByteAll(' ', 18 -| str.len);
    }
};

pub fn debug_dumpScheduler() void {
    io.printf("Dumping all tcbs!\n", .{});
    // keep in sync with debug_printTCB
    io.printf("{s:<40}   {s:<16}   {s:<18}   {s:<4}", .{ "Name", "State", "IP", "Prio" });
    if (config.enable_smp_support) io.printf("   {s:>4}", .{"Core"});
    if (1 < config.num_domains) io.printf("   {s:>4}", .{"Dom"});
    io.printf("\n", .{});

    // unfortunately the number of '-' here needs to be manually kept in sync with above
    io.printf("----------------------------------------------------------------------------------------{s}{s}\n", .{
        if (config.enable_smp_support) "-------" else "",
        if (1 < config.num_domains) "-------" else "",
    });
    for (0..config.max_num_nodes) |core| {
        var curr = ks.NODE_STATE_ON_CORE(core).ksDebugTCBs;
        while (curr) |c| : (curr = st.TCB_PTR_DEBUG_PTR(c).tcbDebugNext) {
            debug_printTCB(c);
        }
    }
}

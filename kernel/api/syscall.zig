// SPDX-License-Identifier: GPL-2.0-only
//
// Ported from seL4 src/api/syscall.c, include/api/debug.h and
// src/arch/x86/idle.c (halt):
//   Copyright 2014, General Dynamics C4 Systems
//
// M3 scope: interrupt entry and the debug syscalls the stub root task uses
// (SysDebugPutChar, SysDebugDumpScheduler's no-op without a dump,
// SysDebugHalt). The real system calls, the other debug calls and fault
// handling come with M4; they fail loudly here if reached.

const std = @import("std");
const config = @import("config");
const api = @import("api");
const t = @import("../types.zig");
const io = @import("../machine/io.zig");
const hw = @import("../plat/pc99/hardware.zig");
const irq = @import("../plat/pc99/interrupt.zig");
const interrupt = @import("../object/interrupt.zig");
const st = @import("../object/structures.zig");
const tcbq = @import("../object/tcb.zig");
const ks = @import("../model/statedata.zig");
const sd = @import("../arch/x86/model/statedata.zig");
const thread = @import("../kernel/thread.zig");
const f = @import("failures.zig");

fn checkInterrupt(was_interrupt_entry: bool) void {
    const i = irq.getActiveIRQ();
    if (i != hw.irqInvalid) {
        interrupt.handleInterrupt(i);
    } else {
        if (config.irq_reporting and was_interrupt_entry) io.printf("Spurious interrupt!\n", .{});
        irq.handleSpuriousIRQ();
    }
}

pub fn handleInterruptEntry() f.exception_t {
    checkInterrupt(true);
    thread.schedule();
    thread.activateThread();
    return .EXCEPTION_NONE;
}

pub fn handleSyscall(syscall: api.syscall_t) f.exception_t {
    _ = syscall;
    @panic("system calls are not handled yet (M4)");
}

/// Handles everything outside the standard syscall numbers, including the
/// debug calls in debug builds.
pub fn handleUnknownSyscall(w: i64) f.exception_t {
    const sys: api.syscall_t = @enumFromInt(w);
    const cur = ks.ksCurThread;
    if (config.printing) {
        if (sys == .SysDebugPutChar) {
            io.kernel_putchar(@truncate(sd.getRegister(cur, sd.capRegister)));
            return .EXCEPTION_NONE;
        }
        if (sys == .SysDebugDumpScheduler) {
            if (config.debug_build) @panic("SysDebugDumpScheduler is not ported yet (M4)");
            return .EXCEPTION_NONE;
        }
    }
    if (config.debug_build) {
        if (sys == .SysDebugHalt) {
            io.printf("Debug halt syscall from user thread 0x{x} \"{s}\"\n", .{ @intFromPtr(cur), tcbq.threadName(cur) });
            halt();
        }
    }
    @panic("unknown syscalls and the remaining debug syscalls are not handled yet (M4)");
}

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
                interrupt.zel4_user_timer_ticks, stack.highWater(), stack.size,
            });
            if (interrupt.zel4_user_timer_ticks > 0) io.printf("ZEL4-USER-TICKS-OK\n", .{});
        }
    }
    asm volatile ("jmp idle_thread");
    unreachable;
}

pub fn debug_printKernelEntryReason() void {
    const e = ks.ksKernelEntry;
    io.printf("\nKernel entry via ", .{});
    switch (@as(ks.entry_type_t, @enumFromInt(e.path))) {
        .Entry_Interrupt => io.printf("Interrupt, irq {d}\n", .{e.word()}),
        .Entry_UnknownSyscall => io.printf("Unknown syscall, word: {d}", .{e.word()}),
        .Entry_VMFault => io.printf("VM Fault, fault type: {d}\n", .{e.word()}),
        .Entry_UserLevelFault => io.printf("User level fault, number: {d}", .{e.word()}),
        .Entry_Syscall => {
            io.printf("Syscall, number: {d}, {s}\n", .{ e.syscallNo(), syscallName(e.syscallNo()) });
            const n: i64 = -@as(i64, e.syscallNo());
            if (n == @intFromEnum(api.syscall_t.SysSend) or n == @intFromEnum(api.syscall_t.SysNBSend) or n == @intFromEnum(api.syscall_t.SysCall)) {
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
        if (value >= api.SYSCALL_MIN and value <= api.SYSCALL_MAX and -value == no) return name[3..];
    }
    return "(null)";
}

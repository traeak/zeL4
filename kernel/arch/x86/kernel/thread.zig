// SPDX-License-Identifier: GPL-2.0-only
//
// x86 thread switching and register-set helpers. Ported from seL4
// src/arch/x86/kernel/thread.c, src/arch/x86/64/kernel/thread.c,
// src/arch/x86/machine/registerset.c, src/arch/x86/64/machine/registerset.c
// (initContext), include/arch/x86/arch/kernel/thread.h and
// src/arch/x86/machine/hardware.c (getRestartPC, setNextPC):
//   Copyright 2014, General Dynamics C4 Systems
//   Copyright 2020, Data61, CSIRO (ABN 41 687 119 230)

const std = @import("std");
const config = @import("config");
const smp = @import("../64/model/smp.zig");
const t = @import("../../../types.zig");
const st = @import("../../../object/structures.zig");
const ks = @import("../../../model/statedata.zig");
const sd = @import("../model/statedata.zig");
const m = @import("../machine.zig");
const vspace = @import("vspace.zig");
const afpu = @import("../machine/fpu.zig");

const tcb_t = st.tcb_t;

comptime {
    if (!config.kernel_x86_ibrs_none) @compileError("only KERNEL_X86_IBRS=ibrs_none is ported");
}

pub const Arch_configureIdleThread = sd.Arch_configureIdleThread;

/// The trap entry stubs push a thread's registers from here
/// (nodeInfo_t.currentThreadUserContext, SMP only).
pub inline fn setCurrentThreadUserContext(tcb: *tcb_t) void {
    asm volatile (std.fmt.comptimePrint("movq %[value], %%gs:{d}", .{@offsetOf(smp.nodeInfo_t, "currentThreadUserContext")})
        :
        : [value] "r" (&tcb.tcbArch.tcbContext.registers[sd.Error + 1]),
        : .{ .memory = true });
}

pub fn Arch_switchToThread(tcb: *tcb_t) void {
    // set PD
    vspace.setVMRoot(tcb);
    if (config.enable_smp_support) setCurrentThreadUserContext(tcb);
    // IBPB and RSB flushing on context switch are not configured.
}

pub fn Arch_switchToIdleThread() void {
    const tcb = ks.NODE_STATE().ksIdleThread;
    // Force the idle thread to run on kernel page table
    vspace.setVMRoot(tcb);
    if (config.enable_smp_support) setCurrentThreadUserContext(tcb);
}

pub fn Arch_activateIdleThread(tcb: *tcb_t) void {
    _ = tcb;
}

pub fn Arch_prepareNextDomain() void {}

pub fn Arch_prepareSetDomain(tcb: *tcb_t, dom: st.dom_t) void {
    _ = tcb;
    _ = dom;
}

/// Declare that the thread's registers were modified, so its next return to
/// user mode restores all of them.
pub fn Arch_postModifyRegisters(tptr: *tcb_t) void {
    Mode_postModifyRegisters(tptr);
}

pub fn Mode_postModifyRegisters(tptr: *tcb_t) void {
    // Setting Error to 0 forces a return by the interrupt path, which does a
    // full restore. Unless we're the current thread, in which case we still
    // have to go back out via a sysret.
    if (tptr != ks.NODE_STATE().ksCurThread) {
        sd.setRegister(tptr, sd.Error, 0);
    }
}

/// include/arch/x86/arch/kernel/thread.h
pub inline fn Arch_getSanitiseRegisterInfo(thread: *tcb_t) bool {
    _ = thread;
    return false;
}

pub fn getRestartPC(thread: *const tcb_t) t.word_t {
    return sd.getRegister(thread, sd.FaultIP);
}

pub fn setNextPC(thread: *tcb_t, v: t.word_t) void {
    sd.setRegister(thread, sd.NextIP, v);
}

fn Mode_initContext(context: *sd.user_context_t) void {
    for ([_]usize{ sd.RAX, sd.RBX, sd.RCX, sd.RDX, sd.RSI, sd.RDI, sd.RBP, sd.R8, sd.R9, sd.R10, sd.R11, sd.R12, sd.R13, sd.R14, sd.R15, sd.RSP }) |r| {
        context.registers[r] = 0;
    }
}

pub fn Arch_initContext(context: *sd.user_context_t) void {
    Mode_initContext(context);
    context.registers[sd.FS_BASE] = 0;
    context.registers[sd.GS_BASE] = 0;
    context.registers[sd.Error] = 0;
    context.registers[sd.FaultIP] = 0;
    context.registers[sd.NextIP] = 0; // overwritten by setNextPC() later on
    context.registers[sd.CS] = sd.SEL_CS_3;
    context.registers[sd.FLAGS] = m.FLAGS_USER_DEFAULT;
    context.registers[sd.SS] = sd.SEL_DS_3;
    afpu.Arch_initFpuContext(context);
}

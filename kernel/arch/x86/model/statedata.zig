// SPDX-License-Identifier: GPL-2.0-only
//
// x86_64 kernel global state. Ported from seL4 src/arch/x86/model/statedata.c,
// src/arch/x86/64/model/statedata.c, include/arch/x86/arch/model/statedata.h,
// include/arch/x86/arch/64/mode/machine/registerset.h and
// include/arch/x86/arch/object/structures.h:
//   Copyright 2014, General Dynamics C4 Systems
//   Copyright 2020, Data61, CSIRO (ABN 41 687 119 230)
//
// Layouts are checked against the reference kernel's debug info (gdb ptype)
// in the comptime asserts below.

const std = @import("std");
const config = @import("config");
const s = @import("structures");
const t = @import("../../../types.zig");
const hw = @import("../../../plat/pc99/hardware.zig");
const m = @import("../machine.zig");

// ---- registers (enum _register) ----

pub const RDI = 0;
pub const capRegister = 0;
pub const badgeRegister = 0;
pub const RSI = 1;
pub const msgInfoRegister = 1;
pub const RAX = 2;
pub const RBX = 3;
pub const RBP = 4;
pub const R12 = 5;
pub const R13 = 6;
pub const R14 = 7;
pub const RDX = 8;
pub const R10 = 9;
pub const R8 = 10;
pub const R9 = 11;
pub const R15 = 12;
pub const FLAGS = 13;
pub const NextIP = 14;
pub const Error = 15;
pub const RSP = 16;
pub const FaultIP = 17;
pub const R11 = 18;
pub const RCX = 19;
pub const CS = 20;
pub const SS = 21;
pub const n_immContextRegisters = 22;
pub const FS_BASE = 22;
pub const TLS_BASE = FS_BASE;
pub const GS_BASE = 23;
pub const n_contextRegisters = 24;

pub const MIN_FPU_ALIGNMENT = 64;

pub const user_fpu_state_t = extern struct {
    state: [config.xsave_size]u8 align(MIN_FPU_ALIGNMENT),
};

pub const user_context_t = extern struct {
    fpuState: user_fpu_state_t,
    registers: [n_contextRegisters]t.word_t,
};

pub const arch_tcb_t = extern struct {
    tcbContext: user_context_t,
};

/// The start of seL4's tcb_t. M2 needs only the architecture part, which is
/// where the trap entry code saves registers; M3 adds the remaining fields.
pub const tcb_t = extern struct {
    tcbArch: arch_tcb_t,
};

comptime {
    // Reference kernel: ptype /o user_context_t, struct tcb.
    std.debug.assert(@sizeOf(user_context_t) == 1024);
    std.debug.assert(@offsetOf(user_context_t, "registers") == 832);
    std.debug.assert(@offsetOf(tcb_t, "tcbArch") == 0);
}

pub inline fn setRegister(tcb: *tcb_t, reg: usize, v: t.word_t) void {
    tcb.tcbArch.tcbContext.registers[reg] = v;
}

pub inline fn getRegister(tcb: *const tcb_t, reg: usize) t.word_t {
    return tcb.tcbArch.tcbContext.registers[reg];
}

// ---- segments ----

pub const GDT_NULL = 0;
pub const GDT_CS_0 = 1;
pub const GDT_DS_0 = 2;
pub const GDT_TSS = 3; // two slots in x86-64
pub const GDT_CS_3 = 5;
pub const GDT_DS_3 = 6;
pub const GDT_FS = 7;
pub const GDT_GS = 8;
pub const GDT_ENTRIES = 9;

pub const SEL_NULL = GDT_NULL;
pub const SEL_CS_0 = GDT_CS_0 << 3;
pub const SEL_DS_0 = GDT_DS_0 << 3;
pub const SEL_CS_3 = (GDT_CS_3 << 3) | 3;
pub const SEL_DS_3 = (GDT_DS_3 << 3) | 3;
pub const SEL_TSS = GDT_TSS << 3;
pub const SEL_FS = (GDT_FS << 3) | 3;
pub const SEL_GS = (GDT_GS << 3) | 3;

pub const IDT_ENTRIES = hw.int_max + 1;

/// TSS followed by the I/O permission bitmap (seL4 tss_io_t, PACKED).
pub const tss_io_t = extern struct {
    tss: s.tss_t,
    io_map: [1025]t.word_t,
};

pub const x86_arch_global_state_t = extern struct {
    x86KStss: tss_io_t,
    x86KSgdt: [GDT_ENTRIES]s.gdt_entry_t,
    x86KSidt: [IDT_ENTRIES]s.idt_entry_t,
    padding: [8]u8,
};

comptime {
    // Reference kernel: ptype /o tss_io_t, x86_arch_global_state_t.
    std.debug.assert(@sizeOf(s.tss_t) == 104);
    std.debug.assert(@sizeOf(tss_io_t) == 8304);
    std.debug.assert(@offsetOf(x86_arch_global_state_t, "x86KSgdt") == 8304);
    std.debug.assert(@offsetOf(x86_arch_global_state_t, "x86KSidt") == 8376);
    std.debug.assert(@sizeOf(x86_arch_global_state_t) == 12480);
}

pub var x86KSGlobalState: [config.max_num_nodes]x86_arch_global_state_t align(config.cache_ln_sz) = undefined;

// ---- kernel page tables ----

pub export var x64KSKernelPML4: [t.BIT(t.PML4_INDEX_BITS)]s.pml4e_t align(4096) = undefined;
pub var x64KSKernelPDPT: [t.BIT(t.PDPT_INDEX_BITS)]s.pdpte_t align(4096) = undefined;
pub var x64KSKernelPD: [t.BIT(t.PD_INDEX_BITS)]s.pde_t align(4096) = undefined;
pub var x64KSKernelPT: [t.BIT(t.PT_INDEX_BITS)]s.pte_t align(4096) = undefined;

/// Where the CPU pushes the interrupt frame (TSS IST1 points at index
/// IRQ_STACK_SIZE); the trap stubs and restore_user_context address it by name.
pub const IRQ_STACK_SIZE = 6;
pub export var x64KSIRQStack: [config.max_num_nodes][IRQ_STACK_SIZE + 2]t.word_t align(64) = undefined;

pub var x64KSCurrentCR3: s.cr3_t = .{ .words = .{0} };

// ---- interrupt state ----

pub var x86KScurInterrupt: i64 = hw.int_invalid;
/// Written by the nested-interrupt path in assembly; i64-sized like interrupt_t.
pub export var x86KSPendingInterrupt: i64 = hw.int_invalid;
pub var x86KScacheLineSizeBits: u32 = 0;

// ---- threads ----

/// The thread whose context the trap stubs save into (seL4 ksCurThread).
pub export var ksCurThread: *tcb_t = undefined;

/// Idle thread storage (seL4 ksIdleThreadTCB), in its own section as upstream.
pub var ksIdleThreadTCB: tcb_t align(1024) linksection("._idle_thread") = undefined;

// The idle loop: runs in ring 0 with interrupts enabled. Defined in
// assembly so it has no stack frame (its RSP is 0, which is how the trap
// stubs tell an interrupt from the idle thread apart from a nested one).
comptime {
    asm (
        \\.section .text, "ax"
        \\.global idle_thread
        \\idle_thread:
        \\1:  hlt
        \\    jmp 1b
    );
}
extern fn idle_thread() callconv(.naked) void;

/// Arch_configureIdleThread.
pub fn configureIdleThread(tcb: *tcb_t) void {
    tcb.* = std.mem.zeroes(tcb_t);
    setRegister(tcb, FLAGS, m.FLAGS_USER_DEFAULT);
    setRegister(tcb, NextIP, @intFromPtr(&idle_thread));
    setRegister(tcb, CS, SEL_CS_0);
    setRegister(tcb, SS, SEL_DS_0);
    // RSP 0 marks an interrupt as coming from the idle thread (see traps.zig).
    setRegister(tcb, RSP, 0);
    // Error 0 selects the iret exit path rather than sysret.
    setRegister(tcb, Error, 0);
}

/// M2: make the idle thread current. boot_sys returns into
/// restore_user_context, which enters it. Replaced by schedule() and
/// activateThread() in M3.
pub fn idleStart() void {
    configureIdleThread(&ksIdleThreadTCB);
    ksCurThread = &ksIdleThreadTCB;
}

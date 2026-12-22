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
const st = @import("../../../object/structures.zig");
const ms = @import("../../../model/statedata.zig");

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

/// Not aligned as a type (as in C): TCB placement gives the alignment
/// XSAVE needs, and x86KSnullFpuState is aligned explicitly.
pub const user_fpu_state_t = extern struct {
    state: [config.xsave_size]u8,
};

pub const user_context_t = extern struct {
    fpuState: user_fpu_state_t,
    registers: [n_contextRegisters]t.word_t,
};

pub const arch_tcb_t = extern struct {
    tcbContext: user_context_t,
};

pub const tcb_t = st.tcb_t;

comptime {
    // Reference kernel: ptype /o user_context_t, struct tcb.
    std.debug.assert(@sizeOf(user_context_t) == 1024);
    std.debug.assert(@offsetOf(user_context_t, "registers") == 832);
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

pub var x86KSGlobalState: [config.max_num_nodes]x86_arch_global_state_t align(config.cache_ln_sz) linksection(SKIM_BSS) = std.mem.zeroes([config.max_num_nodes]x86_arch_global_state_t);

// ---- kernel page tables ----
//
// Upstream relies on these (and the descriptor tables above, and the IRQ
// state below) starting zeroed in BSS; zeL4 says so explicitly.

pub export var x64KSKernelPML4: [t.BIT(t.PML4_INDEX_BITS)]s.pml4e_t align(4096) = std.mem.zeroes([t.BIT(t.PML4_INDEX_BITS)]s.pml4e_t);
pub var x64KSKernelPDPT: [t.BIT(t.PDPT_INDEX_BITS)]s.pdpte_t align(4096) = std.mem.zeroes([t.BIT(t.PDPT_INDEX_BITS)]s.pdpte_t);
pub var x64KSKernelPD: [t.BIT(t.PD_INDEX_BITS)]s.pde_t align(4096) = std.mem.zeroes([t.BIT(t.PD_INDEX_BITS)]s.pde_t);
pub var x64KSKernelPT: [t.BIT(t.PT_INDEX_BITS)]s.pte_t align(4096) = std.mem.zeroes([t.BIT(t.PT_INDEX_BITS)]s.pte_t);

// The SKIM window's tables: the top level every user address space copies
// its kernel half from, mapping only the part of the kernel between
// ki_skim_start and ki_skim_end. Empty arrays without the SKIM window.
const skim_n = if (config.kernel_skim_window) 1 else 0;
pub var x64KSSKIMPML4: [skim_n * t.BIT(t.PML4_INDEX_BITS)]s.pml4e_t align(4096) = std.mem.zeroes([skim_n * t.BIT(t.PML4_INDEX_BITS)]s.pml4e_t);
pub var x64KSSKIMPDPT: [skim_n * t.BIT(t.PDPT_INDEX_BITS)]s.pdpte_t align(4096) = std.mem.zeroes([skim_n * t.BIT(t.PDPT_INDEX_BITS)]s.pdpte_t);
// we only need a single PD regardless of huge pages or not as the skim window
// just has a few 2M entries out of the 1gb region of the kernel image
pub var x64KSSKIMPD: [skim_n * t.BIT(t.PD_INDEX_BITS)]s.pde_t align(4096) = std.mem.zeroes([skim_n * t.BIT(t.PD_INDEX_BITS)]s.pde_t);

/// With the SKIM window, the user address space restore_user_context and the
/// fastpath load into CR3 on the way out (they read it by name, so it is a
/// plain global for one core; upstream's UP_STATE x64KSCurrentUserCR3; with
/// SMP it is per node, in modeNodeState_t, and this one is void). We
/// declare this as a word_t and not a cr3_t as we cache both state and
/// potentially command information (state being pml4 base and pcid) and
/// command being whether or not to flush translation. the formal cr3_t type
/// only talks about the state.
pub var x64KSCurrentUserCR3: if (config.enable_smp_support) void else t.word_t = if (config.enable_smp_support) {} else 0;
comptime {
    if (!config.enable_smp_support) @export(&x64KSCurrentUserCR3, .{ .name = "x64KSCurrentUserCR3" });
}

/// The section for data the trap entry and exit touch while CR3 holds a user
/// address space (upstream's SKIM_BSS): mapped by the SKIM window. Without it,
/// ordinary BSS.
pub const SKIM_BSS = if (config.kernel_skim_window) ".skim.bss" else ".bss";

/// Where the CPU pushes the interrupt frame (TSS IST1 points at index
/// IRQ_STACK_SIZE); the trap stubs and restore_user_context address it by name.
pub const IRQ_STACK_SIZE = 6;
pub export var x64KSIRQStack: [config.max_num_nodes][IRQ_STACK_SIZE + 2]t.word_t align(64) linksection(SKIM_BSS) = std.mem.zeroes([config.max_num_nodes][IRQ_STACK_SIZE + 2]t.word_t);

// ---- per-node state (ARCH_NODE_STATE, MODE_NODE_STATE) ----
//
// In ksSMP[core].cpu (model/statedata.zig), as upstream's archNodeState_t
// and modeNodeState_t.

pub const modeNodeState_t = extern struct {
    x64KSCurrentCR3: s.cr3_t,
    /// With the SKIM window and SMP: this node's x64KSCurrentUserCR3 (see
    /// the one-core global above).
    x64KSCurrentUserCR3: if (config.kernel_skim_window and config.enable_smp_support) t.word_t else [0]t.word_t,
};

pub const archNodeState_t = extern struct {
    /// interrupt_t. zeL4's is i64 (hw.int_invalid); upstream's is 4 bytes,
    /// so this struct's layout differs from upstream's.
    x86KScurInterrupt: i64,
    x86KSPendingInterrupt: i64,
    /// Bitmask of all cores should receive the reschedule IPI (SMP only)
    ipiReschedulePending: if (config.enable_smp_support) t.word_t else [0]t.word_t,
    x86KSCurrentFSBase: t.word_t,
    x86KSCurrentGSBase: t.word_t,
    /// Where a GP fault in x86_rdmsr_safe returns to (0: not in one).
    x86KSGPExceptReturnTo: t.word_t,
    mode: modeNodeState_t,
};

pub const archNodeState_init: archNodeState_t = .{
    .x86KScurInterrupt = hw.int_invalid,
    .x86KSPendingInterrupt = hw.int_invalid,
    .ipiReschedulePending = if (config.enable_smp_support) 0 else .{},
    .x86KSCurrentFSBase = 0,
    .x86KSCurrentGSBase = 0,
    .x86KSGPExceptReturnTo = 0,
    .mode = .{
        .x64KSCurrentCR3 = .{ .words = .{0} },
        .x64KSCurrentUserCR3 = if (config.kernel_skim_window and config.enable_smp_support) 0 else .{},
    },
};

pub inline fn ARCH_NODE_STATE_ON_CORE(core: usize) *archNodeState_t {
    return &ms.ksSMP[core].cpu;
}

pub inline fn ARCH_NODE_STATE() *archNodeState_t {
    return ARCH_NODE_STATE_ON_CORE(ms.CURRENT_CPU_INDEX());
}

pub inline fn MODE_NODE_STATE() *modeNodeState_t {
    return &ARCH_NODE_STATE().mode;
}

// ---- interrupt state ----

pub var x86KScacheLineSizeBits: u32 = 0;

// ---- IOMMUs ----

/// Number of IOMMUs (DMA Remapping Hardware Units)
pub var x86KSnumDrhu: u32 = 0;

// CONFIG_IOMMU only:
/// zeL4: the IOMMUs are AMD's (plat/pc99/amd-vi.zig), not Intel's.
pub var x86KSamdVi: bool = false;
/// Intel VT-d Root Entry Table
pub var x86KSvtdRootTable: if (config.iommu) [*]@import("hardware").vtd_rte_t else void = undefined;
pub var x86KSnumIOPTLevels: u32 = 0;
pub var x86KSnumIODomainIDBits: u32 = 0;
pub var x86KSFirstValidIODomain: u32 = 0;

// ---- other x86 state ----

pub var x86KSASIDTable: [st.nASIDPools]?*st.asid_pool_t = @splat(null);
pub var x86KSnullFpuState: user_fpu_state_t align(MIN_FPU_ALIGNMENT) = undefined;
pub var x86KSIRQState: [hw.maxIRQ + 1]s.x86_irq_state_t = std.mem.zeroes([hw.maxIRQ + 1]s.x86_irq_state_t);
pub var x86KSAllocatedIOPorts: [65536 / 64]t.word_t = @splat(0);

// ---- the idle thread ----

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
pub extern fn idle_thread() callconv(.naked) noreturn;

/// Arch_configureIdleThread.
pub fn Arch_configureIdleThread(tcb: *tcb_t) void {
    setRegister(tcb, FLAGS, m.FLAGS_USER_DEFAULT);
    setRegister(tcb, NextIP, @intFromPtr(&idle_thread));
    setRegister(tcb, CS, SEL_CS_0);
    setRegister(tcb, SS, SEL_DS_0);
    // RSP 0 marks an interrupt as coming from the idle thread (see traps.zig).
    setRegister(tcb, RSP, 0);
}

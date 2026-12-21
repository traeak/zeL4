// SPDX-License-Identifier: GPL-2.0-only
//
// Kernel entry points for interrupts, exceptions and syscall. Ported from
// seL4 src/arch/x86/64/traps.S:
//   Copyright 2020, Data61, CSIRO (ABN 41 687 119 230)
//
// Configuration (checked at comptime): one core or SMP (swapgs and the
// per-node stacks of node_info, model/smp.zig), the SKIM window on one core
// only (the kernel's address space loaded first on entry from user mode),
// syscall (not sysenter), no hardware debug API, no PCID.
//
// On entry the CPU has pushed (from IST1, x64KSIRQStack[node][6] downwards)
// SS, RSP, RFLAGS, CS, RIP and, for some vectors, an error code. Each stub
// pushes a 0 error code where the CPU does not, then:
//   - from user mode (CPL 3): saves registers into ksCurThread's context and
//     calls c_x64_handle_interrupt;
//   - from kernel mode, vector < 32: a kernel exception (halt with a dump);
//   - from kernel mode, 32 <= vector with saved RSP 0: an interrupt in the idle
//     thread, handled like one from user mode;
//   - otherwise: a nested interrupt, recorded and returned from.

const std = @import("std");
const config = @import("config");
const sd = @import("../model/statedata.zig");
const stack = @import("../../../machine/stack.zig");
const ks = @import("../../../model/statedata.zig");
const smp = @import("model/smp.zig");
const hw = @import("../../../plat/pc99/hardware.zig");

/// ksCurThread's offset in ksSMP (NODE_STATE(ksCurThread) on node 0).
const cur_thread_offset = @offsetOf(ks.smpStatedata_t, "system") + @offsetOf(ks.nodeState_t, "ksCurThread");

comptime {
    if (config.kernel_skim_window and config.enable_smp_support) @compileError("SKIM window trap entry with SMP is not ported");
    if (config.kernel_skim_window and config.support_pcid) @compileError("SKIM window trap entry with PCID is not ported");
    if (config.hardware_debug_api) @compileError("hardware debug API trap handling is not ported");
    if (!config.syscall) @compileError("only syscall entry is ported (not sysenter)");
}

/// Byte offset in a TCB of the register slot that trap entry starts pushing
/// at, upstream's LOAD_USER_CONTEXT_OFFSET(x):
/// CONFIG_XSAVE_SIZE + 22*8 - 6*8 + x*8.
fn userContextOffset(comptime x: usize) usize {
    const from_layout = @offsetOf(sd.tcb_t, "tcbArch") + @offsetOf(sd.arch_tcb_t, "tcbContext") +
        @offsetOf(sd.user_context_t, "registers") + (sd.n_immContextRegisters - 6 + x) * 8;
    std.debug.assert(from_layout == config.xsave_size + 22 * 8 - 6 * 8 + x * 8);
    return from_layout;
}

// If using multicore our gs base is set to point to a nodeInfo_t structure.
// Inside that is the 'currentThreadUserContext' that points to the first
// register we want to push in the case of the fastsyscall trap. See the
// comment in the nodeInfo struct for more details.
//
// Without SMP, the location in the user context we want is in ksCurThread
// after the fpu state (CONFIG_XSAVE_SIZE) and then the end of the user
// context is after 22 words (22 == n_immContextRegisters). By default (in
// the case of a fast syscall trap) we skip 6 registers (SS, CS, RCX, R11,
// FaultIP, and RSP) and are ready to push Error.

const MAYBE_SWAPGS = if (config.enable_smp_support) "    swapgs\n" else "";

// With the SKIM window, switch to the kernel's address space: until then
// only the window is mapped (the entry code, the IRQ stack, the descriptor
// tables). Without PCID the physical address of x64KSKernelPML4 is a valid
// 32-bit relocation, so lea, as upstream, rather than movabs.
fn LOAD_KERNEL_AS(comptime reg: []const u8) []const u8 {
    if (!config.kernel_skim_window) return "";
    return std.fmt.comptimePrint("    lea x64KSKernelPML4 - {d}, %{s}\n    movq %{s}, %cr3\n", .{ hw.KERNEL_ELF_BASE_OFFSET, reg, reg });
}

fn gsOffset(comptime field: []const u8) usize {
    return @offsetOf(smp.nodeInfo_t, field);
}

fn LOAD_USER_CONTEXT_OFFSET(comptime x: usize) []const u8 {
    // The user context under SMP is always set to Error + 1 for the current
    // thread.
    comptime std.debug.assert(sd.Error + 1 == sd.n_immContextRegisters - 6);
    if (config.enable_smp_support)
        return std.fmt.comptimePrint("movq %gs:{d}, %rsp; addq ${d}, %rsp\n", .{ gsOffset("currentThreadUserContext"), x * 8 });
    return std.fmt.comptimePrint("movq (ksSMP + {d}), %rsp; addq ${d}, %rsp\n", .{ cur_thread_offset, userContextOffset(x) });
}

const LOAD_KERNEL_STACK = if (config.enable_smp_support)
    std.fmt.comptimePrint("movq %gs:{d}, %rsp\n", .{gsOffset("stackTop")})
else
    std.fmt.comptimePrint("leaq kernel_stack_alloc + {d}, %rsp\n", .{stack.size});

fn LOAD_IRQ_STACK(comptime reg: []const u8) []const u8 {
    if (config.enable_smp_support)
        return std.fmt.comptimePrint("movq %gs:{d}, %", .{gsOffset("irqStack")}) ++ reg ++ "\n";
    return "leaq x64KSIRQStack, %" ++ reg ++ "\n";
}

const INT_SAVE_STATE =
    \\    push %r11
    \\    subq $(5 * 8), %rsp
    \\    push %r15
    \\    push %r9
    \\    push %r8
    \\    push %r10
    \\    push %rdx
    \\    push %r14
    \\    push %r13
    \\    push %r12
    \\    push %rbp
    \\    push %rbx
    \\    push %rax
    \\    push %rsi
    \\    push %rdi
    \\
;

/// Vectors for which the CPU pushes an error code.
fn hasErrorCode(v: usize) bool {
    return switch (v) {
        0x08, 0x0a, 0x0b, 0x0c, 0x0d, 0x0e, 0x11 => true,
        else => false,
    };
}

fn stub(comptime v: usize) []const u8 {
    const hex = std.fmt.comptimePrint("{x:0>2}", .{v});
    const push_err = if (hasErrorCode(v)) "" else "    pushq $0x0\n";
    const except = if (v < 0x20)
        // Kernel exception: continue on the interrupted kernel stack.
        "    movq 32(%rsp), %rsp\n" ++
            "    push %rcx\n" ++
            "    movq $0x" ++ hex ++ ", %rcx\n" ++
            "    jmp kernel_exception\n"
    else
        // Saved RSP 0: interrupt in the idle thread, a normal interrupt.
        // Otherwise nested: use the saved stack, past the red zone.
        "    addq $48, %rsp\n" ++
            "    cmpq $0, -16(%rsp)\n" ++
            "    je 2b\n" ++
            "    movq -16(%rsp), %rsp\n" ++
            "    subq $128, %rsp\n" ++
            "    push %rcx\n" ++
            "    movq $0x" ++ hex ++ ", %rcx\n" ++
            "    jmp nested_interrupt\n";
    return ".global int_" ++ hex ++ "\n" ++
        ".type int_" ++ hex ++ ", @function\n" ++
        "int_" ++ hex ++ ":\n" ++
        push_err ++
        "    testq $3, 16(%rsp)\n" ++
        "    jz 1f\n" ++
        "2:\n" ++
        LOAD_KERNEL_AS("rsp") ++
        // we need to not skip RSP, FaultIP, R11 and RCX for now
        MAYBE_SWAPGS ++
        "    " ++ LOAD_USER_CONTEXT_OFFSET(4) ++
        "    push %rcx\n" ++
        "    movq $0x" ++ hex ++ ", %rcx\n" ++
        "    jmp handle_interrupt\n" ++
        "1:\n" ++
        except ++
        ".size int_" ++ hex ++ ", . - int_" ++ hex ++ "\n";
}

comptime {
    @setEvalBranchQuota(10000000);
    var src: []const u8 = ".section .text, \"ax\"\n.code64\n";
    for (0..256) |v| src = src ++ stub(v);
    asm (src);
}

comptime {
    asm ("" ++
            \\.section .text, "ax"
            \\.code64
            \\
            \\.global handle_interrupt
            \\handle_interrupt:
            \\    # DF is not cleared on IRQ entry, and kernel code needs it off.
            \\    cld
            \\
        ++ INT_SAVE_STATE ++ LOAD_KERNEL_STACK ++
            \\    movq %rcx, %rdi
            \\    movq %rax, %rsi
            \\    call c_x64_handle_interrupt
            \\
            \\.global nested_interrupt
            \\nested_interrupt:
            \\    # An interrupt in the kernel: record it and return.
            \\
        ++ INT_SAVE_STATE ++
            \\    movq %rcx, %rdi
            \\    call c_nested_interrupt
            \\    # Return with interrupts disabled so no more are taken.
            \\
        ++ LOAD_IRQ_STACK("rbx") ++
            \\    andq $~0x200, 24(%rbx)
            \\interrupt_return:
            \\    popq %rdi
            \\    popq %rsi
            \\    popq %rax
            \\    popq %rbx
            \\    popq %rbp
            \\    popq %r12
            \\    popq %r13
            \\    popq %r14
            \\    popq %rdx
            \\    popq %r10
            \\    popq %r8
            \\    popq %r9
            \\    popq %r15
            \\    addq $(5 * 8), %rsp
            \\    popq %r11
            \\    popq %rcx
            \\
        ++ LOAD_IRQ_STACK("rsp") ++
            \\    addq $8, %rsp
            \\    iretq
            \\
            \\.global kernel_exception
            \\kernel_exception:
            \\
        ++ INT_SAVE_STATE ++
            \\    movq %rcx, %rdi
            \\
        ++ LOAD_IRQ_STACK("rsi") ++
            \\    movq 0(%rsi), %rsi
            \\
        ++ LOAD_IRQ_STACK("rdx") ++
            \\    movq 8(%rdx), %rdx
            \\
        ++ LOAD_IRQ_STACK("rcx") ++
            \\    movq 32(%rcx), %rcx
            \\
        ++ LOAD_IRQ_STACK("r8") ++
            \\    movq 24(%r8), %r8
            \\    # handleKernelException(vector, errorcode, RIP, RSP, RFLAGS, CR0, CR2, CR3, CR4)
            \\    movq %cr0, %r9
            \\    subq $8, %rsp
            \\    movq %cr4, %r11
            \\    push %r11
            \\    movq %cr3, %r11
            \\    push %r11
            \\    movq %cr2, %r11
            \\    push %r11
            \\    call handleKernelException
            \\    addq $32, %rsp
            \\    # Resume at the IP handleKernelException returns.
            \\
        ++ LOAD_IRQ_STACK("r8") ++
            \\    movq %rax, 8(%r8)
            \\    jmp interrupt_return
            \\
            \\# syscall: RFLAGS in r11, return address in rcx, flags masked by IA32_FMASK.
            \\.global handle_fastsyscall
            \\handle_fastsyscall:
            \\
        ++ LOAD_KERNEL_AS("rsp") ++ MAYBE_SWAPGS ++ LOAD_USER_CONTEXT_OFFSET(0) ++
            \\    pushq $-1             # Error -1 means entry via syscall
            \\    push %rcx             # NextIP
            \\    push %r11             # RFLAGS
            \\    push %r15
            \\    push %r9
            \\    push %r8
            \\    push %r10
            \\    push %rdx             # syscall number
            \\    push %r14
            \\    push %r13
            \\    push %r12
            \\    push %rbp
            \\    push %rbx
            \\    push %rax
            \\    push %rsi             # msgInfo register
            \\    push %rdi             # cap register
            \\
        ++ LOAD_KERNEL_STACK ++
            \\    # RSI, RDI and RDX are already the arguments for c_handle_syscall.
            \\    jmp c_handle_syscall
            \\
    );
}

pub extern fn handle_fastsyscall() callconv(.naked) void;

const handler_table: [256]*const anyopaque = blk: {
    @setEvalBranchQuota(1000000);
    var tbl: [256]*const anyopaque = undefined;
    for (0..256) |v| tbl[v] = @extern(*const anyopaque, .{ .name = std.fmt.comptimePrint("int_{x:0>2}", .{v}) });
    break :blk tbl;
};

/// Address of the entry stub for interrupt vector `v`, for the IDT.
pub fn handlerAddress(v: usize) u64 {
    return @intFromPtr(handler_table[v]);
}

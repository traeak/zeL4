// SPDX-License-Identifier: GPL-2.0-only
//
// Ported from seL4 src/arch/x86/64/c_traps.c, src/arch/x86/c_traps.c and
// src/arch/x86/api/faults.c (handleKernelException):
//   Copyright 2014, General Dynamics C4 Systems
//   Copyright 2020, Data61, CSIRO (ABN 41 687 119 230)
//
// Configuration: syscall (not sysenter), no hardware debug API,
// no VT-x; one core or SMP.

const std = @import("std");
const config = @import("config");
const t = @import("../../../types.zig");
const io = @import("../../../machine/io.zig");
const hw = @import("../../../plat/pc99/hardware.zig");
const irq = @import("../../../plat/pc99/interrupt.zig");
const syscall = @import("../../../api/syscall.zig");
const stack = @import("../../../machine/stack.zig");
const sd = @import("../model/statedata.zig");
const ks = @import("../../../model/statedata.zig");
const cspace = @import("../../../kernel/cspace.zig");
const api = @import("api");
const shared = @import("shared_types");
const m = @import("../machine.zig");
const smp = @import("model/smp.zig");
const lock = @import("../../../smp/lock.zig");
const fastpath = @import("../../../fastpath/fastpath.zig");

export fn c_nested_interrupt(i: i32) callconv(.c) void {
    // This is not a real entry point, so we do not grab locks or
    // run c_entry/exit_hooks, since this occurs only if we're already
    // running inside the kernel. Just record the irq and return
    std.debug.assert(sd.ARCH_NODE_STATE().x86KSPendingInterrupt == hw.int_invalid);
    sd.ARCH_NODE_STATE().x86KSPendingInterrupt = i;
}

// ---- entry and exit hooks (include/kernel/traps.h, arch traps.h) ----

/// Save the user's FS and GS bases (they can change them with FSGSBASE).
pub inline fn c_entry_hook() void {
    const cur = ks.NODE_STATE().ksCurThread;
    sd.setRegister(cur, sd.FS_BASE, m.x86_read_fs_base());
    sd.setRegister(cur, sd.GS_BASE, m.x86_read_gs_base());
}

/// Restore the FS and GS bases of the thread about to run.
pub inline fn c_exit_hook() void {
    const cur = ks.NODE_STATE().ksCurThread;
    m.x86_write_fs_base(sd.getRegister(cur, sd.FS_BASE));
    m.x86_write_gs_base(sd.getRegister(cur, sd.GS_BASE));
}

/// TRACK_KERNEL_ENTRIES (benchmark_track.h): upstream also sets it for
/// CONFIG_BENCHMARK_TRACK_KERNEL_ENTRIES, which is not ported.
const TRACK_KERNEL_ENTRIES = config.debug_build;

comptime {
    if (config.hardware_debug_api) @compileError("hardware debug exceptions are not ported");
    if (config.vtx) @compileError("VT-x entry (SysVMEnter, c_handle_vmexit) is not ported");
}

export fn c_handle_interrupt(i: i32, sys: i32) callconv(.c) noreturn {
    // Only grab the lock if we are not handling 'int_remote_call_ipi' interrupt
    // also flag this lock as IRQ lock if handling the irq interrupts.
    lock.NODE_LOCK_IF(i != hw.int_remote_call_ipi, hw.int_irq_min <= i and i <= hw.int_irq_max);

    c_entry_hook();
    if (i != hw.int_remote_call_ipi) lock.assertHeld();
    const cur = ks.NODE_STATE().ksCurThread;
    if (i == hw.int_page_fault) {
        // Error code is in Error. Pull out bit 4, which is whether it was
        // instruction or data.
        const vm_type: t.word_t = (cur.tcbArch.tcbContext.registers[sd.Error] >> 4) & 1;
        if (TRACK_KERNEL_ENTRIES) {
            ks.ksKernelEntry.setPath(.Entry_VMFault);
            ks.ksKernelEntry.setWord(vm_type);
        }
        _ = syscall.handleVMFaultEvent(vm_type);
    } else if (i < hw.int_irq_min) {
        if (TRACK_KERNEL_ENTRIES) {
            ks.ksKernelEntry.setPath(.Entry_UserLevelFault);
            ks.ksKernelEntry.setWord(@intCast(i));
        }
        _ = syscall.handleUserLevelFault(@intCast(i), cur.tcbArch.tcbContext.registers[sd.Error]);
    } else if (i < hw.int_trap_min) {
        sd.ARCH_NODE_STATE().x86KScurInterrupt = i;
        if (TRACK_KERNEL_ENTRIES) {
            ks.ksKernelEntry.setPath(.Entry_Interrupt);
            ks.ksKernelEntry.setWord(@intCast(i));
        }
        _ = syscall.handleInterruptEntry();
        // check for other pending interrupts
        irq.receivePendingIRQ();
    } else if (i == hw.int_spurious) {
        // fall through to restore_user_context and do nothing
    } else {
        // Interpret a trap as an unknown syscall. Adjust FaultIP to point to
        // the trapping INT instruction by subtracting 2.
        cur.tcbArch.tcbContext.registers[sd.FaultIP] -%= 2;
        // trap number is MSBs of the syscall number and the LSBS of EAX
        // (C int arithmetic: the shift wraps into the sign bit).
        const sys_num: i32 = @bitCast((@as(u32, @bitCast(i)) << 24) | (@as(u32, @bitCast(sys)) & 0x00ffffff));
        const sys_word: t.word_t = @bitCast(@as(i64, sys_num));
        if (TRACK_KERNEL_ENTRIES) {
            ks.ksKernelEntry.setPath(.Entry_UnknownSyscall);
            ks.ksKernelEntry.setWord(sys_word);
        }
        _ = syscall.handleUnknownSyscall(sys_word);
    }
    restore_user_context();
}

export fn c_x64_handle_interrupt(i: i32, sys: i32) callconv(.c) noreturn {
    const irq_stack = &sd.x64KSIRQStack[ks.CURRENT_CPU_INDEX()];
    const cur = ks.NODE_STATE().ksCurThread;
    sd.setRegister(cur, sd.Error, irq_stack[0]);
    // For an interrupt NextIP and FaultIP are both the instruction the CPU was
    // about to execute: the 5th value pushed by the hardware.
    sd.setRegister(cur, sd.NextIP, irq_stack[1]);
    sd.setRegister(cur, sd.FaultIP, irq_stack[1]);
    sd.setRegister(cur, sd.FLAGS, irq_stack[3]);
    sd.setRegister(cur, sd.RSP, irq_stack[4]);
    c_handle_interrupt(i, sys);
}

/// Record a syscall entry for debugging (benchmark_debug_syscall_start).
fn benchmark_debug_syscall_start(cptr: t.word_t, msgInfo: t.word_t, sys: t.word_t) void {
    const info: shared.seL4_MessageInfo_t = .{ .words = .{msgInfo} };
    const lu_ret = cspace.lookupCapAndSlot(ks.NODE_STATE().ksCurThread, cptr);
    ks.ksKernelEntry.setPath(.Entry_Syscall);
    ks.ksKernelEntry.setSyscallNo(0 -% sys);
    ks.ksKernelEntry.setCapType(@backingInt(lu_ret.cap.get_capType()));
    ks.ksKernelEntry.setInvocationTag(info.get_label());
}

/// `sys` is a syscall_t, a word (seL4 compares it as unsigned against
/// SYSCALL_MIN/MAX, the same range as these signed comparisons).
pub fn slowpath(sys: i64) noreturn {
    lock.assertHeld();
    // check for undefined syscall
    if (sys < api.SYSCALL_MIN or api.SYSCALL_MAX < sys) {
        // ksKernelEntry.word is already the syscall number
        if (TRACK_KERNEL_ENTRIES) ks.ksKernelEntry.setPath(.Entry_UnknownSyscall);
        // Contrary to the name, this handles all non-standard syscalls,
        // including the debug ones.
        _ = syscall.handleUnknownSyscall(@bitCast(sys));
    } else {
        if (TRACK_KERNEL_ENTRIES) ks.ksKernelEntry.setIsFastpath(false);
        _ = syscall.handleSyscall(@fromBackingInt(@intCast(sys)));
    }
    restore_user_context();
}

export fn c_handle_syscall(cptr: t.word_t, msgInfo: t.word_t, sys: t.word_t) callconv(.c) noreturn {
    const cur = ks.NODE_STATE().ksCurThread;
    // syscall leaves NextIP after the instruction; FaultIP is the instruction.
    // Must happen before NODE_LOCK_SYS so that lock exit via IPI stall restores
    // the correct program counter.
    sd.setRegister(cur, sd.FaultIP, sd.getRegister(cur, sd.NextIP) - 2);

    lock.NODE_LOCK_SYS();

    c_entry_hook();
    if (TRACK_KERNEL_ENTRIES) {
        benchmark_debug_syscall_start(cptr, msgInfo, sys);
        ks.ksKernelEntry.setIsFastpath(true);
    }
    if (config.fastpath) {
        lock.assertHeld();
        const syscall_no: i64 = @bitCast(sys);
        if (syscall_no == @backingInt(api.syscall_t.SysCall)) {
            fastpath.fastpath_call(cptr, msgInfo);
        } else if (syscall_no == @backingInt(api.syscall_t.SysReplyRecv)) {
            fastpath.fastpath_reply_recv(cptr, msgInfo);
        }
    }
    slowpath(@bitCast(sys));
}

export fn handleKernelException(
    vector: t.word_t,
    errcode: t.word_t,
    ip: t.word_t,
    sp: t.word_t,
    flags: t.word_t,
    cr0: t.word_t,
    cr2: t.word_t,
    cr3: t.word_t,
    cr4: t.word_t,
) callconv(.c) t.word_t {
    // A GP fault expected by x86_rdmsr_safe: resume where it asked.
    if (vector == hw.int_gp_fault and sd.ARCH_NODE_STATE().x86KSGPExceptReturnTo != 0) {
        const ret = sd.ARCH_NODE_STATE().x86KSGPExceptReturnTo;
        sd.ARCH_NODE_STATE().x86KSGPExceptReturnTo = 0;
        return ret;
    }
    io.printf("\n========== KERNEL EXCEPTION ==========\n", .{});
    io.printf("Vector:  0x{x}\n", .{vector});
    io.printf("ErrCode: 0x{x}\n", .{errcode});
    io.printf("IP:      0x{x}\n", .{ip});
    io.printf("SP:      0x{x}\n", .{sp});
    io.printf("FLAGS:   0x{x}\n", .{flags});
    io.printf("CR0:     0x{x}\n", .{cr0});
    io.printf("CR2:     0x{x} (page-fault address)\n", .{cr2});
    io.printf("CR3:     0x{x} (page-directory physical address)\n", .{cr3});
    io.printf("CR4:     0x{x}\n", .{cr4});
    io.printf("\nStack Dump:\n", .{});
    for (0..20) |i| {
        const addr = sp + i * 8;
        io.printf("*0x{x} == 0x{x}\n", .{ addr, @as(*const t.word_t, @ptrFromInt(addr)).* });
    }
    io.printf("\nHalting...\n", .{});
    m.halt();
}

/// Switch to the IRQ stack's interrupt frame for iretq. Under SMP the user's
/// GS base is already active (swapgs above), so swap twice to read
/// node_info: swapping gs twice here is worth it as it allows us to
/// efficiently set the user gs base previously.
/// With the SKIM window, load the user's address space as the last step
/// before returning: after it only the window is mapped, so the TCB must
/// already have been read. rsp is free here (one core: upstream's
/// "movq (x64KSCurrentUserCR3), %rsp; movq %rsp, %cr3").
pub const load_user_cr3 = if (config.kernel_skim_window and !config.enable_smp_support)
    "movq (x64KSCurrentUserCR3), %%rsp\n" ++
        "movq %%rsp, %%cr3\n"
else
    "";

/// With the SKIM window and SMP, the node's x64KSCurrentUserCR3 comes in rcx
/// (read before swapgs, while GS still finds the node), and the last pop,
/// of NextIP, goes through rsp: pop into rsp as we're done with the stack
/// for now and we need to preserve our rcx value as it has our next cr3 value.
pub const skim_smp = config.kernel_skim_window and config.enable_smp_support;

/// The end of a sysret: restore NextIP to rcx, and with the SKIM window load
/// the user's address space.
pub const pop_rcx_load_user_cr3 = if (skim_smp)
    "popq %%rsp\n" ++
        "movq %%rcx, %%cr3\n" ++
        "movq %%rsp, %%rcx\n"
else
    "popq %%rcx\n" ++ load_user_cr3;

/// The node's user CR3, for skim_smp, read while GS is the kernel's. The
/// empty asm keeps the read ahead of the swapgs that follows.
pub inline fn userCR3BeforeSwapgs() t.word_t {
    if (!skim_smp) return 0;
    const cr3 = sd.MODE_NODE_STATE().x64KSCurrentUserCR3;
    asm volatile (""
        :
        : [cr3] "r" (cr3),
    );
    return cr3;
}

const scratch = "%%gs:nodeSkimScratchOffset";

const iret_stack = if (skim_smp)
    // Swapping gs twice here is worth it as it allows us to efficiently set
    // the user gs base previously
    "swapgs\n" ++
        // now we stash rcx in the scratch space that we can access once we've
        // loaded the user cr3
        "movq %%rsp, " ++ scratch ++ "\n" ++
        std.fmt.comptimePrint("movq %%gs:{d}, %%rsp\n", .{@offsetOf(smp.nodeInfo_t, "irqStack")}) ++
        // change to the user address space and then load the value of rcx
        // that we stashed
        "movq %%rcx, %%cr3\n" ++
        "movq " ++ scratch ++ ", %%rcx\n" ++
        "addq $8, %%rsp\n" ++
        // Switch to the user GS value
        "swapgs\n"
else if (config.enable_smp_support)
    "swapgs\n" ++
        std.fmt.comptimePrint("movq %%gs:{d}, %%rsp\n", .{@offsetOf(smp.nodeInfo_t, "irqStack")}) ++
        "addq $8, %%rsp\n" ++
        // Switch to the user GS value
        "swapgs\n"
else
    "leaq x64KSIRQStack + 8, %%rsp\n";

pub export fn restore_user_context() callconv(.c) noreturn {
    stack.checkCanary(ks.CURRENT_CPU_INDEX());
    c_exit_hook();

    lock.NODE_UNLOCK_IF_HELD();

    // If an interrupt arrived while in the kernel, enter it again now.
    if (sd.ARCH_NODE_STATE().x86KSPendingInterrupt != hw.int_invalid) {
        const i = irq.servicePendingIRQ();
        asm volatile (
            \\movq %[stack_top], %%rsp
            \\movq $0, %%rsi
            \\movq %[irq], %%rdi
            \\call c_handle_interrupt
            :
            : [stack_top] "r" (@intFromPtr(&stack.kernel_stack_alloc[ks.CURRENT_CPU_INDEX()]) + stack.size),
              [irq] "r" (@as(t.word_t, @bitCast(i))),
            : .{ .memory = true });
        unreachable;
    }

    const cur = ks.NODE_STATE().ksCurThread;
    const irqstack = &sd.x64KSIRQStack[ks.CURRENT_CPU_INDEX()];

    const user_cr3 = userCR3BeforeSwapgs();
    if (config.enable_smp_support) m.swapgs();

    if (sd.getRegister(cur, sd.Error) == @as(t.word_t, @bitCast(@as(i64, -1)))) {
        if (config.kernel_skim_window) {
            // if we are using the SKIM window then we are trying to hide kernel
            // state from the user in the case of Meltdown where the kernel
            // region is effectively readable by the user. To prevent a storage
            // channel across threads through the irq stack, which is
            // indirectly controlled by the user, we need to clear the stack. We
            // perform this here since when we return *from* an interrupt we
            // must use this stack and cannot clear it. This means if we restore
            // from interrupt, then enter from a syscall and switch to a
            // different thread we must either on syscall entry, or before
            // leaving the kernel, clear the irq stack.
            irqstack[0] = 0;
            irqstack[1] = 0;
            irqstack[2] = 0;
            irqstack[3] = 0;
            irqstack[4] = 0;
            irqstack[5] = 0;
        }
        // Return from a syscall entry via sysret.
        const sysret_asm =
            \\movq %[regs], %%rsp
            \\popq %%rdi
            \\popq %%rsi
            \\popq %%rax
            \\popq %%rbx
            \\popq %%rbp
            \\popq %%r12
            \\popq %%r13
            \\popq %%r14
            \\popq %%rdx
            \\popq %%r10
            \\popq %%r8
            \\popq %%r9
            \\popq %%r15
            \\# restore RFLAGS
            \\popq %%r11
            \\# restore NextIP
            \\
        ++ pop_rcx_load_user_cr3 ++
            \\# clear RSP so as not to leak information to the user
            \\xor %%rsp, %%rsp
            \\sysretq
        ;
        if (skim_smp) asm volatile (sysret_asm
            :
            : [regs] "r" (&cur.tcbArch.tcbContext.registers[sd.RDI]),
              [cr3] "{rcx}" (user_cr3),
            : .{ .memory = true }) else asm volatile (sysret_asm
            :
            : [regs] "r" (&cur.tcbArch.tcbContext.registers[sd.RDI]),
            : .{ .memory = true });
        unreachable;
    }

    // Return via iretq: build the interrupt frame on the IRQ stack.
    // Have to zero this to prevent storage channel
    if (config.kernel_skim_window) irqstack[0] = 0;
    irqstack[1] = sd.getRegister(cur, sd.NextIP);
    irqstack[2] = sd.getRegister(cur, sd.CS);
    irqstack[3] = sd.getRegister(cur, sd.FLAGS);
    irqstack[4] = sd.getRegister(cur, sd.RSP);
    irqstack[5] = sd.getRegister(cur, sd.SS);
    const iret_asm =
        \\movq %[regs], %%rsp
        \\popq %%rdi
        \\popq %%rsi
        \\popq %%rax
        \\popq %%rbx
        \\popq %%rbp
        \\popq %%r12
        \\popq %%r13
        \\popq %%r14
        \\popq %%rdx
        \\popq %%r10
        \\popq %%r8
        \\popq %%r9
        \\popq %%r15
        \\# skip RFLAGS, Error, NextIP, RSP, and FaultIP
        \\addq $40, %%rsp
        \\popq %%r11
        \\
    ++ (if (skim_smp) "popq %%rsp\n" else "popq %%rcx\n") ++ load_user_cr3 ++ iret_stack ++
        \\iretq
    ;
    if (skim_smp) asm volatile (iret_asm
        :
        : [regs] "r" (&cur.tcbArch.tcbContext.registers[sd.RDI]),
          [cr3] "{rcx}" (user_cr3),
        : .{ .memory = true }) else asm volatile (iret_asm
        :
        : [regs] "r" (&cur.tcbArch.tcbContext.registers[sd.RDI]),
        : .{ .memory = true });
    unreachable;
}

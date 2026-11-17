// SPDX-License-Identifier: GPL-2.0-only
//
// Ported from seL4 src/arch/x86/64/c_traps.c, src/arch/x86/c_traps.c and
// src/arch/x86/api/faults.c (handleKernelException):
//   Copyright 2014, General Dynamics C4 Systems
//   Copyright 2020, Data61, CSIRO (ABN 41 687 119 230)
//
// M2 scope: interrupts and the iret exit path. User faults, unknown-syscall
// traps, syscalls and the sysret exit path come with M4; they fail loudly
// here if reached.

const std = @import("std");
const config = @import("config");
const t = @import("../../../types.zig");
const io = @import("../../../machine/io.zig");
const hw = @import("../../../plat/pc99/hardware.zig");
const irq = @import("../../../plat/pc99/interrupt.zig");
const syscall = @import("../../../api/syscall.zig");
const stack = @import("../../../machine/stack.zig");
const sd = @import("../model/statedata.zig");
const m = @import("../machine.zig");

export fn c_nested_interrupt(i: i32) callconv(.c) void {
    // Not a real entry point: just record the IRQ and return.
    std.debug.assert(sd.x86KSPendingInterrupt == hw.int_invalid);
    sd.x86KSPendingInterrupt = i;
}

export fn c_handle_interrupt(i: i32, sys: i32) callconv(.c) noreturn {
    _ = sys;
    if (i == hw.int_page_fault or i < hw.int_irq_min) {
        @panic("user-level faults are not handled yet (M4)");
    } else if (i < hw.int_trap_min) {
        sd.x86KScurInterrupt = i;
        syscall.handleInterruptEntry();
        // check for other pending interrupts
        irq.receivePendingIRQ();
    } else if (i == hw.int_spurious) {
        // fall through to restore_user_context and do nothing
    } else {
        @panic("unknown-syscall traps are not handled yet (M4)");
    }
    restore_user_context();
}

export fn c_x64_handle_interrupt(i: i32, sys: i32) callconv(.c) noreturn {
    const irq_stack = &sd.x64KSIRQStack[0];
    const cur = sd.ksCurThread;
    sd.setRegister(cur, sd.Error, irq_stack[0]);
    // For an interrupt NextIP and FaultIP are both the instruction the CPU was
    // about to execute: the 5th value pushed by the hardware.
    sd.setRegister(cur, sd.NextIP, irq_stack[1]);
    sd.setRegister(cur, sd.FaultIP, irq_stack[1]);
    sd.setRegister(cur, sd.FLAGS, irq_stack[3]);
    sd.setRegister(cur, sd.RSP, irq_stack[4]);
    c_handle_interrupt(i, sys);
}

export fn c_handle_syscall(cptr: t.word_t, msgInfo: t.word_t, sys: t.word_t) callconv(.c) noreturn {
    _ = cptr;
    _ = msgInfo;
    _ = sys;
    @panic("system calls are not handled yet (M4)");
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
    // (Upstream first checks x86KSGPExceptReturnTo, set by x86_rdmsr_safe,
    // which zeL4 does not use yet.)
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

export fn restore_user_context() callconv(.c) noreturn {
    stack.checkCanary();
    // If an interrupt arrived while in the kernel, enter it again now.
    if (sd.x86KSPendingInterrupt != hw.int_invalid) {
        const i = irq.servicePendingIRQ();
        asm volatile (
            \\movq %[stack_top], %%rsp
            \\movq $0, %%rsi
            \\movq %[irq], %%rdi
            \\call c_handle_interrupt
            :
            : [stack_top] "r" (@intFromPtr(&stack.kernel_stack_alloc) + stack.size),
              [irq] "r" (@as(t.word_t, @bitCast(i))),
            : .{ .memory = true });
        unreachable;
    }

    const cur = sd.ksCurThread;
    const irqstack = &sd.x64KSIRQStack[0];

    if (sd.getRegister(cur, sd.Error) == @as(t.word_t, @bitCast(@as(i64, -1)))) {
        // Return from a syscall entry via sysret.
        @panic("the sysret exit path is not ported yet (M4)");
    }

    // Return via iretq: build the interrupt frame on the IRQ stack.
    irqstack[1] = sd.getRegister(cur, sd.NextIP);
    irqstack[2] = sd.getRegister(cur, sd.CS);
    irqstack[3] = sd.getRegister(cur, sd.FLAGS);
    irqstack[4] = sd.getRegister(cur, sd.RSP);
    irqstack[5] = sd.getRegister(cur, sd.SS);
    asm volatile (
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
        \\addq $40, %%rsp
        \\popq %%r11
        \\popq %%rcx
        \\leaq x64KSIRQStack + 8, %%rsp
        \\iretq
        :
        : [regs] "r" (&cur.tcbArch.tcbContext.registers[sd.RDI]),
        : .{ .memory = true });
    unreachable;
}

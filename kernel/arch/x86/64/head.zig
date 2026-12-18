// SPDX-License-Identifier: GPL-2.0-only
//
// Ported from seL4 src/arch/x86/64/head.S and src/arch/x86/multiboot.S:
//   Copyright 2014, General Dynamics C4 Systems
//   Copyright 2020, Data61, CSIRO (ABN 41 687 119 230)
//
// Kernel entry from a Multiboot (1 or 2) loader: 32-bit protected mode with
// paging off. Builds boot page tables mapping the first 4 GiB both 1:1 and at
// the kernel window, enters long mode and jumps to the kernel at its virtual
// address, which calls boot_sys(multiboot_magic, multiboot_info). With SMP,
// also the other cores' entry from real mode, which ends in boot_node().
//
// Configuration handled here (v1 baseline, checked at comptime): 1 GiB pages
// required, fsgsbase instructions, syscall/sysret, no PCID; one core or SMP.

const config = @import("config");

comptime {
    if (!config.huge_page) @compileError("head.zig assumes CONFIG_HUGE_PAGE");
    if (!config.fsgsbase_inst) @compileError("head.zig assumes CONFIG_FSGSBASE_INST");
    if (!config.syscall) @compileError("head.zig assumes CONFIG_SYSCALL");
}

const std = @import("std");

// Multiboot 1 flags: 3 = modules page aligned + memory map (no graphics mode).
const mb1_magic = 0x1BADB002;
const mb1_flags = 3;

comptime {
    asm (std.fmt.comptimePrint(
            \\.section .mbh, "a", @progbits
            \\    .align 4
            \\    .long {d}
            \\    .long {d}
            \\    .long -({d} + {d})
            \\    .long 0, 0, 0, 0, 0
            \\    .long 0, 0, 0, 0
            \\    .align 8
            \\__mbi2_start:
            \\    .long 0xe85250d6
            \\    .long 0x0
            \\    .long (__mbi2_end - __mbi2_start)
            \\    .long -(0xe85250d6 + (__mbi2_end - __mbi2_start))
            \\    .word 0x0
            \\    .word 0x0
            \\    .long 0x8
            \\__mbi2_end:
            \\
        , .{ mb1_magic, mb1_flags, mb1_magic, mb1_flags }));
}

comptime {
    asm (std.fmt.comptimePrint(
            \\.section .phys.text, "ax", @progbits
            \\.code32
            \\
            \\print_string:
            \\1:
            \\    movw $0x3f8+5, %dx
            \\2:
            \\    inb  (%dx), %al
            \\    test $0x20, %al
            \\    jz   2b
            \\    sub  $5, %dx
            \\    movb (%ebx), %al
            \\    outb %al, %dx
            \\    incl %ebx
            \\    decl %ecx
            \\    jnz  1b
            \\    ret
            \\
            \\hang:
            \\1:
            \\    hlt
            \\    jmp  1b
            \\
            \\huge_page_check:
            \\    movl $0x80000001, %eax
            \\    cpuid
            \\    andl $0x04000000, %edx
            \\    jz   1f
            \\    ret
            \\1:
            \\    movl $huge_page_error_string, %ebx
            \\    movl $huge_page_error_size, %ecx
            \\    call print_string
            \\    call hang
            \\huge_page_error_string:
            \\    .ascii "Huge page not supported by the processor\r\n"
            \\    .set huge_page_error_size, . - huge_page_error_string
            \\
            \\setup_pml4:
            \\    call huge_page_check
            \\    movl %cr0, %eax
            \\    andl $0x7fffffff, %eax
            \\    movl %eax, %cr0
            \\    movl $boot_pml4, %edi
            \\    movl $0x0, %edx
            \\    movl $1024, %ecx
            \\1:
            \\    movl %edx, (%edi)
            \\    addl $4, %edi
            \\    loop 1b
            \\    movl $boot_pdpt, %edi
            \\    movl $1024, %ecx
            \\1:
            \\    movl %edx, (%edi)
            \\    addl $4, %edi
            \\    loop 1b
            \\    movl $boot_pml4, %edi
            \\    movl $boot_pdpt, %ecx
            \\    orl  $0x7, %ecx
            \\    movl %ecx, (%edi)
            \\    movl %ecx, 0x800(%edi)
            \\    movl %ecx, 4088(%edi)
            \\    movl $_boot_pd, %ecx
            \\    orl  $0x7, %ecx
            \\    movl $boot_pdpt, %edi
            \\    movl %ecx, (%edi)
            \\    movl %ecx, 4080(%edi)
            \\    addl $0x1000, %ecx
            \\    movl %ecx, 8(%edi)
            \\    addl $0x1000, %ecx
            \\    movl %ecx, 16(%edi)
            \\    addl $0x1000, %ecx
            \\    movl %ecx, 24(%edi)
            \\    /* Map first 4GiB into the _boot_pd. */
            \\    movl $_boot_pd, %edi
            \\    movl $2048, %ecx
            \\    movl $0x87, %edx
            \\2:
            \\    movl %edx, (%edi)
            \\    addl $0x200000, %edx
            \\    addl $8, %edi
            \\    loop 2b
            \\    ret
            \\
            \\syscall_check:
            \\    movl $0x80000001, %eax
            \\    xorl %ecx, %ecx
            \\    cpuid
            \\    andl $0x20000000, %edx
            \\    jz   1f
            \\    ret
            \\1:
            \\    movl $syscall_error_string, %ebx
            \\    movl $syscall_error_size, %ecx
            \\    call print_string
            \\    call hang
            \\syscall_error_string:
            \\    .ascii "SYSCALL/SYSRET instruction not supported by the processor\r\n"
            \\    .set syscall_error_size, . - syscall_error_string
            \\
            \\fsgsbase_enable:
            \\    movl $0x7, %eax
            \\    xorl %ecx, %ecx
            \\    cpuid
            \\    andl $1, %ebx
            \\    jz   1f
            \\    movl %cr4, %eax
            \\    orl  $0x10000, %eax
            \\    movl %eax, %cr4
            \\    ret
            \\1:
            \\    movl $fsgsbase_error_string, %ebx
            \\    movl $fsgsbase_error_size, %ecx
            \\    call print_string
            \\    call hang
            \\fsgsbase_error_string:
            \\    .ascii "fsgsbase instructions not supported by the processor\r\n"
            \\    .set fsgsbase_error_size, . - fsgsbase_error_string
            \\
            \\syscall_enable:
            \\    call syscall_check
            \\    movl $0xC0000080, %ecx
            \\    rdmsr
            \\    orl $0x1, %eax
            \\    wrmsr
            \\    ret
            \\
            \\enable_x64_mode:
            \\    movl $boot_pml4, %eax
            \\    movl %eax, %cr3
            \\    movl %cr4, %eax
            \\    orl $0x20, %eax
            \\    movl %eax, %cr4
            \\    movl $0xC0000080, %ecx
            \\    rdmsr
            \\    orl $0x100, %eax
            \\    wrmsr
            \\    movl %cr0, %eax
            \\    andl $0x9fffffff, %eax
            \\    orl $0x80000000, %eax
            \\    movl %eax, %cr0
            \\    ret
            \\
            \\common_init:
            \\    movl %cr0, %eax
            \\    andl $0x7fffffff, %eax
            \\    movl %eax, %cr0
            \\    call fsgsbase_enable
            \\    call setup_pml4
            \\    call enable_x64_mode
            \\    lgdt _gdt64_ptr
            \\    call syscall_enable
            \\    ret
            \\
            \\.global _start
            \\.type _start, @function
            \\_start:
            \\    movl %eax, %edi
            \\    movl %ebx, %esi
            \\    leal boot_stack_top, %esp
            \\    pushl $0
            \\    popf
            \\    pushl $0
            \\    pushl %esi
            \\    pushl $0
            \\    pushl %edi
            \\    call common_init
            \\    ljmp $8, $_start64
            \\
            \\.code64
            \\_start64:
            \\    movabs $_entry_64, %rax
            \\    jmp *%rax
            \\
            \\.section .phys.data, "aw", @progbits
            \\.align 16
            \\_gdt64:
            \\    .quad 0x0000000000000000
            \\    .word 0
            \\    .word 0
            \\    .byte 0
            \\    .byte 0x98
            \\    .byte 0x20
            \\    .byte 0
            \\    .word 0
            \\    .word 0
            \\    .byte 0
            \\    .byte 0x90
            \\    .byte 0
            \\    .byte 0
            \\_gdt64_ptr:
            \\    .word (3 * 8) - 1
            \\    .long _gdt64
            \\
            \\.section .phys.bss, "aw", @nobits
            \\.align 4096
            \\.global boot_pml4
            \\boot_pml4:
            \\    .fill 4096
            \\.global boot_pdpt
            \\boot_pdpt:
            \\    .fill 4096
            \\_boot_pd:
            \\    .fill 16384
            \\
            \\.section .boot.text, "ax", @progbits
            \\.code64
            \\_entry_64:
            \\    movq $0xffffffff80000000, %rax
            \\    addq %rax, %rsp
            \\    addq %rax, %rbp
            \\    pop %rdi
            \\    pop %rsi
            \\    leaq kernel_stack_alloc + {d}(%rip), %rsp
            \\    movabs $restore_user_context, %rax
            \\    push %rax
            \\    jmp boot_sys
            \\
        , .{1 << config.kernel_stack_bits}));
}

// The other cores start here. copy_boot_code_aps (smp_sys.zig) copies
// boot_cpu_start..boot_cpu_end to BOOT_NODE_PADDR, where the startup IPI
// begins in real mode; the first far jump goes to the linked copy.
comptime {
    if (config.enable_smp_support) asm (std.fmt.comptimePrint(
            \\.section .phys.text, "ax", @progbits
            \\
            \\.global boot_cpu_start
            \\boot_cpu_start:
            \\.code16
            \\    /* Set DS equal to CS and load GDTR register with GDT pointer. */
            \\    movw %cs, %ax
            \\    movw %ax, %ds
            \\    lgdt _boot_gdt_ptr - boot_cpu_start
            \\
            \\    /* Enable protected mode. */
            \\    movl %cr0, %eax
            \\    orl  $1,   %eax
            \\    movl %eax, %cr0
            \\
            \\    /* Reload CS with a far jump. */
            \\    ljmpl $0x08, $1f
            \\
            \\.code32
            \\1:
            \\    /* Load DS/ES/SS with kernel data segment selector. */
            \\    movw $0x10, %ax
            \\    movw %ax,   %ds
            \\    movw %ax,   %es
            \\    movw %ax,   %ss
            \\
            \\    /* Use temporary kernel boot stack pointer. */
            \\    leal boot_stack_top, %esp
            \\
            \\    /* Reset EFLAGS register (also disables interrupts etc.). */
            \\    pushl $0
            \\    popf
            \\
            \\    call common_init
            \\
            \\    /* Reload CS with long bit to enable long mode. */
            \\    ljmp $8, $_start_ap64
            \\    jmp 1b
            \\
            \\.code64
            \\_start_ap64:
            \\    /* Leave phys code behind and jump to the high kernel virtual address. */
            \\    movabs $_entry_ap64, %rax
            \\    jmp *%rax
            \\
            \\_boot_gdt_ptr:
            \\    .word   (3 * 8) - 1 /* Limit: 3 segments * 8 bytes - 1 byte */
            \\    .long   _boot_gdt   /* Address of boot GDT */
            \\
            \\/* GDT for getting us through 32-bit protected mode. */
            \\    .align 16
            \\_boot_gdt:
            \\    .quad 0x0000000000000000 /* Null segment */
            \\    .quad 0x00cf9b000000ffff /* 4GB kernel code segment */
            \\    .quad 0x00cf93000000ffff /* 4GB kernel data segment */
            \\
            \\.global boot_cpu_end
            \\boot_cpu_end:
            \\
            \\.section .boot.text, "ax", @progbits
            \\.code64
            \\_entry_ap64:
            \\    /* Get the index of this cpu. */
            \\    movq smp_aps_index(%rip), %rcx
            \\
            \\    /* Switch to a real kernel stack. */
            \\    leaq kernel_stack_alloc(%rip), %rsp
            \\    inc %rcx
            \\    shlq ${d}, %rcx
            \\    addq %rcx, %rsp
            \\
            \\    movabs $restore_user_context, %rax
            \\    push %rax
            \\    jmp boot_node
            \\
        , .{config.kernel_stack_bits}));
}

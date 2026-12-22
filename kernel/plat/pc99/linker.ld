/*
 * SPDX-License-Identifier: GPL-2.0-only
 *
 * Ported from seL4 src/plat/pc99/linker.lds:
 *   Copyright 2014, General Dynamics C4 Systems
 *
 * x86_64 pc99 kernel image. The image is loaded at physical 1 MiB; boot code
 * runs at physical addresses, the rest at KERNEL_ELF_BASE = PPTR_TOP + 1 MiB.
 * Differences from upstream: section patterns use wildcards (LLVM emits
 * .text.*, .data.*, .bss.* names); section addresses are aligned explicitly,
 * since LLD (unlike GNU ld here) uses an explicit address as given, which
 * left page tables misaligned. With the SKIM window (build.zig makes that
 * variant of this script: the two ALIGN(8K) and ALIGN(64) marked below become
 * ALIGN(2M)), the window is ki_skim_start to ki_skim_end: the text, read-only
 * data and the .skim sections, on 2 MiB pages of their own; with SMP too,
 * the SKIM-SMP marker becomes upstream's nodeSkimScratchOffset, the
 * distance from node_info to nodeSkimScratch.
 */

ENTRY(_start)

KLOAD_PADDR = 0x00100000;
KLOAD_VADDR = 0xffffffff80100000;
KERNEL_OFFSET = KLOAD_VADDR - KLOAD_PADDR;
/* SKIM-SMP: nodeSkimScratchOffset */

PHDRS {
    phys PT_LOAD FILEHDR PHDRS ;
    boot PT_LOAD ;
    virt PT_LOAD ;
}

SECTIONS
{
    /* load kernel to 1M to avoid the famous IA-32 memory holes below */
    . = KLOAD_PADDR + SIZEOF_HEADERS;

    /* code/data only needed during bootstrapping, linked to physical addresses */
    .phys ALIGN(16) :
    {
        KEEP(*(.mbh))
        *(.phys.text)
        *(.phys.data)
        . = . + 1;
    } :phys

    .phys.bss ALIGN(ADDR(.phys) + SIZEOF(.phys) + 4K, 4K) (NOLOAD) :
    {
        . = ALIGN(16);
        boot_stack_bottom = .;
        . = . + 2K;
        boot_stack_top = .;
        *(.phys.bss)
    } :phys

    . = ALIGN(4K) + KERNEL_OFFSET;
    . = . + (ABSOLUTE(ADDR(.phys) + SIZEOF(.phys)) & (4K - 1));

    .boot ALIGN(16) : AT(ADDR(.boot) - KERNEL_OFFSET)
    {
        *(.boot.text)
        *(.boot.data)
    } :boot

    .boot.bss ALIGN(16) (NOLOAD) : AT(ADDR(.boot.bss) - KERNEL_OFFSET)
    {
        *(.boot.bss)
    } :boot

    . = ALIGN(8K); /* SKIM: 2M */
    ki_boot_end = .;
    ki_skim_start = .;

    . = . + (ABSOLUTE(ADDR(.boot) + SIZEOF(.boot)) & (8K - 1));

    .text ALIGN(64) : AT(ADDR(.text) - KERNEL_OFFSET)
    {
        *(.text .text.*)
    } :virt

    .rodata ALIGN(64) : AT(ADDR(.rodata) - KERNEL_OFFSET)
    {
        *(.rodata .rodata.*)
    } :virt

    .skim_data ALIGN(64) : AT(ADDR(.skim_data) - KERNEL_OFFSET)
    {
        *(.skim.data .skim.data.*)
    } :virt

    .skim_bss ALIGN(64) (NOLOAD) : AT(ADDR(.skim_bss) - KERNEL_OFFSET)
    {
        *(.skim.bss .skim.bss.*)
    } :virt

    . = ALIGN(64); /* SKIM: 2M */
    ki_skim_end = .;

    .data ALIGN(64) : AT(ADDR(.data) - KERNEL_OFFSET)
    {
        *(.data .data.*)
    } :virt

    .bss ALIGN(MAX(4K, ALIGNOF(.bss))) (NOLOAD) : AT(ADDR(.bss) - KERNEL_OFFSET)
    {
        *(.bss .bss.*)
        *(COMMON)
    } :virt

    . = ALIGN(4K);
    ._idle_thread . (NOLOAD): AT(ADDR(._idle_thread) - KERNEL_OFFSET)
    {
        __idle_thread_start = .;
        *(._idle_thread)
        __idle_thread_end = .;
    } :virt

    . = ALIGN(4K);
    ki_end = .;

    /DISCARD/ :
    {
        *(.eh_frame*)
        *(.note.gnu.build-id)
        *(.comment)
    }
}

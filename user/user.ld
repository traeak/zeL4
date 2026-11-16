/* SPDX-License-Identifier: BSD-2-Clause */
/* Static layout for x86_64 seL4 root tasks: loaded at 4 MiB, page-aligned segments. */
ENTRY(_start)
SECTIONS
{
    . = 0x400000;
    .text   : ALIGN(4096) { *(.text .text.*) }
    .rodata : ALIGN(4096) { *(.rodata .rodata.*) }
    .data   : ALIGN(4096) { *(.data .data.*) }
    .bss    : ALIGN(4096) { *(.bss .bss.*) *(COMMON) }
    /DISCARD/ : { *(.eh_frame*) *(.comment) }
}

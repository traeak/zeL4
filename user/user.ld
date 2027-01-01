/* SPDX-License-Identifier: BSD-2-Clause */
/* Static layout for x86_64 seL4 root tasks: loaded at 4 MiB, page-aligned segments. */
ENTRY(_start)
SECTIONS
{
    . = 0x400000;
    __image_start = .;
    .text   : ALIGN(4096) { *(.text .text.*) }
    .rodata : ALIGN(4096) { *(.rodata .rodata.*) }
    .data   : ALIGN(4096) { *(.data .data.*) }
    /* The thread-local storage image (one PT_TLS segment): initialised data,
     * then zero-initialised. user/rt copies it into each thread's TLS block. */
    .tdata  : ALIGN(64) { __tdata_start = .; *(.tdata .tdata.*) __tdata_end = .; }
    .tbss   : { *(.tbss .tbss.*) *(.tcommon) __tbss_end = .; }
    __tls_align = MAX(ALIGNOF(.tdata), ALIGNOF(.tbss));
    .bss    : ALIGN(4096) { *(.bss .bss.*) *(COMMON) }
    /* The initial thread's stack (user/rt), above a page for nobody: it is in no
     * segment, so a process has nothing there, and a root task takes away what
     * the kernel maps. AT starts a segment of its own. */
    . = ALIGN(4096);
    __stack_guard = .;
    . += 4096;
    .stack  : AT(ADDR(.stack)) { *(.sbss.stack) }
    __image_end = .;
    /DISCARD/ : { *(.eh_frame*) *(.comment) }
}

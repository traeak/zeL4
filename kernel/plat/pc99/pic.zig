// SPDX-License-Identifier: GPL-2.0-only
//
// Ported from seL4 src/plat/pc99/machine/pic.c:
//   Copyright 2014, General Dynamics C4 Systems
//
// Legacy 8259 PIC: remapped and masked at boot (the kernel uses the IOAPIC).

const m = @import("../../arch/x86/machine.zig");

const PIC1_BASE = 0x20;
const PIC2_BASE = 0xa0;

pub fn pic_remap_irqs(interrupt: u8) void {
    m.out8(PIC1_BASE, 0x11);
    m.out8(PIC2_BASE, 0x11);
    m.out8(PIC1_BASE + 1, interrupt);
    m.out8(PIC2_BASE + 1, interrupt + 8);
    m.out8(PIC1_BASE + 1, 0x04);
    m.out8(PIC2_BASE + 1, 0x02);
    m.out8(PIC1_BASE + 1, 0x01);
    m.out8(PIC2_BASE + 1, 0x01);
    m.out8(PIC1_BASE + 1, 0x0);
    m.out8(PIC2_BASE + 1, 0x0);
}

/// Mask all IRQs; assumes pic_remap_irqs has already run.
pub fn pic_disable() void {
    m.out8(PIC1_BASE + 1, 0xff);
    m.out8(PIC2_BASE + 1, 0xff);
}

// SPDX-License-Identifier: GPL-2.0-only
//
// Ported from seL4 src/plat/pc99/machine/pit.c:
//   Copyright 2014, General Dynamics C4 Systems
//
// The 8254 PIT, used only to calibrate the APIC timer at boot.

const m = @import("../../arch/x86/machine.zig");

const PIT_MODE = 0x43;
const PIT_CH0 = 0x40;
const PIT_HZ = 1193182;
pub const PIT_WRAPAROUND_MS = 50;

pub fn pit_init() void {
    const divisor: u16 = (PIT_HZ * PIT_WRAPAROUND_MS) / 1000;
    m.out8(PIT_MODE, 0x34); // Set mode 2 and wait for divisor bytes
    m.out8(PIT_CH0, @truncate(divisor)); // Set low byte of divisor
    m.out8(PIT_CH0, @truncate(divisor >> 8)); // Set high byte of divisor
}

fn readCount() u16 {
    m.out8(PIT_MODE, 0x00);
    var count: u16 = m.in8(PIT_CH0);
    count |= @as(u16, m.in8(PIT_CH0)) << 8;
    return count;
}

pub fn pit_wait_wraparound() void {
    var count = readCount();
    var count_old = count;
    while (count <= count_old) {
        count_old = count;
        count = readCount();
    }
}

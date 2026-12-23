// SPDX-License-Identifier: BSD-2-Clause
//
// Registers of Intel's 82574 network controller, QEMU's `e1000e`, from its
// datasheet: those that make it interrupt, for user/devices and its child
// (e1000e.zig). Its interrupts have causes: each has a bit in these, and in
// `vectors` an entry of the MSI-X table.

pub const control = 0x0000;
/// Forget everything, transfers too. Clears itself.
pub const control_reset: u32 = 1 << 26;
/// What has been raised. Reading it clears it. Until then the controller may
/// interrupt for the same cause a second time, from a timer.
pub const causes = 0x00c0;
/// Raises causes, as if they had happened.
pub const raise = 0x00c8;
pub const enable = 0x00d0;
pub const disable = 0x00d8;
pub const vectors = 0x00e4;
pub const receive: u32 = 1 << 20;
pub const transmit: u32 = 1 << 22;
/// Receive queue 0 by entry 0, transmit queue 0 by entry 4.
pub const receive_by_0_transmit_by_4: u32 = (8 | 0) | (8 | 4) << 8;

/// Stop whatever the firmware left it doing: before it may be a bus master.
pub fn reset(registers: usize) void {
    reg(registers, disable).* = 0xffff_ffff;
    reg(registers, control).* |= control_reset;
    // It wants some microseconds before it is read again. These ticks are
    // more than that on any processor.
    const start = rdtsc();
    while (rdtsc() - start < 1_000_000) asm volatile ("pause");
    while (reg(registers, control).* & control_reset != 0) asm volatile ("pause");
    reg(registers, disable).* = 0xffff_ffff;
    _ = reg(registers, causes).*;
}

pub fn reg(registers: usize, offset: usize) *volatile u32 {
    return @ptrFromInt(registers + offset);
}

fn rdtsc() u64 {
    var hi: u32 = undefined;
    const lo = asm volatile ("rdtsc"
        : [lo] "={eax}" (-> u32),
          [hi] "={edx}" (hi),
    );
    return @as(u64, hi) << 32 | lo;
}

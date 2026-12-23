// SPDX-License-Identifier: BSD-2-Clause
//
// What user/devices and its child e1000e.zig agree on, as edu_protocol.zig.

/// The device's first memory BAR, all of it and nothing else.
pub const registers = 0x2000_0000_0000;
pub const registers_len = 1 << 17;
/// Where the MSI-X table is not: nothing is mapped here.
pub const table = registers + registers_len;

/// The slot of the notification the interrupts signal: it can be waited on.
pub const slot_interrupt = 8;

/// Words: what the notification had when the child began. The device is quiet,
/// and may be a bus master from the answer on.
pub const label_quiet = 0x210;
/// Words: the badges the child was woken with, and the causes it then read.
/// No more of these interrupts are on their way after the answer.
pub const label_interrupted = 0x211;
/// No words. The child is about to leave the device in the middle of things.
pub const label_leaving = 0x212;

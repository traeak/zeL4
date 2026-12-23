// SPDX-License-Identifier: BSD-2-Clause
//
// What user/devices and its child (edu.zig) agree on: where the child finds
// the device's registers, and the labels of its messages (below
// rt.process.exit_label and above the fault types).

/// The device's first memory BAR, all of it and nothing else.
pub const registers = 0x2000_0000_0000;
pub const registers_len = 1 << 20;

/// Words: identification, what the inverted word read, a factorial.
pub const label_answers = 0x200;
/// Words: 1 if the device said it was done with a transfer.
pub const label_transfer = 0x201;
/// Words: what the notification had before; then the badges the child's wait
/// returned, the device's reason, and a factorial.
pub const label_interrupted = 0x202;
/// Words: 1 if the device was still at it when the child went to sleep, the
/// badges it was woken with, the device's reason, and 1 if it was at it then.
pub const label_second_transfer = 0x204;
/// Words: what the notification had after the child tried to signal it.
pub const label_signalled = 0x203;

/// The slot of the notification, which the child has from the answer to
/// label_transfer on.
pub const slot_interrupt = 8;

pub const inverted_word = 0x1234_5678;
pub const factorial_of = 10;
/// With the interrupt.
pub const second_factorial_of = 12;

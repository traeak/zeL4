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

pub const inverted_word = 0x1234_5678;
pub const factorial_of = 10;

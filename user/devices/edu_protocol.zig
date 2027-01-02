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

/// The answer to label_transfer has two words: where the device finds the
/// buffers. Both are of buffer_len bytes, and are mapped by then. The device
/// may read the first and write the second.
pub const buffer_out = 0x2000_1000_0000;
pub const buffer_in = 0x2000_2000_0000;
pub const buffer_len = 2 * 4096 + 0x100;
/// What the child has the device copy from one to the other: over the end of a
/// page.
pub const copy_at = 0x880;
pub const copy_len = 4096;

/// Words: the bytes of the second buffer that arrived, those beside them that
/// are still 0, and how often the child was woken.
pub const label_copied = 0x205;
/// The device was told to write behind the second buffer's last page. Words:
/// as for label_copied, once more.
pub const label_behind = 0x206;

/// From a child that is there for the last transfer only, no words. The answer: where
/// the device finds the second buffer.
pub const label_last = 0x207;
/// Added to the child's argument, a page's address, for such a one.
pub const only_last = 1;

/// The slot of the notification, which the child has from the answer to
/// label_transfer on.
pub const slot_interrupt = 8;

pub const inverted_word = 0x1234_5678;
pub const factorial_of = 10;
/// With the interrupt.
pub const second_factorial_of = 12;

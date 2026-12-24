// SPDX-License-Identifier: BSD-2-Clause
//
// What user/net and its children, the drivers of the two cards, agree on (M14).

/// Where a driver has its card's registers and its memory, and the slot of its
/// interrupt's notification, to wait on.
pub const registers = 0x2000_0000_0000;
pub const memory = 0x2000_1000_0000;
pub const slot_interrupt = 8;

// Its calls to its parent, in this order.
/// The card was reset, and may be a bus master. Words: its address, and whether
/// it was on before that and after.
pub const label_quiet = 0x400;
/// No words. The answer: where the card finds the memory, and the address of
/// the other card.
pub const label_ready = 0x401;
/// It receives.
pub const label_up = 0x402;
/// The answer comes when both receive.
pub const label_go = 0x403;
/// Words: frames received, the shortest, the longest, and how many the card had
/// no buffer for.
pub const label_done = 0x404;

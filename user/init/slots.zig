// SPDX-License-Identifier: BSD-2-Clause
//
// Where user/init puts what its programs get, besides the keys (M21 step 3).

/// The time service, and for the sleepers the notification it signals.
pub const time = 9;
pub const woken = 10;
/// The time service again, as a client that it has no room for.
pub const beyond = 11;
/// The badge of what wakes `lines`. No driver has it.
pub const badge_woken: u64 = 1 << 32;

// SPDX-License-Identifier: BSD-2-Clause
//
// What user/spawn and its child agree on: message labels (all below
// rt.process.exit_label and above the fault types) and the values the
// child checks in its image.

pub const label_image = 0x100;
pub const label_count = 0x101;
pub const label_add = 0x102;
pub const label_target = 0x103;
pub const label_probe = 0x104;
/// Word: the page below its stack.
pub const label_guard = 0x105;

pub const data_value: u64 = 0x5eed_0000_da7a_0001;
pub const tls_value: u64 = 0x5eed_0000_7105_0002;
pub const rodata_value = "the child's read-only data";

/// Where child 1 writes before anything is mapped there.
pub const demand_addr: u64 = 0x1000_0000_0000;
pub const demand_value: u64 = 0x5a5a_5a5a;

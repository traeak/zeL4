// SPDX-License-Identifier: GPL-2.0-only
//
// Ported from seL4 src/plat/pc99/machine/hardware.c:
//   Copyright 2014, General Dynamics C4 Systems

const config = @import("config");
const kboot = @import("../../kernel/boot.zig");

pub fn platAddDevices() bool {
    // Remove the MSI region: poking at it is undefined and may let the user
    // generate arbitrary MSI interrupts. Only relevant if it would otherwise
    // be in the user device region.
    if (0xFFFFFFF8 < config.paddr_user_device_top) {
        if (!kboot.reserve_region(.{ .start = 0xFFFFFFF8, .end = 0xFFFFFFF8 + 8 })) return false;
    }
    return true;
}

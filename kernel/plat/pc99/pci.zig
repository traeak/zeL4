// SPDX-License-Identifier: GPL-2.0-only
//
// Ported from seL4 include/plat/pc99/plat/machine/pci.h (the PCI_*_MAX
// limits are in arch/x86/object/interrupt.zig):
//   Copyright 2014, General Dynamics C4 Systems

pub const dev_id_t = u32;

pub inline fn get_pci_bus(x: dev_id_t) u32 {
    return (x >> 8) & 0xff;
}

pub inline fn get_pci_dev(x: dev_id_t) u32 {
    return (x >> 3) & 0x1f;
}

pub inline fn get_pci_fun(x: dev_id_t) u32 {
    return x & 0x7;
}

pub inline fn get_dev_id(bus: u32, dev: u32, fun: u32) dev_id_t {
    return (bus << 8) | (dev << 3) | fun;
}

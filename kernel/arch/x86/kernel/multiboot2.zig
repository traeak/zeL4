// SPDX-License-Identifier: GPL-2.0-only
//
// Ported from seL4 include/arch/x86/arch/kernel/multiboot2.h:
//   Copyright 2017, Genode Labs GmbH
//
// Multiboot 2 boot information as read by try_boot_sys_mbi2. The structures
// are packed in the C header; fields here are align(1) to match.

const std = @import("std");

pub const MULTIBOOT2_MAGIC = 0x36d76289;

pub const multiboot2_header_t = extern struct {
    total_size: u32 align(1),
    unknown: u32 align(1),
};

pub const multiboot2_tag_t = extern struct {
    type: u32 align(1),
    size: u32 align(1),
};

pub const multiboot2_memory_t = extern struct {
    addr: u64 align(1),
    size: u64 align(1),
    type: u32 align(1),
    reserved: u32 align(1),
};

pub const multiboot2_module_t = extern struct {
    start: u32 align(1),
    end: u32 align(1),
    string: [1]u8,
};

pub const multiboot2_fb_t = extern struct {
    addr: u64 align(1),
    pitch: u32 align(1),
    width: u32 align(1),
    height: u32 align(1),
    bpp: u8,
    type: u8,
};

// enum multiboot2_tags
pub const MULTIBOOT2_TAG_END = 0;
pub const MULTIBOOT2_TAG_CMDLINE = 1;
pub const MULTIBOOT2_TAG_MODULE = 3;
pub const MULTIBOOT2_TAG_MEMORY = 6;
pub const MULTIBOOT2_TAG_FB = 8;
pub const MULTIBOOT2_TAG_ACPI_1 = 14;
pub const MULTIBOOT2_TAG_ACPI_2 = 15;

comptime {
    // Sizes of the packed C structures.
    std.debug.assert(@sizeOf(multiboot2_header_t) == 8);
    std.debug.assert(@sizeOf(multiboot2_tag_t) == 8);
    std.debug.assert(@sizeOf(multiboot2_memory_t) == 24);
    std.debug.assert(@sizeOf(multiboot2_module_t) == 9);
    std.debug.assert(@sizeOf(multiboot2_fb_t) == 22);
}

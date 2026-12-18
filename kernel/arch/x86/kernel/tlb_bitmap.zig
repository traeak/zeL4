// SPDX-License-Identifier: GPL-2.0-only
//
// The TLB bitmap (SMP only): which cores may hold translations of a vspace,
// kept in its top-level table's not-present entries just below the kernel
// window. Ported from seL4 include/arch/x86/arch/kernel/tlb_bitmap.h and
// include/arch/x86/arch/kernel/tlb_bitmap_defs.h:
//   Copyright 2020, Data61, CSIRO (ABN 41 687 119 230)

const std = @import("std");
const config = @import("config");
const s = @import("structures");
const t = @import("../../../types.zig");
const hw = @import("../../../plat/pc99/hardware.zig");

const word_t = t.word_t;

/// Bit zero for entries in PD are present bits and should always be 0
pub const TLBBITMAP_ENTRIES_PER_ROOT = hw.TLBBITMAP_ENTRIES_PER_ROOT;
pub const TLBBITMAP_ROOT_ENTRIES = hw.TLBBITMAP_ROOT_ENTRIES;
pub const TLBBITMAP_ROOT_INDEX = t.GET_PML4_INDEX(hw.TLBBITMAP_PPTR);

/// Total number of usable bits in TLBbitmap
pub const TLBBITMAP_ROOT_BITS = TLBBITMAP_ENTRIES_PER_ROOT * TLBBITMAP_ROOT_ENTRIES;

inline fn TLBBITMAP_ROOT_MAKE_INDEX(cpu: word_t) word_t {
    return TLBBITMAP_ROOT_INDEX + cpu / TLBBITMAP_ENTRIES_PER_ROOT;
}

inline fn TLBBITMAP_ROOT_MAKE_BIT(cpu: word_t) word_t {
    return t.BIT(cpu % TLBBITMAP_ENTRIES_PER_ROOT + 1);
}

pub fn tlb_bitmap_init(root: [*]s.pml4e_t) void {
    for (0..TLBBITMAP_ROOT_ENTRIES) |i| {
        // x86_make_empty_root_mapping
        root[TLBBITMAP_ROOT_INDEX + i] = s.pml4e_t.new(0, 0, 0, 0, 0, 0, 0, 0);
    }
}

pub fn tlb_bitmap_set(root: [*]s.pml4e_t, cpu: word_t) void {
    std.debug.assert(cpu < TLBBITMAP_ROOT_BITS and cpu <= t.seL4_WordBits);
    root[TLBBITMAP_ROOT_MAKE_INDEX(cpu)].words[0] |= TLBBITMAP_ROOT_MAKE_BIT(cpu);
}

pub fn tlb_bitmap_unset(root: [*]s.pml4e_t, cpu: word_t) void {
    std.debug.assert(cpu < TLBBITMAP_ROOT_BITS and cpu <= t.seL4_WordBits);
    root[TLBBITMAP_ROOT_MAKE_INDEX(cpu)].words[0] &= ~TLBBITMAP_ROOT_MAKE_BIT(cpu);
}

pub fn tlb_bitmap_get(root: [*]const s.pml4e_t) word_t {
    var bitmap: word_t = 0;

    for (0..TLBBITMAP_ROOT_ENTRIES) |i| {
        var entry = root[TLBBITMAP_ROOT_INDEX + i].words[0];
        // skip present bit
        entry >>= 1;

        const shift = i * TLBBITMAP_ENTRIES_PER_ROOT;
        bitmap |= entry << @intCast(shift);
    }
    return bitmap;
}

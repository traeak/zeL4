// SPDX-License-Identifier: GPL-2.0-only
//
// Basic kernel types. Ported from seL4 include/basic_types.h,
// include/arch/x86/arch/types.h and include/util.h:
//   Copyright 2014, General Dynamics C4 Systems

pub const word_t = u64;
pub const sword_t = i64;
pub const paddr_t = u64;
pub const pptr_t = u64;
pub const vptr_t = u64;
pub const cpu_id_t = u32;

pub const seL4_WordBits = 64;
pub const seL4_PageBits = 12;
pub const seL4_LargePageBits = 21;
pub const seL4_HugePageBits = 30;
pub const PAGE_BITS = seL4_PageBits;
pub const LARGE_PAGE_BITS = seL4_LargePageBits;

pub const PML4_INDEX_BITS = 9;
pub const PDPT_INDEX_BITS = 9;
pub const PD_INDEX_BITS = 9;
pub const PT_INDEX_BITS = 9;
pub const PML4_INDEX_OFFSET = PAGE_BITS + PT_INDEX_BITS + PD_INDEX_BITS + PDPT_INDEX_BITS;
pub const PDPT_INDEX_OFFSET = PAGE_BITS + PT_INDEX_BITS + PD_INDEX_BITS;
pub const PD_INDEX_OFFSET = PAGE_BITS + PT_INDEX_BITS;
pub const PT_INDEX_OFFSET = PAGE_BITS;

/// A physical region [start, end).
pub const p_region_t = extern struct { start: paddr_t, end: paddr_t };
/// A virtual region [start, end).
pub const v_region_t = extern struct { start: vptr_t, end: vptr_t };
/// A kernel-virtual region [start, end).
pub const region_t = extern struct { start: pptr_t, end: pptr_t };

pub inline fn BIT(n: anytype) word_t {
    return @as(word_t, 1) << @intCast(n);
}

pub inline fn MASK(n: anytype) word_t {
    return BIT(n) -% 1;
}

pub inline fn ROUND_UP(x: word_t, n: anytype) word_t {
    return (x +% MASK(n)) & ~MASK(n);
}

pub inline fn ROUND_DOWN(x: word_t, n: anytype) word_t {
    return x & ~MASK(n);
}

pub inline fn IS_ALIGNED(x: word_t, n: anytype) bool {
    return x & MASK(n) == 0;
}

pub inline fn GET_PML4_INDEX(x: word_t) word_t {
    return (x >> PML4_INDEX_OFFSET) & MASK(PML4_INDEX_BITS);
}
pub inline fn GET_PDPT_INDEX(x: word_t) word_t {
    return (x >> PDPT_INDEX_OFFSET) & MASK(PDPT_INDEX_BITS);
}
pub inline fn GET_PD_INDEX(x: word_t) word_t {
    return (x >> PD_INDEX_OFFSET) & MASK(PD_INDEX_BITS);
}
pub inline fn GET_PT_INDEX(x: word_t) word_t {
    return (x >> PT_INDEX_OFFSET) & MASK(PT_INDEX_BITS);
}

// SPDX-License-Identifier: GPL-2.0-only
//
// pc99 x86_64 memory layout and interrupt numbering. Ported from seL4
// include/plat/pc99/plat/64/plat_mode/machine/hardware.h,
// include/plat/pc99/plat/machine.h and include/plat/pc99/plat/machine/devices.h:
//   Copyright 2014, General Dynamics C4 Systems
//   Copyright 2020, Data61, CSIRO (ABN 41 687 119 230)

const config = @import("config");
const t = @import("../../types.zig");

pub const USER_TOP: t.word_t = 0x7FFFFFFFFFFF;
pub const PADDR_BASE: t.paddr_t = 0x00000000;
pub const PPTR_BASE: t.pptr_t = 0xffffff8000000000;
pub const PPTR_TOP: t.pptr_t = 0xffffffff80000000;

/// Below the main kernel window we have any slots for the TLB bitmap
/// (include/arch/x86/arch/kernel/tlb_bitmap_defs.h; none without SMP).
pub const TLBBITMAP_ENTRIES_PER_ROOT = t.seL4_WordBits - 1;
pub const TLBBITMAP_ROOT_ENTRIES = if (config.enable_smp_support) (config.max_num_nodes - 1) / TLBBITMAP_ENTRIES_PER_ROOT + 1 else 0;
pub const TLBBITMAP_PML4_RESERVED: t.word_t = TLBBITMAP_ROOT_ENTRIES * t.BIT(t.PML4_INDEX_OFFSET);
pub const TLBBITMAP_PPTR: t.pptr_t = PPTR_BASE - TLBBITMAP_PML4_RESERVED;

comptime {
    // ensure the user top and tlb bitmap do not overlap if multicore
    if (config.enable_smp_support and t.GET_PML4_INDEX(USER_TOP) == t.GET_PML4_INDEX(TLBBITMAP_PPTR))
        @compileError("user_top_tlbbitmap_no_overlap");
}

pub const KERNEL_ELF_PADDR_BASE: t.paddr_t = 0x00100000;
pub const KERNEL_ELF_BASE: t.pptr_t = PPTR_TOP + KERNEL_ELF_PADDR_BASE;
pub const KDEV_BASE: t.pptr_t = 0xffffffffc0000000;
/// Physical memory reachable through the kernel window.
pub const PADDR_TOP: t.paddr_t = PPTR_TOP - PPTR_BASE;
pub const KERNEL_ELF_BASE_OFFSET: t.word_t = KERNEL_ELF_BASE - KERNEL_ELF_PADDR_BASE;

pub const PPTR_APIC: t.pptr_t = KDEV_BASE;
pub const PPTR_IOAPIC_START: t.pptr_t = PPTR_APIC + t.BIT(t.PAGE_BITS);
pub const PPTR_DRHU_START: t.pptr_t = PPTR_IOAPIC_START + t.BIT(t.PAGE_BITS) * config.max_num_ioapic;
/// Upstream's MAX_NUM_DRHU is the number of pages from PPTR_DRHU_START to the
/// top of the address space (262142), which makes boot_state and the list of
/// reserved regions 6 MiB. map_kernel_window_devices has one page table for
/// the devices and fails when it is full, so this is as many as can work.
pub const MAX_NUM_DRHU = if (config.iommu) t.BIT(t.PT_INDEX_BITS) - 1 - config.max_num_ioapic - 1 else 0;

pub const PIC_IRQ_LINES = 16;
pub const IOAPIC_IRQ_LINES = 240;
pub const IRQ_INT_OFFSET = 0x20;

pub const BIOS_PADDR_START: t.paddr_t = 0x0e0000;
pub const BIOS_PADDR_END: t.paddr_t = 0x100000;

/// CPU interrupt vectors (seL4 interrupt_t).
pub const int_invalid: i64 = -1;
pub const int_debug = 1;
pub const int_software_break_request = 3;
pub const int_unimpl_dev = 7;
pub const int_gp_fault = 13;
pub const int_page_fault = 14;
pub const int_irq_min = IRQ_INT_OFFSET;
pub const int_irq_isa_min = IRQ_INT_OFFSET;
pub const int_irq_isa_max = IRQ_INT_OFFSET + PIC_IRQ_LINES - 1;
pub const int_irq_user_min = IRQ_INT_OFFSET + PIC_IRQ_LINES;
pub const int_irq_user_max = 155;
pub const int_iommu = 156;
pub const int_timer = 157;
pub const int_remote_call_ipi = 158; // SMP only
pub const int_reschedule_ipi = 159; // SMP only
/// int_reschedule_ipi with SMP, else int_timer.
pub const int_irq_max = if (config.enable_smp_support) 159 else 157;
pub const int_trap_min = int_irq_max + 1;
pub const int_trap_max = 254;
pub const int_spurious = 255;
pub const int_max = 255;

/// Platform IRQ numbers (seL4 irq_t = vector - IRQ_INT_OFFSET).
pub const irq_isa_min = int_irq_isa_min - IRQ_INT_OFFSET;
pub const irq_isa_max = int_irq_isa_max - IRQ_INT_OFFSET;
pub const irq_user_min = int_irq_user_min - IRQ_INT_OFFSET;
pub const irq_user_max = int_irq_user_max - IRQ_INT_OFFSET;
pub const irq_iommu = int_iommu - IRQ_INT_OFFSET;
pub const irq_timer = int_timer - IRQ_INT_OFFSET;
pub const irq_remote_call_ipi = int_remote_call_ipi - IRQ_INT_OFFSET; // SMP only
pub const irq_reschedule_ipi = int_reschedule_ipi - IRQ_INT_OFFSET; // SMP only
pub const maxIRQ = int_irq_max - IRQ_INT_OFFSET;
pub const irqInvalid: t.word_t = 0xff;

pub const PPTR_BASE_OFFSET: t.word_t = PPTR_BASE - PADDR_BASE;

/// Kernel-window virtual address of physical address `p`.
pub inline fn paddr_to_pptr(p: t.paddr_t) t.pptr_t {
    return p +% PPTR_BASE_OFFSET; // wraps like the C, for device regions
}

/// Physical address of a kernel-window virtual address.
pub inline fn pptr_to_paddr(p: t.pptr_t) t.paddr_t {
    return p -% PPTR_BASE_OFFSET;
}

/// Physical address of a kernel-image (KERNEL_ELF_BASE) virtual address.
pub inline fn kpptr_to_paddr(p: anytype) t.paddr_t {
    const v: t.word_t = switch (@typeInfo(@TypeOf(p))) {
        .pointer => @intFromPtr(p),
        else => p,
    };
    return v - KERNEL_ELF_BASE_OFFSET;
}

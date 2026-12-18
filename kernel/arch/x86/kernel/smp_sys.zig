// SPDX-License-Identifier: GPL-2.0-only
//
// Starting the other cores (SMP only). Ported from seL4
// src/arch/x86/kernel/smp_sys.c and include/arch/x86/arch/kernel/smp_sys.h:
//   Copyright 2020, Data61, CSIRO (ABN 41 687 119 230)
//
// Not ported: CONFIG_USE_LOGICAL_IDS, and the clock sync test (MCS only).
//
// Difference from upstream: copy_boot_code_aps refuses to overwrite the boot
// module (see there).

const std = @import("std");
const config = @import("config");
const t = @import("../../../types.zig");
const io = @import("../../../machine/io.zig");
const hw = @import("../../../plat/pc99/hardware.zig");
const kboot = @import("../../../kernel/boot.zig");
const thread = @import("../../../kernel/thread.zig");
const lock = @import("../../../smp/lock.zig");
const stack = @import("../../../machine/stack.zig");
const ks = @import("../../../model/statedata.zig");
const sd = @import("../model/statedata.zig");
const arch_smp = @import("../model/smp.zig");
const smp = @import("../64/model/smp.zig");
const m = @import("../machine.zig");
const apic = @import("apic.zig");
const boot = @import("boot.zig");
const boot_sys = @import("boot_sys.zig");
const vspace = @import("vspace.zig");

const word_t = t.word_t;

/// Lower memory address to copy APs boot code in real mode. Actual memory starts at
/// 0x500 but we need to round up to a page aligned address in order to send the
/// startup IPI
pub const BOOT_NODE_PADDR = 0x1000;
/// Limit of memory region we can copy the AP to
pub const BOOT_NODE_MAX_PADDR = 0x7bff;

/// Index of next AP to boot, BSP has index zero. Upstream's is volatile;
/// here it is read and written atomically (_entry_ap64 also reads it).
pub export var smp_aps_index: word_t = 1;

extern const boot_cpu_start: u8;
extern const boot_cpu_end: u8;

fn start_cpu(cpu_id: smp.cpu_id_t, boot_fun_paddr: t.paddr_t) void {
    // memory fence needed before starting the other CPU
    m.x86_mfence();

    // starting the other CPU
    apic.apic_send_init_ipi(cpu_id);
    apic.apic_send_startup_ipi(cpu_id, boot_fun_paddr);
}

pub fn start_boot_aps() void {
    const boot_state = &boot_sys.boot_state;

    // update cpu mapping for BSP, cpus[0] is always assumed to be BSP
    arch_smp.cpu_mapping.index_to_cpu_id[smp.getCurrentCPUIndex()] = boot_state.cpus[0];

    // startup APs one at a time as we use shared kernel boot stack
    while (@atomicLoad(word_t, &smp_aps_index, .acquire) < boot_state.num_cpus) {
        const current_ap_index = @atomicLoad(word_t, &smp_aps_index, .acquire);

        io.printf("Starting node #{d} with APIC ID {d} \n", .{ current_ap_index, boot_state.cpus[current_ap_index] });

        // update cpu mapping for APs, store APIC ID of the next booting AP
        // as APIC ID are not continoius e.g. 0,2,1,3 for 4 cores with hyperthreading
        // we need to store a mapping to translate the index to real APIC ID
        arch_smp.cpu_mapping.index_to_cpu_id[current_ap_index] = boot_state.cpus[current_ap_index];
        start_cpu(boot_state.cpus[current_ap_index], BOOT_NODE_PADDR);

        // wait for current AP to boot up
        while (@atomicLoad(word_t, &smp_aps_index, .acquire) == current_ap_index) {}
    }
}

pub fn copy_boot_code_aps(mem_lower: u32) bool {
    // Ensure that our boot code fits in the memory hole we want to use, and check this region
    // is free according to multiboot. As boot_cpu_end and boot_cpu_start are link time
    // symbols (and not compile time) this cannot be a compile time check
    const boot_size: word_t = @intFromPtr(&boot_cpu_end) - @intFromPtr(&boot_cpu_start);
    std.debug.assert(boot_size < 0x400);

    const boot_node_top = BOOT_NODE_PADDR + boot_size;
    const mem_lower_bytes: word_t = mem_lower << 10; // 32-bit, as upstream
    if (BOOT_NODE_MAX_PADDR < boot_node_top) {
        io.printf("AP boot code does not fit in chosen memory hole. Can be at most {d}, is {d}\n", .{
            @as(word_t, BOOT_NODE_MAX_PADDR - BOOT_NODE_PADDR), boot_size,
        });
        return false;
    }
    if (mem_lower_bytes < boot_node_top) {
        io.printf("Need lower physical memory up to {d} to be free. Multiboot reports only up to {d}\n", .{
            boot_node_top, mem_lower_bytes,
        });
        return false;
    }

    // zeL4: GRUB's multiboot2 puts a module wherever it fits, low memory
    // included, and the root task is not loaded from its module yet.
    const boot_state = &boot_sys.boot_state;
    if (boot_state.boot_module_start < boot_node_top and BOOT_NODE_PADDR < boot_state.boot_module_end) {
        io.printf("AP boot code at 0x{x} would overwrite the boot module at 0x{x}\n", .{
            @as(word_t, BOOT_NODE_PADDR), boot_state.boot_module_start,
        });
        return false;
    }

    // copy CPU bootup code to lower memory
    const dst: [*]u8 = @ptrFromInt(BOOT_NODE_PADDR);
    const src: [*]const u8 = @ptrCast(&boot_cpu_start);
    @memcpy(dst[0..boot_size], src[0..boot_size]);
    return true;
}

fn try_boot_node() bool {
    vspace.setCurrentVSpaceRoot(hw.kpptr_to_paddr(&sd.x64KSKernelPML4), 0);
    // Sync up the compilers view of the world here to force the PD to actually
    // be set *right now* instead of delayed
    asm volatile ("" ::: .{ .memory = true });

    // initialise the CPU, make sure legacy interrupts are disabled
    if (!boot.init_cpu(true)) {
        return false;
    }

    return true;
}

/// This is the entry function for APs. However, it is not a BOOT_CODE as
/// there is a race between exiting this function and root task running on
/// node #0 to possibly reallocate this memory
export fn boot_node() callconv(.c) void {
    const index = @atomicLoad(word_t, &smp_aps_index, .acquire);
    stack.paint(index); // zeL4: the canary restore_user_context checks
    smp.mode_init_tls(index);
    const result = try_boot_node();

    if (!result) {
        @panic("boot_node failed for some reason :(\n");
    }

    // clock_sync_test(): MCS only
    @atomicStore(word_t, &smp_aps_index, index + 1, .release);

    // grab BKL before leaving the kernel
    lock.NODE_LOCK_SYS();

    kboot.init_core_state(ks.SchedulerAction_ChooseNewThread);
    sd.ARCH_NODE_STATE().x86KScurInterrupt = hw.int_invalid;
    sd.ARCH_NODE_STATE().x86KSPendingInterrupt = hw.int_invalid;

    lock.assertHeld();
    thread.schedule();
    thread.activateThread();
}

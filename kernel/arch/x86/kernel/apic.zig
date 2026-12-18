// SPDX-License-Identifier: GPL-2.0-only
//
// Local APIC in xAPIC mode, classic (non-MCS) periodic timer. Ported from
// seL4 src/arch/x86/kernel/apic.c, src/arch/x86/kernel/xapic.c,
// src/arch/x86/kernel/x2apic.c and include/arch/x86/arch/kernel/xapic.h:
//   Copyright 2014, General Dynamics C4 Systems

const std = @import("std");
const config = @import("config");
const s = @import("structures");
const t = @import("../../../types.zig");
const io = @import("../../../machine/io.zig");
const hw = @import("../../../plat/pc99/hardware.zig");
const pit = @import("../../../plat/pc99/pit.zig");
const m = @import("../machine.zig");
const smp = @import("../64/model/smp.zig");

comptime {
    if (!config.xapic) @compileError("only xAPIC mode is ported");
    if (config.kernel_mcs) @compileError("the MCS (one-shot/TSC-deadline) timer is not ported");
}

pub const APIC_ID = 0x020;
pub const APIC_VERSION = 0x030;
pub const APIC_EOI = 0x0B0;
pub const APIC_SVR = 0x0F0;
pub const APIC_IRR_BASE = 0x200;
pub const APIC_ICR1 = 0x300;
pub const APIC_ICR2 = 0x310;
pub const APIC_LVT_TIMER = 0x320;
pub const APIC_LVT_LINT0 = 0x350;
pub const APIC_LVT_LINT1 = 0x360;
pub const APIC_TIMER_COUNT = 0x380;
pub const APIC_TIMER_CURRENT = 0x390;
pub const APIC_TIMER_DIVIDE = 0x3E0;

pub fn apic_read_reg(reg: t.word_t) u32 {
    return @as(*volatile u32, @ptrFromInt(hw.PPTR_APIC + reg)).*;
}

pub fn apic_write_reg(reg: t.word_t, val: u32) void {
    @as(*volatile u32, @ptrFromInt(hw.PPTR_APIC + reg)).* = val;
}

pub fn apic_write_icr(high: u32, low: u32) void {
    apic_write_reg(APIC_ICR2, high);
    apic_write_reg(APIC_ICR1, low);
}

/// IPI_ICR_BARRIER: a compiler barrier in xAPIC mode.
pub inline fn IPI_MEM_BARRIER() void {
    asm volatile ("" ::: .{ .memory = true });
}

fn apic_measure_freq() u32 {
    pit.pit_init();
    // wait for 1st PIT wraparound
    pit.pit_wait_wraparound();
    // start APIC timer countdown
    apic_write_reg(APIC_TIMER_DIVIDE, 0xb); // divisor = 1
    apic_write_reg(APIC_TIMER_COUNT, 0xffffffff);
    // wait for 2nd PIT wraparound
    pit.pit_wait_wraparound();
    // APIC/bus cycles per ms = frequency in kHz
    return (0xffffffff - apic_read_reg(APIC_TIMER_CURRENT)) / pit.PIT_WRAPAROUND_MS;
}

pub fn apic_get_base_paddr() t.paddr_t {
    const msr: s.apic_base_msr_t = .{ .words = .{m.x86_rdmsr_low(m.IA32_APIC_BASE_MSR)} };
    return msr.get_base_addr();
}

fn x2apic_is_enabled() bool {
    const msr: s.apic_base_msr_t = .{ .words = .{m.x86_rdmsr_low(m.IA32_APIC_BASE_MSR)} };
    return m.x86_cpuid_ecx(1, 0) & (1 << 21) != 0 and msr.get_enabled() != 0 and msr.get_x2apic() != 0;
}

fn apic_enable() bool {
    const msr: s.apic_base_msr_t = .{ .words = .{m.x86_rdmsr_low(m.IA32_APIC_BASE_MSR)} };
    if (msr.get_enabled() == 0) {
        io.printf("APIC: Enabled bit not set\n", .{});
        return false;
    }
    if (x2apic_is_enabled()) {
        io.printf("x2APIC enabled in BIOS but kernel does not support that\n", .{});
        return false;
    }
    return true;
}

pub fn apic_init(mask_legacy_irqs: bool) bool {
    if (!apic_enable()) return false;
    const apic_khz = apic_measure_freq();

    const version: s.apic_version_t = .{ .words = .{apic_read_reg(APIC_VERSION)} };
    // check for correct version (both APIC and x2APIC): 0x1X
    if (version.get_version() >> 4 != 1) {
        io.printf("APIC: apic_version must be 0x1X\n", .{});
        return false;
    }
    // check for correct number of LVT entries
    const num_lvt_entries = version.get_max_lvt_entry() + 1;
    if (num_lvt_entries < 3) {
        io.printf("APIC: number of LVT entries: {d}\n", .{num_lvt_entries});
        io.printf("APIC: number of LVT entries must be >= 3\n", .{});
        return false;
    }

    // initialise APIC timer: periodic, one tick every CONFIG_TIMER_TICK_MS
    apic_write_reg(APIC_TIMER_DIVIDE, 0xb); // divisor = 1
    apic_write_reg(APIC_TIMER_COUNT, apic_khz * config.timer_tick_ms);

    // enable APIC using SVR register
    apic_write_reg(APIC_SVR, s.apic_svr_t.new(
        0, // focus_processor_chk
        1, // enabled
        hw.int_spurious, // spurious_vector
    ).words[0]);

    // mask/unmask LINT0 (used for legacy IRQ delivery)
    apic_write_reg(APIC_LVT_LINT0, s.apic_lvt_t.new(
        0, // timer_mode
        @intFromBool(mask_legacy_irqs), // masked
        0, // trigger_mode
        0, // remote_irr
        0, // pin_polarity
        0, // delivery_status
        7, // delivery_mode
        0, // vector
    ).words[0]);

    // mask LINT1 (used for NMI delivery)
    apic_write_reg(APIC_LVT_LINT1, s.apic_lvt_t.new(0, 1, 0, 0, 0, 0, 0, 0).words[0]);

    // initialise timer: periodic mode
    const timer_mode: u32 = 1;
    apic_write_reg(APIC_LVT_TIMER, s.apic_lvt_t.new(
        timer_mode,
        0, // masked
        0, // trigger_mode
        0, // remote_irr
        0, // pin_polarity
        0, // delivery_status
        0, // delivery_mode
        hw.int_timer, // vector
    ).words[0]);
    return true;
}

pub fn apic_ack_active_interrupt() void {
    apic_write_reg(APIC_EOI, 0);
}

pub fn apic_send_init_ipi(cpu_id: smp.cpu_id_t) void {
    apic_write_icr(
        s.apic_icr2_t.new(
            @intCast(cpu_id), // dest
        ).words[0],
        s.apic_icr1_t.new(
            0, // dest_shorthand
            1, // trigger_mode
            1, // level
            0, // delivery_status
            0, // dest_mode
            5, // delivery_mode
            0, // vector
        ).words[0],
    );
    apic_write_icr(
        s.apic_icr2_t.new(
            @intCast(cpu_id), // dest
        ).words[0],
        s.apic_icr1_t.new(
            0, // dest_shorthand
            1, // trigger_mode
            0, // level
            0, // delivery_status
            0, // dest_mode
            5, // delivery_mode
            0, // vector
        ).words[0],
    );
}

pub fn apic_send_startup_ipi(cpu_id: smp.cpu_id_t, startup_addr: t.paddr_t) void {
    // check if 4K aligned
    std.debug.assert(t.IS_ALIGNED(startup_addr, t.PAGE_BITS));
    // check if startup_addr < 640K
    std.debug.assert(startup_addr < 0xa0000);

    apic_write_icr(
        s.apic_icr2_t.new(
            @intCast(cpu_id), // dest
        ).words[0],
        s.apic_icr1_t.new(
            0, // dest_shorthand
            0, // trigger_mode
            0, // level
            0, // delivery_status
            0, // dest_mode
            6, // delivery_mode
            @intCast(startup_addr >> t.PAGE_BITS), // vector
        ).words[0],
    );
}

/// `vector` is the interrupt vector (upstream's irq_t parameter).
pub fn apic_send_ipi_core(vector: t.word_t, cpu_id: smp.cpu_id_t) void {
    // wait till we can send an IPI
    while (true) {
        const icr1: s.apic_icr1_t = .{ .words = .{apic_read_reg(APIC_ICR1)} };
        if (icr1.get_delivery_status() == 0) break;
    }

    apic_write_icr(
        s.apic_icr2_t.new(
            @intCast(cpu_id), // dest
        ).words[0],
        s.apic_icr1_t.new(
            0, // dest_shorthand
            0, // trigger_mode
            0, // level
            0, // delivery_status
            0, // dest_mode
            0, // delivery_mode
            @intCast(vector), // vector
        ).words[0],
    );
}

pub const ipi_send_target = apic_send_ipi_core;

pub fn apic_is_interrupt_pending() bool {
    // read 256-bit register: each 32-bit word is 16 byte aligned
    var i: t.word_t = hw.int_irq_min;
    while (i <= hw.int_irq_max) : (i += 32) {
        if (apic_read_reg(APIC_IRR_BASE + i / 2) != 0) return true;
    }
    return false;
}

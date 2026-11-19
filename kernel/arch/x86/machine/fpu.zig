// SPDX-License-Identifier: GPL-2.0-only
//
// Ported from seL4 src/arch/x86/machine/fpu.c and
// include/arch/x86/arch/machine/fpu.h:
//   Copyright 2014, General Dynamics C4 Systems

const config = @import("config");
const io = @import("../../../machine/io.zig");
const m = @import("../machine.zig");
const sd = @import("../model/statedata.zig");
const st = @import("../../../object/structures.zig");

comptime {
    if (!config.xsave) @compileError("only XSAVE FPU state handling is ported");
}

/// Enable the FPU so that using it does not fault.
pub fn enableFpu() void {
    asm volatile ("clts" ::: .{ .memory = true });
}

/// Disable the FPU so that using it faults.
pub fn disableFpu() void {
    m.write_cr0(m.read_cr0() | m.CR0_TASK_SWITCH);
}

fn finit() void {
    asm volatile ("finit" ::: .{ .memory = true });
}

inline fn xsave_features_high() u32 {
    return @truncate(@as(u64, config.xsave_feature_set) >> 32);
}

inline fn xsave_features_low() u32 {
    return @truncate(@as(u64, config.xsave_feature_set));
}

/// Store the FPU registers into `thread`'s context.
pub fn saveFpuState(thread: *st.tcb_t) void {
    const dest = &thread.tcbArch.tcbContext.fpuState;
    if (config.xsave_xsaveopt) {
        asm volatile ("xsaveopt (%[dest])"
            :
            : [dest] "r" (dest),
              [hi] "{edx}" (xsave_features_high()),
              [lo] "{eax}" (xsave_features_low()),
            : .{ .memory = true });
    } else {
        @compileError("only XSAVEOPT is ported");
    }
}

/// Load the FPU registers from `thread`'s context.
pub fn loadFpuState(thread: *const st.tcb_t) void {
    const src = &thread.tcbArch.tcbContext.fpuState;
    asm volatile ("xrstor (%[src])"
        :
        : [src] "r" (src),
          [hi] "{edx}" (xsave_features_high()),
          [lo] "{eax}" (xsave_features_low()),
        : .{ .memory = true });
}

/// Initialise the FPU state of a user context to the boot-time null state.
pub fn Arch_initFpuContext(context: *sd.user_context_t) void {
    context.fpuState = sd.x86KSnullFpuState;
}

pub fn Arch_initFpu() bool {
    // Enable FPU / SSE / SSE2 / SSE3 / SSSE3 / SSE4 extensions.
    m.write_cr4(m.read_cr4() | m.CR4_OSFXSR);
    // Enable the FPU in general.
    m.write_cr0((m.read_cr0() & ~m.CR0_EMULATION) | m.CR0_MONITOR_COPROC | m.CR0_NUMERIC_ERROR);
    enableFpu();
    // Initialize the fpu state.
    finit();

    const desired_features: u64 = config.xsave_feature_set;
    // check for XSAVE support
    if (m.x86_cpuid_ecx(1, 0) & (1 << 26) == 0) {
        io.printf("XSAVE not supported\n", .{});
        return false;
    }
    // enable XSAVE support
    m.write_cr4(m.read_cr4() | m.CR4_OSXSAVE);
    // check feature mask
    const xsave_features = (@as(u64, m.x86_cpuid_edx(0x0d, 0x0)) << 32) | m.x86_cpuid_eax(0x0d, 0x0);
    if (xsave_features & desired_features != desired_features) {
        io.printf("Requested feature mask is 0x{x}, but only 0x{x} supported\n", .{ desired_features, xsave_features });
        return false;
    }
    // enable feature mask
    m.write_xcr0(desired_features);
    // validate the xsave buffer size and instruction
    const needed = m.x86_cpuid_ebx(0x0d, 0x0);
    if (needed > config.xsave_size) {
        io.printf("XSAVE buffer set set to {d}, but needs to be at least {d}\n", .{ config.xsave_size, needed });
        return false;
    }
    if (needed < config.xsave_size) {
        io.printf("XSAVE buffer set set to {d}, but only needs to be {d}.\n" ++
            "Warning: Memory may be wasted with larger than needed TCBs.\n", .{ config.xsave_size, needed });
    }
    // check if a specialized XSAVE instruction was requested
    const xsave_instruction = m.x86_cpuid_eax(0x0d, 0x1);
    if (config.xsave_xsaveopt and xsave_instruction & (1 << 0) == 0) {
        io.printf("XSAVEOPT requested, but not supported\n", .{});
        return false;
    }
    // Init MXCSR
    const mxcsr: u32 = m.MXCSR_INIT_VALUE;
    asm volatile ("ldmxcsr (%[p])"
        :
        : [p] "r" (&mxcsr),
        : .{ .memory = true });
    return true;
}

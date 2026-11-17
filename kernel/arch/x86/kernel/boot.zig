// SPDX-License-Identifier: GPL-2.0-only
//
// Ported from seL4 src/arch/x86/kernel/boot.c and
// src/arch/x86/machine/hardware.c (init_ibrs):
//   Copyright 2014, General Dynamics C4 Systems
//
// M2 scope: init_cpu. init_sys_state and the root task come with M3.

const config = @import("config");
const s = @import("structures");
const io = @import("../../../machine/io.zig");
const m = @import("../machine.zig");
const vspace = @import("vspace.zig");
const apic = @import("apic.zig");
const fpu = @import("../machine/fpu.zig");

comptime {
    if (!config.kernel_x86_ibrs_none) @compileError("only KERNEL_X86_IBRS=ibrs_none is ported");
}

fn x86_disable_ibrs() void {
    // STIBP is always set: wanted if supported, harmless if not.
    m.x86_wrmsr(m.IA32_SPEC_CTRL_MSR, m.IA32_SPEC_CTRL_MSR_STIBP);
}

fn init_ibrs() bool {
    const edx: s.cpuid_007h_edx_t = .{ .words = .{m.x86_cpuid_edx(0x7, 0)} };
    const support_ibrs = edx.get_ibrs_ibpb() != 0;
    // With IBRS_NONE there is nothing required; "disable" IBRS (which enables
    // STIBP) when the CPU supports it.
    if (support_ibrs) x86_disable_ibrs();
    return true;
}

pub fn init_cpu(mask_legacy_irqs: bool) bool {
    // initialise virtual-memory-related data structures
    if (!vspace.init_vm_state()) return false;
    // initialise CPU's descriptor table registers (GDTR, IDTR, LDTR, TR)
    vspace.init_dtrs();
    if (config.syscall) {
        // initialise MSRs (needs an initialised TSS)
        vspace.init_syscall_msrs();
    } else return false;
    // setup additional PAT MSR
    if (!vspace.init_pat_msr()) return false;
    // Write Protect: the kernel must not write to read-only memory.
    m.write_cr0(m.read_cr0() | m.CR0_WRITE_PROTECT);

    // SMAP and SMEP, when the CPU has them.
    const ebx: s.cpuid_007h_ebx_t = .{ .words = .{m.x86_cpuid_ebx(0x7, 0)} };
    if (ebx.get_smap() != 0) {
        // Not with printing (user stack traces) or code injection, which
        // read user memory from the kernel.
        if (!config.printing and !config.dangerous_code_injection) m.write_cr4(m.read_cr4() | m.CR4_SMAP);
    }
    if (ebx.get_smep() != 0) {
        if (!config.dangerous_code_injection) m.write_cr4(m.read_cr4() | m.CR4_SMEP);
    }
    if (!init_ibrs()) return false;
    // initialise floating-point unit
    if (!fpu.Arch_initFpu()) return false;
    // initialise local APIC
    if (!apic.apic_init(mask_legacy_irqs)) return false;
    return true;
}

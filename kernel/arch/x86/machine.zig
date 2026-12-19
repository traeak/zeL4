// SPDX-License-Identifier: GPL-2.0-only
//
// Ported from seL4 include/arch/x86/arch/machine.h, include/arch/x86/arch/
// 64/mode/machine.h, include/arch/x86/arch/machine/cpu_registers.h and
// include/plat/pc99/plat/machine/io.h:
//   Copyright 2014, General Dynamics C4 Systems
//   Copyright 2020, Data61, CSIRO (ABN 41 687 119 230)
//
// Single-instruction helpers: port I/O, MSRs, CPUID, control registers.

const std = @import("std");
const config = @import("config");
const statedata = @import("model/statedata.zig");

pub const word_t = u64;

// MSRs
pub const IA32_APIC_BASE_MSR = 0x01B;
pub const IA32_ARCH_CAPABILITIES_MSR = 0x10A;
pub const IA32_EFER_MSR = 0xC0000080;
pub const IA32_STAR_MSR = 0xC0000081;
pub const IA32_LSTAR_MSR = 0xC0000082;
pub const IA32_FMASK_MSR = 0xC0000084;
pub const IA32_FS_BASE_MSR = 0xC0000100;
pub const IA32_GS_BASE_MSR = 0xC0000101;
pub const IA32_KERNEL_GS_BASE_MSR = 0xC0000102;
pub const IA32_PAT_MSR = 0x277;
pub const IA32_PLATFORM_INFO_MSR = 0xCE;
pub const IA32_SPEC_CTRL_MSR = 0x48;
pub const IA32_SPEC_CTRL_MSR_IBRS: u64 = 1 << 0;
pub const IA32_SPEC_CTRL_MSR_STIBP: u64 = 1 << 1;

pub const IA32_PAT_MT_UNCACHEABLE = 0x00;
pub const IA32_PAT_MT_WRITE_COMBINING = 0x01;
pub const IA32_PAT_MT_WRITE_THROUGH = 0x04;
pub const IA32_PAT_MT_WRITE_PROTECTED = 0x05;
pub const IA32_PAT_MT_WRITE_BACK = 0x06;
pub const IA32_PAT_MT_UNCACHED = 0x07;

// Control register bits
pub const CR0_MONITOR_COPROC: u64 = 1 << 1;
pub const CR0_EMULATION: u64 = 1 << 2;
pub const CR0_TASK_SWITCH: u64 = 1 << 3;
pub const CR0_NUMERIC_ERROR: u64 = 1 << 5;
pub const CR0_WRITE_PROTECT: u64 = 1 << 16;
pub const CR4_PCE: u64 = 1 << 8;
pub const CR4_OSFXSR: u64 = 1 << 9;
pub const CR4_OSXMMEXCPT: u64 = 1 << 10;
pub const CR4_OSXSAVE: u64 = 1 << 18;
pub const CR4_SMEP: u64 = 1 << 20;
pub const CR4_SMAP: u64 = 1 << 21;

// RFLAGS bits
pub const FLAGS_CF: u64 = 1 << 0;
pub const FLAGS_PF: u64 = 1 << 2;
pub const FLAGS_AF: u64 = 1 << 4;
pub const FLAGS_ZF: u64 = 1 << 6;
pub const FLAGS_SF: u64 = 1 << 7;
pub const FLAGS_TF: u64 = 1 << 8;
pub const FLAGS_IF: u64 = 1 << 9;
pub const FLAGS_DF: u64 = 1 << 10;
pub const FLAGS_OF: u64 = 1 << 11;
pub const FLAGS_IOPL: u64 = (1 << 12) | (1 << 13);
pub const FLAGS_NT: u64 = 1 << 14;
pub const FLAGS_RF: u64 = 1 << 16;
pub const FLAGS_AC: u64 = 1 << 18;
pub const FLAGS_ID: u64 = 1 << 21;
pub const FLAGS_HIGH: u64 = 1 << 1;
pub const FLAGS_USER_DEFAULT: u64 = FLAGS_IF | FLAGS_HIGH;
pub const FLAGS_SYSCALL_MASK: u64 = FLAGS_CF | FLAGS_PF | FLAGS_AF | FLAGS_ZF | FLAGS_SF | FLAGS_TF |
    FLAGS_IF | FLAGS_DF | FLAGS_OF | FLAGS_IOPL | FLAGS_NT | FLAGS_RF | FLAGS_AC | FLAGS_ID;

pub const MXCSR_INIT_VALUE: u32 = 0x1f80;

// ---- port I/O ----

pub inline fn out8(port: u16, value: u8) void {
    asm volatile ("outb %[v], %[p]"
        :
        : [v] "{al}" (value),
          [p] "N{dx}" (port),
    );
}

pub inline fn out16(port: u16, value: u16) void {
    asm volatile ("outw %[v], %[p]"
        :
        : [v] "{ax}" (value),
          [p] "N{dx}" (port),
    );
}

pub inline fn out32(port: u16, value: u32) void {
    asm volatile ("outl %[v], %[p]"
        :
        : [v] "{eax}" (value),
          [p] "N{dx}" (port),
    );
}

pub inline fn in8(port: u16) u8 {
    return asm volatile ("inb %[p], %[v]"
        : [v] "={al}" (-> u8),
        : [p] "N{dx}" (port),
    );
}

pub inline fn in16(port: u16) u16 {
    return asm volatile ("inw %[p], %[v]"
        : [v] "={ax}" (-> u16),
        : [p] "N{dx}" (port),
    );
}

pub inline fn in32(port: u16) u32 {
    return asm volatile ("inl %[p], %[v]"
        : [v] "={eax}" (-> u32),
        : [p] "N{dx}" (port),
    );
}

// ---- FS and GS bases (CONFIG_FSGSBASE_INST: user code may change them) ----

pub inline fn x86_write_fs_base(base: u64) void {
    asm volatile ("wrfsbase %[b]"
        :
        : [b] "r" (base),
    );
}

pub inline fn x86_read_fs_base() u64 {
    return asm volatile ("rdfsbase %[b]"
        : [b] "=r" (-> u64),
    );
}

// Under x86_64 with SMP support, the GS.Base register and the
// IA32_KERNEL_GS_BASE MSR are swapped so the actual user-level copy of
// GS is stored in IA32_KERNEL_GS_BASE between the call to swapgs in the
// kernel entry and the call to swapgs in the user restore.

pub inline fn x86_write_gs_base(base: u64) void {
    if (config.enable_smp_support) return x86_wrmsr(IA32_KERNEL_GS_BASE_MSR, base);
    asm volatile ("wrgsbase %[b]"
        :
        : [b] "r" (base),
    );
}

pub inline fn x86_read_gs_base() u64 {
    if (config.enable_smp_support) return x86_rdmsr(IA32_KERNEL_GS_BASE_MSR);
    return asm volatile ("rdgsbase %[b]"
        : [b] "=r" (-> u64),
    );
}

// ---- MSRs ----

pub inline fn x86_rdmsr(reg: u32) u64 {
    var low: u32 = undefined;
    var high: u32 = undefined;
    asm volatile ("rdmsr"
        : [low] "={eax}" (low),
          [high] "={edx}" (high),
        : [reg] "{ecx}" (reg),
    );
    return (@as(u64, high) << 32) | low;
}

pub const rdmsr_safe_result_t = struct { value: u64, success: bool };

/// Read an MSR that may not exist: a GP fault returns to the label after
/// rdmsr (through x86KSGPExceptReturnTo, which handleKernelException
/// consumes) instead of halting.
pub fn x86_rdmsr_safe(reg: u32) rdmsr_safe_result_t {
    const sd = @import("model/statedata.zig");
    var low: u32 = undefined;
    var high: u32 = undefined;
    var returnto: u64 = undefined;
    var temp: u64 = undefined;
    asm volatile (
        \\movabs $1f, %[temp]
        \\movq %[temp], (%[returnto_addr])
        \\rdmsr
        \\1:
        \\movq (%[returnto_addr]), %[returnto]
        \\movq $0, (%[returnto_addr])
        : [returnto] "=&r" (returnto),
          [temp] "=&r" (temp),
          [high] "=&{edx}" (high),
          [low] "=&{eax}" (low),
        : [returnto_addr] "r" (&sd.ARCH_NODE_STATE().x86KSGPExceptReturnTo),
          [reg] "{ecx}" (reg),
        : .{ .memory = true });
    return .{ .success = returnto != 0, .value = (@as(u64, high) << 32) | low };
}

pub inline fn x86_rdmsr_low(reg: u32) u32 {
    return @truncate(x86_rdmsr(reg));
}

pub inline fn x86_rdmsr_high(reg: u32) u32 {
    return @truncate(x86_rdmsr(reg) >> 32);
}

pub inline fn x86_wrmsr(reg: u32, value: u64) void {
    asm volatile ("wrmsr"
        :
        : [reg] "{ecx}" (reg),
          [low] "{eax}" (@as(u32, @truncate(value))),
          [high] "{edx}" (@as(u32, @truncate(value >> 32))),
        : .{ .memory = true });
}

// ---- CPUID ----

pub const CpuidResult = struct { eax: u32, ebx: u32, ecx: u32, edx: u32 };

pub inline fn x86_cpuid(eax: u32, ecx: u32) CpuidResult {
    var a: u32 = undefined;
    var b: u32 = undefined;
    var c: u32 = undefined;
    var d: u32 = undefined;
    asm volatile ("cpuid"
        : [a] "={eax}" (a),
          [b] "={ebx}" (b),
          [c] "={ecx}" (c),
          [d] "={edx}" (d),
        : [ia] "{eax}" (eax),
          [ic] "{ecx}" (ecx),
    );
    return .{ .eax = a, .ebx = b, .ecx = c, .edx = d };
}

pub inline fn x86_cpuid_eax(eax: u32, ecx: u32) u32 {
    return x86_cpuid(eax, ecx).eax;
}
pub inline fn x86_cpuid_ebx(eax: u32, ecx: u32) u32 {
    return x86_cpuid(eax, ecx).ebx;
}
pub inline fn x86_cpuid_ecx(eax: u32, ecx: u32) u32 {
    return x86_cpuid(eax, ecx).ecx;
}
pub inline fn x86_cpuid_edx(eax: u32, ecx: u32) u32 {
    return x86_cpuid(eax, ecx).edx;
}

// ---- control registers ----

pub inline fn read_cr0() u64 {
    return asm volatile ("movq %%cr0, %[v]"
        : [v] "=r" (-> u64),
    );
}
pub inline fn write_cr0(v: u64) void {
    asm volatile ("movq %[v], %%cr0"
        :
        : [v] "r" (v),
        : .{ .memory = true });
}
pub inline fn read_cr2() u64 {
    return asm volatile ("movq %%cr2, %[v]"
        : [v] "=r" (-> u64),
    );
}
pub inline fn read_cr3() u64 {
    return asm volatile ("movq %%cr3, %[v]"
        : [v] "=r" (-> u64),
    );
}
pub inline fn write_cr3(v: u64) void {
    asm volatile ("movq %[v], %%cr3"
        :
        : [v] "r" (v),
        : .{ .memory = true });
}
pub inline fn read_cr4() u64 {
    return asm volatile ("movq %%cr4, %[v]"
        : [v] "=r" (-> u64),
    );
}
pub inline fn write_cr4(v: u64) void {
    asm volatile ("movq %[v], %%cr4"
        :
        : [v] "r" (v),
        : .{ .memory = true });
}

pub inline fn write_xcr0(v: u64) void {
    asm volatile ("xsetbv"
        :
        : [c] "{ecx}" (@as(u32, 0)),
          [a] "{eax}" (@as(u32, @truncate(v))),
          [d] "{edx}" (@as(u32, @truncate(v >> 32))),
    );
}

pub inline fn x86_rdtsc() u64 {
    var low: u32 = undefined;
    var high: u32 = undefined;
    asm volatile ("rdtsc"
        : [low] "={eax}" (low),
          [high] "={edx}" (high),
    );
    return (@as(u64, high) << 32) | low;
}

pub inline fn x86_mfence() void {
    asm volatile ("mfence" ::: .{ .memory = true });
}

pub inline fn arch_pause() void {
    asm volatile ("pause");
}

pub inline fn swapgs() void {
    asm volatile ("swapgs" ::: .{ .memory = true });
}

/// include/arch/x86/arch/machine/hardware.h
pub inline fn flushCacheLine(vaddr: u64) void {
    asm volatile ("clflush (%[vaddr])"
        :
        : [vaddr] "r" (vaddr),
        : .{ .memory = true });
}

/// src/arch/x86/machine/hardware.c
pub fn flushCacheRange(vaddr: u64, size_bits: u6) void {
    const size = @as(u64, 1) << size_bits;
    const line = @as(u64, 1) << @intCast(statedata.x86KScacheLineSizeBits);
    std.debug.assert(vaddr & (size - 1) == 0);

    x86_mfence();

    var v = vaddr & ~(line - 1);
    while (v < vaddr + size) : (v += line) flushCacheLine(v);
    x86_mfence();
}

pub inline fn halt_instr() void {
    asm volatile ("hlt");
}

/// Invalidate all TLB entries on this CPU, global ones included
/// (invalidateLocalPCID(INVPCID_TYPE_ALL_GLOBAL) without PCID support:
/// clear and restore CR4.PGE).
pub inline fn invalidateLocalTranslationAll() void {
    const cr4 = read_cr4();
    write_cr4(cr4 & ~@as(u64, 1 << 7));
    write_cr4(cr4);
}

/// Reload CR3 to flush non-global translations (INVPCID_TYPE_ALL without PCID).
pub inline fn invalidateLocalTranslationNonGlobal() void {
    write_cr3(read_cr3());
}

/// Stop the CPU with interrupts disabled.
pub fn halt() noreturn {
    while (true) {
        asm volatile ("cli; hlt");
    }
}

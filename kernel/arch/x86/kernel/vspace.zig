// SPDX-License-Identifier: GPL-2.0-only
//
// Kernel address space and descriptor tables. Ported from seL4
// src/arch/x86/64/kernel/vspace.c and src/arch/x86/kernel/vspace.c:
//   Copyright 2014, General Dynamics C4 Systems
//   Copyright 2020, Data61, CSIRO (ABN 41 687 119 230)
//
// M2 scope: the boot-time parts (kernel window, kernel devices, GDT, IDT,
// TSS, PAT, syscall MSRs). User address spaces come with M3 and M4.

const std = @import("std");
const config = @import("config");
const s = @import("structures");
const t = @import("../../../types.zig");
const io = @import("../../../machine/io.zig");
const hw = @import("../../../plat/pc99/hardware.zig");
const m = @import("../machine.zig");
const sd = @import("../model/statedata.zig");
const kboot = @import("../../../kernel/boot.zig");
const apic = @import("apic.zig");
const traps = @import("../64/traps.zig");

comptime {
    if (!config.huge_page) @compileError("only the 1 GiB kernel window (CONFIG_HUGE_PAGE) is ported");
    if (config.kernel_skim_window) @compileError("the SKIM window is not ported");
}

/// Kernel mappings are global unless the SKIM window hides them.
const KERNEL_IS_GLOBAL: u64 = if (config.kernel_skim_window) 0 else 1;

pub fn setCurrentCR3(cr3: s.cr3_t, preserve_translation: t.word_t) void {
    _ = preserve_translation; // only meaningful with PCID
    sd.x64KSCurrentCR3 = cr3;
    std.debug.assert(cr3.get_pcid() == 0);
    m.write_cr3(cr3.words[0]);
}

pub fn makeCR3(addr: t.paddr_t, pcid: t.word_t) s.cr3_t {
    return s.cr3_t.new(addr, if (config.support_pcid) pcid else 0);
}

pub fn setCurrentVSpaceRoot(addr: t.paddr_t, pcid: t.word_t) void {
    setCurrentCR3(makeCR3(addr, pcid), 1);
}

fn x86_make_device_pte(phys: t.paddr_t) s.pte_t {
    return s.pte_t.new(
        0, // xd
        phys, // page_base_address
        1, // global
        0, // pat
        0, // dirty
        0, // accessed
        1, // cache_disabled
        1, // write_through
        0, // super_user
        1, // read_write
        1, // present
    );
}

fn x86_make_empty_pte() s.pte_t {
    return s.pte_t.new(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0);
}

pub fn map_kernel_window(num_ioapic: u32, ioapic_paddrs: []const t.paddr_t) bool {
    std.debug.assert(t.GET_PML4_INDEX(hw.PPTR_BASE) == t.BIT(t.PML4_INDEX_BITS) - 1);
    std.debug.assert(t.GET_PML4_INDEX(hw.KERNEL_ELF_BASE) == t.BIT(t.PML4_INDEX_BITS) - 1);
    std.debug.assert(t.GET_PDPT_INDEX(hw.KERNEL_ELF_BASE) == t.BIT(t.PML4_INDEX_BITS) - 2);
    std.debug.assert(t.GET_PDPT_INDEX(hw.KDEV_BASE) == t.BIT(t.PML4_INDEX_BITS) - 1);
    std.debug.assert(t.IS_ALIGNED(hw.KERNEL_ELF_BASE - hw.KERNEL_ELF_PADDR_BASE, t.seL4_HugePageBits));
    std.debug.assert(t.IS_ALIGNED(hw.KDEV_BASE, t.seL4_HugePageBits));

    // Place the PDPT into the PML4.
    sd.x64KSKernelPML4[t.GET_PML4_INDEX(hw.PPTR_BASE)] = s.pml4e_t.new(
        0, // xd
        hw.kpptr_to_paddr(&sd.x64KSKernelPDPT),
        0, // accessed
        0, // cache_disabled
        0, // write_through
        0, // super_user
        1, // read_write
        1, // present
    );
    // Put the 1 GiB kernel_base mapping into the PDPT.
    sd.x64KSKernelPDPT[t.GET_PDPT_INDEX(hw.KERNEL_ELF_BASE)] = s.pdpte_t.pdpte_1g_new(
        0, // xd
        hw.PADDR_BASE,
        0, // PAT
        KERNEL_IS_GLOBAL,
        0, // dirty
        0, // accessed
        0, // cache_disabled
        0, // write_through
        0, // super_user
        1, // read_write
        1, // present
    );
    // Also map the physical memory into the big kernel window.
    var paddr: t.paddr_t = 0;
    var vaddr: t.pptr_t = hw.PPTR_BASE;
    while (paddr < hw.PADDR_TOP) : (paddr += t.BIT(t.seL4_HugePageBits)) {
        sd.x64KSKernelPDPT[t.GET_PDPT_INDEX(vaddr)] = s.pdpte_t.pdpte_1g_new(0, paddr, 0, KERNEL_IS_GLOBAL, 0, 0, 0, 0, 0, 1, 1);
        vaddr += t.BIT(t.seL4_HugePageBits);
    }
    // Put the PD into the PDPT.
    sd.x64KSKernelPDPT[t.GET_PDPT_INDEX(hw.KDEV_BASE)] = s.pdpte_t.pdpte_pd_new(
        0, // xd
        hw.kpptr_to_paddr(&sd.x64KSKernelPD),
        0, // accessed
        0, // cache_disabled
        0, // write_through
        0, // super_user
        1, // read_write
        1, // present
    );
    // Put the PT into the PD.
    sd.x64KSKernelPD[0] = s.pde_t.pde_pt_new(
        0, // xd
        hw.kpptr_to_paddr(&sd.x64KSKernelPT),
        0, // accessed
        0, // cache_disabled
        0, // write_through
        0, // super_user
        1, // read_write
        1, // present
    );

    if (!map_kernel_window_devices(&sd.x64KSKernelPT, num_ioapic, ioapic_paddrs)) return false;

    // In boot code, so fine to just trash everything here.
    m.invalidateLocalTranslationAll();
    io.printf("Mapping kernel window is done\n", .{});
    return true;
}

fn map_kernel_window_devices(pt: []s.pte_t, num_ioapic: u32, ioapic_paddrs: []const t.paddr_t) bool {
    var idx: usize = (hw.KDEV_BASE & t.MASK(t.LARGE_PAGE_BITS)) >> t.PAGE_BITS;

    // APIC
    const apic_phys = apic.apic_get_base_paddr();
    if (apic_phys == 0) return false;
    if (!kboot.reserve_region(.{ .start = apic_phys, .end = apic_phys + 0x1000 })) return false;
    std.debug.assert(idx == (hw.PPTR_APIC & t.MASK(t.LARGE_PAGE_BITS)) >> t.PAGE_BITS);
    pt[idx] = x86_make_device_pte(apic_phys);
    idx += 1;

    // IOAPICs
    var i: usize = 0;
    while (i < num_ioapic) : (i += 1) {
        const phys = ioapic_paddrs[i];
        if (!kboot.reserve_region(.{ .start = phys, .end = phys + 0x1000 })) return false;
        std.debug.assert(idx == ((hw.PPTR_IOAPIC_START + i * t.BIT(t.PAGE_BITS)) & t.MASK(t.LARGE_PAGE_BITS)) >> t.PAGE_BITS);
        pt[idx] = x86_make_device_pte(phys);
        idx += 1;
        if (idx == t.BIT(t.PT_INDEX_BITS)) return false;
    }
    // Null mappings for any extra IOAPICs.
    while (i < config.max_num_ioapic) : (i += 1) {
        pt[idx] = x86_make_empty_pte();
        idx += 1;
    }
    // IOMMUs: none (CONFIG_IOMMU is off).

    // Mark unused kernel-device pages as not present.
    while (idx < t.BIT(t.PT_INDEX_BITS)) : (idx += 1) pt[idx] = x86_make_empty_pte();
    return true;
}

// ---- descriptor tables ----

pub fn init_tss(tss: *s.tss_t) void {
    const base: u64 = @intFromPtr(&sd.x64KSIRQStack[0][sd.IRQ_STACK_SIZE]);
    tss.* = s.tss_t.new(
        @sizeOf(s.tss_t), // io map base
        0,
        0, // ist 7
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        // ist 1 is the stack frame we use for interrupts
        base >> 32,
        base & 0xffffffff, // ist 1
        0,
        0, // rsp 2
        0,
        0, // rsp 1
        0,
        0, // rsp 0
    );
    // Set the IO map to all 1 to block user IN/OUT instructions.
    @memset(std.mem.asBytes(&sd.x86KSGlobalState[0].x86KStss.io_map), 0xff);
}

pub fn init_syscall_msrs() void {
    m.x86_wrmsr(m.IA32_LSTAR_MSR, @intFromPtr(&traps.handle_fastsyscall));
    // Mask all user-controllable flags on kernel entry for well-defined kernel state.
    m.x86_wrmsr(m.IA32_FMASK_MSR, m.FLAGS_SYSCALL_MASK);
    m.x86_wrmsr(m.IA32_STAR_MSR, (@as(u64, sd.SEL_CS_0) << 32) | (@as(u64, sd.SEL_CS_3) << 48));
}

fn user_data_segment(dpl: u64) s.gdt_entry_t {
    return s.gdt_entry_t.gdt_data_new(0, 1, 1, 0, 0xf, 1, dpl, 1, 0, 0, 0xffff);
}

pub fn init_gdt(gdt: []s.gdt_entry_t, tss: *const s.tss_t) void {
    const tss_base: u64 = @intFromPtr(tss);
    gdt[sd.GDT_NULL] = s.gdt_entry_t.gdt_null_new();
    gdt[sd.GDT_CS_0] = s.gdt_entry_t.gdt_code_new(
        0, // base high
        1, // granularity
        0, // operation size, must be 0 when 64-bit is set
        1, // long mode
        0, // avl
        0xf, // limit high
        1, // present
        0, // dpl
        1, // always 1 for segment
        0, // base middle
        0, // base low
        0xffff, // limit low
    );
    gdt[sd.GDT_DS_0] = user_data_segment(0);
    gdt[sd.GDT_CS_3] = s.gdt_entry_t.gdt_code_new(0, 1, 0, 1, 0, 0xf, 1, 3, 1, 0, 0, 0xffff);
    gdt[sd.GDT_DS_3] = user_data_segment(3);
    gdt[sd.GDT_FS] = user_data_segment(3);
    gdt[sd.GDT_GS] = user_data_segment(3);
    const gdt_tss = s.gdt_tss_t.new(
        tss_base >> 32, // base 63 - 32
        (tss_base & 0xff000000) >> 24, // base 31 - 24
        1, // granularity
        0, // avl
        0, // limit high
        1, // present
        0, // dpl
        9, // desc type
        (tss_base & 0xff0000) >> 16, // base 23-16
        tss_base & 0xffff, // base 15 - 0
        @sizeOf(sd.tss_io_t) - 1,
    );
    gdt[sd.GDT_TSS].words[0] = gdt_tss.words[0];
    gdt[sd.GDT_TSS + 1].words[0] = gdt_tss.words[1];
}

pub fn init_idt_entry(idt: []s.idt_entry_t, interrupt: usize, handler: u64) void {
    var dpl: u64 = 3;
    if (interrupt < hw.int_trap_min and interrupt != hw.int_software_break_request) dpl = 0;
    idt[interrupt] = s.idt_entry_t.interrupt_gate_new(
        handler >> 32, // offset 63 - 32
        (handler >> 16) & 0xffff,
        1, // present
        dpl,
        1, // ist
        sd.SEL_CS_0, // segment selector
        handler & 0xffff, // offset 15 - 0
    );
}

fn init_idt(idt: []s.idt_entry_t) void {
    for (0..hw.int_max + 1) |v| init_idt_entry(idt, v, traps.handlerAddress(v));
}

pub fn init_vm_state() bool {
    sd.x86KScacheLineSizeBits = getCacheLineSizeBits();
    if (sd.x86KScacheLineSizeBits == 0) return false;
    const cacheLineSize = t.BIT(sd.x86KScacheLineSizeBits);
    if (cacheLineSize != config.cache_ln_sz) {
        io.printf("Configured cache line size is {d} but detected size is {d}\n", .{ config.cache_ln_sz, cacheLineSize });
        // Upstream fails here only on SMP.
        if (config.enable_smp_support) return false;
    }
    const gs = &sd.x86KSGlobalState[0];
    init_tss(&gs.x86KStss.tss);
    init_gdt(&gs.x86KSgdt, &gs.x86KStss.tss);
    init_idt(&gs.x86KSidt);
    return true;
}

fn getCacheLineSize() u32 {
    return ((m.x86_cpuid_ebx(1, 0) >> 8) & 0xff) << 3;
}

fn getCacheLineSizeBits() u32 {
    var line_size = getCacheLineSize();
    if (line_size == 0) {
        io.printf("Cacheline size must be >0\n", .{});
        return 0;
    }
    var n: u32 = 0;
    while (line_size & 1 == 0) {
        line_size >>= 1;
        n += 1;
    }
    if (line_size != 1) {
        io.printf("Cacheline size must be a power of two\n", .{});
        return 0;
    }
    return n;
}

/// The operand of lgdt/lidt (seL4 gdt_idt_ptr_t: u16 limit, u64 base, packed).
const gdt_idt_ptr_t = extern struct {
    limit: u16 align(2),
    base_lo: u16,
    base_mid: u16,
    base_hi: u32 align(2),

    fn init(limit: u16, base: u64) gdt_idt_ptr_t {
        return .{ .limit = limit, .base_lo = @truncate(base), .base_mid = @truncate(base >> 16), .base_hi = @truncate(base >> 32) };
    }
};

comptime {
    std.debug.assert(@sizeOf(gdt_idt_ptr_t) == 10);
}

var gdt_idt_ptr: gdt_idt_ptr_t = undefined;

fn x64_install_gdt(ptr: *const gdt_idt_ptr_t) void {
    asm volatile (
        \\lgdt (%[p])
        \\movw $0x10, %%ax
        \\movw %%ax, %%ds
        \\movw %%ax, %%es
        \\movw %%ax, %%ss
        \\movw $0x0, %%ax
        \\movw %%ax, %%fs
        \\movw %%ax, %%gs
        :
        : [p] "r" (ptr),
        : .{ .rax = true, .memory = true });
}

fn x64_install_idt(ptr: *const gdt_idt_ptr_t) void {
    asm volatile ("lidt (%[p])"
        :
        : [p] "r" (ptr),
        : .{ .memory = true });
}

fn x64_install_ldt(sel: u16) void {
    asm volatile ("lldt %[s]"
        :
        : [s] "r" (sel),
    );
}

fn x64_install_tss(sel: u16) void {
    asm volatile ("ltr %[s]"
        :
        : [s] "r" (sel),
    );
}

pub fn init_dtrs() void {
    const gs = &sd.x86KSGlobalState[0];
    gdt_idt_ptr = gdt_idt_ptr_t.init(@sizeOf(s.gdt_entry_t) * sd.GDT_ENTRIES - 1, @intFromPtr(&gs.x86KSgdt));
    // Installing the GDT clobbers gs; stash it with swapgs (it may hold TLS).
    m.swapgs();
    x64_install_gdt(&gdt_idt_ptr);
    m.swapgs();
    gdt_idt_ptr = gdt_idt_ptr_t.init(@sizeOf(s.idt_entry_t) * (hw.int_max + 1) - 1, @intFromPtr(&gs.x86KSidt));
    x64_install_idt(&gdt_idt_ptr);
    x64_install_ldt(sd.SEL_NULL);
    x64_install_tss(sd.SEL_TSS);
}

pub fn init_pat_msr() bool {
    // PAT support: Intel SDM vol 3, 11.12.1.
    if (m.x86_cpuid_edx(0x1, 0x0) & (1 << 16) == 0) {
        io.printf("PAT support not found\n", .{});
        return false;
    }
    var pat: s.x86_pat_msr_t = .{ .words = .{ m.x86_rdmsr_low(m.IA32_PAT_MSR), m.x86_rdmsr_high(m.IA32_PAT_MSR) } };
    // Intel defaults, in case a boot loader changed them, plus write-combining in pa4.
    pat = pat.set_pa0(m.IA32_PAT_MT_WRITE_BACK);
    pat = pat.set_pa1(m.IA32_PAT_MT_WRITE_THROUGH);
    pat = pat.set_pa2(m.IA32_PAT_MT_UNCACHED);
    pat = pat.set_pa3(m.IA32_PAT_MT_UNCACHEABLE);
    pat = pat.set_pa4(m.IA32_PAT_MT_WRITE_COMBINING);
    m.x86_wrmsr(m.IA32_PAT_MSR, (@as(u64, pat.words[1]) << 32) | pat.words[0]);
    return true;
}

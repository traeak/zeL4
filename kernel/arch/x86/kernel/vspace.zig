// SPDX-License-Identifier: GPL-2.0-only
//
// Kernel address space and descriptor tables. Ported from seL4
// src/arch/x86/64/kernel/vspace.c and src/arch/x86/kernel/vspace.c:
//   Copyright 2014, General Dynamics C4 Systems
//   Copyright 2020, Data61, CSIRO (ABN 41 687 119 230)
//
// Boot-time parts (kernel window, kernel devices, GDT, IDT, TSS, PAT,
// syscall MSRs, the initial thread's address space), user address spaces
// (lookups, mapping invocations, ASIDs, VM faults) and, as with setCurrentCR3,
// the TLB inlines of include/arch/x86/arch/64/mode/machine.h and the
// tlb.h headers. Also include/arch/x86/arch/kernel/vspace.h and
// include/arch/x86/arch/64/mode/kernel/vspace.h. No PCID, no SKIM window.
//
// Differences from upstream, for SMP (marked "zeL4:"; PLAN.md, M8):
//   - unmapPageTable, unmapPageDirectory and unmapPDPT clear the entry before
//     they flush;
//   - flushTable flushes whatever address space the current thread is in;
//   - deleteASID and deleteASIDPool clear the ASID's entry before they flush,
//     and the other cores then leave the address space.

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
const fbcon = @import("../../../plat/pc99/fbcon.zig");
const traps = @import("../64/traps.zig");
const tlb_bitmap = @import("tlb_bitmap.zig");
const boot_sys = @import("boot_sys.zig");
const vtd = @import("../../../plat/pc99/intel-vtd.zig");
const amdvi = @import("../../../plat/pc99/amd-vi.zig");
const iospace = @import("../object/iospace.zig");
const ipi = @import("../smp/ipi.zig");
const mode_ipi = @import("../64/smp/ipi.zig");

comptime {
    if (!config.huge_page) @compileError("only the 1 GiB kernel window (CONFIG_HUGE_PAGE) is ported");
    if (config.support_pcid) @compileError("PCID is not ported");
}

// When using the SKIM window to isolate the kernel from the user we also need
// to not use global mappings as having global mappings and entries in the TLB
// is equivalent, for the purpose of exploitation, to having the mappings in
// the kernel window.
const KERNEL_IS_GLOBAL: u64 = if (config.kernel_skim_window) 0 else 1;

/// The top level whose kernel half every user address space copies, and
/// that a thread without a valid address space runs on: the SKIM window's
/// with it, the kernel's own without (upstream's X86_GLOBAL_VSPACE_ROOT).
pub fn X86_GLOBAL_VSPACE_ROOT() *[512]s.pml4e_t {
    return if (config.kernel_skim_window) &sd.x64KSSKIMPML4 else &sd.x64KSKernelPML4;
}

pub fn setCurrentCR3(cr3: s.cr3_t, preserve_translation: t.word_t) void {
    _ = preserve_translation; // only meaningful with PCID
    if (config.kernel_skim_window) {
        // we should only ever be enabling the kernel window, as the bulk of the
        // cr3 loading when using the SKIM window will happen on kernel
        // entry/exit in assembly stubs
        std.debug.assert(cr3.get_pml4_base_address() == hw.kpptr_to_paddr(&sd.x64KSKernelPML4));
    } else {
        sd.MODE_NODE_STATE().x64KSCurrentCR3 = cr3;
    }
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

pub fn map_kernel_window(num_ioapic: u32, ioapic_paddrs: []const t.paddr_t, drhu_list: []const t.paddr_t) bool {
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

    if (!map_kernel_window_devices(&sd.x64KSKernelPT, num_ioapic, ioapic_paddrs, drhu_list)) return false;

    // zeL4: the framebuffer console's own mapping, when it cannot draw
    // through the boot page tables (fbcon.zig; PLAN.md, M7): 2 MiB pages in
    // the device gigabyte, uncached but open to the firmware's
    // write-combining MTRRs (PCD set, PWT clear: PAT entry 2, UC-, both at
    // power-on and as init_pat_msr sets it, so also before init_cpu).
    if (fbcon.kdevMapping()) |fm| {
        var i: usize = 0;
        while (i < fm.pages) : (i += 1) {
            sd.x64KSKernelPD[fbcon.kdev_first_pd + i] = s.pde_t.pde_large_new(
                0, // xd
                fm.paddr + i * t.BIT(t.LARGE_PAGE_BITS), // page_base_address
                0, // pat
                1, // global
                0, // dirty
                0, // accessed
                1, // cache_disabled
                0, // write_through
                0, // super_user
                1, // read_write
                1, // present
            );
        }
    }

    // initialize the TLB bitmap
    if (config.enable_smp_support) tlb_bitmap.tlb_bitmap_init(&sd.x64KSKernelPML4);

    // In boot code, so fine to just trash everything here.
    m.invalidateLocalTranslationAll();
    io.printf("Mapping kernel window is done\n", .{});
    return true;
}

/// The SKIM window: the part of the kernel image between skim_start and
/// skim_end (the trap entry and exit code, and the data they touch before
/// and after the switch of address space) in its own top-level table, which
/// user address spaces copy instead of the whole kernel window.
pub fn map_skim_window(skim_start: t.vptr_t, skim_end: t.vptr_t) bool {
    // Without the SKIM window its tables are empty arrays.
    if (!config.kernel_skim_window) unreachable;
    // place the PDPT into the PML4
    sd.x64KSSKIMPML4[t.GET_PML4_INDEX(hw.PPTR_BASE)] = s.pml4e_t.new(
        0, // xd
        hw.kpptr_to_paddr(&sd.x64KSSKIMPDPT),
        0, // accessed
        0, // cache_disabled
        0, // write_through
        0, // super_user
        1, // read_write
        1, // present
    );
    // place the PD into the kernel_base slot of the PDPT
    sd.x64KSSKIMPDPT[t.GET_PDPT_INDEX(hw.KERNEL_ELF_BASE)] = s.pdpte_t.pdpte_pd_new(
        0, // xd
        hw.kpptr_to_paddr(&sd.x64KSSKIMPD),
        0, // accessed
        0, // cache_disabled
        0, // write_through
        0, // super_user
        1, // read_write
        1, // present
    );
    // map the skim portion into the PD. we expect it to be 2M aligned
    std.debug.assert(skim_start % t.BIT(t.seL4_LargePageBits) == 0);
    std.debug.assert(skim_end % t.BIT(t.seL4_LargePageBits) == 0);
    var paddr: u64 = hw.kpptr_to_paddr(@as(*const u8, @ptrFromInt(skim_start)));
    var i = t.GET_PD_INDEX(skim_start);
    while (i < t.GET_PD_INDEX(skim_end)) : (i += 1) {
        sd.x64KSSKIMPD[i] = s.pde_t.pde_large_new(
            0, // xd
            paddr,
            0, // pat
            KERNEL_IS_GLOBAL, // global
            0, // dirty
            0, // accessed
            0, // cache_disabled
            0, // write_through
            0, // super_user
            1, // read_write
            1, // present
        );
        paddr += t.BIT(t.seL4_LargePageBits);
    }
    return true;
}

fn map_kernel_window_devices(pt: []s.pte_t, num_ioapic: u32, ioapic_paddrs: []const t.paddr_t, drhu_list: []const t.paddr_t) bool {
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
    // map kernel devices: IOMMUs
    if (config.iommu and sd.x86KSamdVi) {
        // zeL4: AMD's have four pages of registers, and may have performance
        // counters after them, which user space must not get either.
        for (drhu_list, boot_sys.boot_state.ivhd_list[0..drhu_list.len]) |phys, ivhd| {
            if (!kboot.reserve_region(.{ .start = phys, .end = phys + ivhd.mmio_size })) return false;
            for (0..amdvi.MMIO_PAGES) |page| {
                pt[idx] = x86_make_device_pte(phys + page * t.BIT(t.PAGE_BITS));
                idx += 1;
                if (idx == t.BIT(t.PT_INDEX_BITS)) return false;
            }
        }
    } else for (drhu_list, 0..) |phys, d| {
        if (!kboot.reserve_region(.{ .start = phys, .end = phys + 0x1000 })) return false;
        std.debug.assert(idx == ((hw.PPTR_DRHU_START + d * t.BIT(t.PAGE_BITS)) & t.MASK(t.LARGE_PAGE_BITS)) >> t.PAGE_BITS);
        pt[idx] = x86_make_device_pte(phys);
        idx += 1;
        if (idx == t.BIT(t.PT_INDEX_BITS)) return false;
    }

    // Mark unused kernel-device pages as not present.
    while (idx < t.BIT(t.PT_INDEX_BITS)) : (idx += 1) pt[idx] = x86_make_empty_pte();
    return true;
}

// ---- descriptor tables ----

pub fn init_tss(tss: *s.tss_t) void {
    const base: u64 = @intFromPtr(&sd.x64KSIRQStack[ks.CURRENT_CPU_INDEX()][sd.IRQ_STACK_SIZE]);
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
    @memset(std.mem.asBytes(&sd.x86KSGlobalState[ks.CURRENT_CPU_INDEX()].x86KStss.io_map), 0xff);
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
    const gs = &sd.x86KSGlobalState[ks.CURRENT_CPU_INDEX()];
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
    const gs = &sd.x86KSGlobalState[ks.CURRENT_CPU_INDEX()];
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

// ---- the initial thread's address space (boot code) ----
//
// Ported from seL4 src/arch/x86/64/kernel/vspace.c and
// src/arch/x86/kernel/vspace.c (write_it_asid_pool, findVSpaceForASID).

const sel4 = @import("../../../api/sel4.zig");
const st = @import("../../../object/structures.zig");
const f = @import("../../../api/failures.zig");

/// The initial thread's ASID.
pub const IT_ASID: st.asid_t = 1;

inline fn tableAt(comptime T: type, pptr: t.pptr_t) *[512]T {
    return @ptrFromInt(pptr);
}

pub fn map_it_frame_cap(pd_cap: st.cap_t, frame_cap: st.cap_t) void {
    const pml4 = tableAt(s.pml4e_t, st.pptr_of_cap(pd_cap));
    const vptr = frame_cap.frame_cap_get_capFMappedAddress();
    const pptr = frame_cap.frame_cap_get_capFBasePtr();

    std.debug.assert(frame_cap.frame_cap_get_capFMapType() == st.X86_MappingVSpace);
    std.debug.assert(frame_cap.frame_cap_get_capFMappedASID() != st.asidInvalid);
    const pml4e = &pml4[t.GET_PML4_INDEX(vptr)];
    std.debug.assert(pml4e.ptr_get_present() != 0);
    const pdpte = &tableAt(s.pdpte_t, hw.paddr_to_pptr(pml4e.ptr_get_pdpt_base_address()))[t.GET_PDPT_INDEX(vptr)];
    std.debug.assert(pdpte.pdpte_pd_ptr_get_present() != 0);
    const pde = &tableAt(s.pde_t, hw.paddr_to_pptr(pdpte.pdpte_pd_ptr_get_pd_base_address()))[t.GET_PD_INDEX(vptr)];
    std.debug.assert(pde.pde_pt_ptr_get_present() != 0);
    const pt = tableAt(s.pte_t, hw.paddr_to_pptr(pde.pde_pt_ptr_get_pt_base_address()));
    pt[t.GET_PT_INDEX(vptr)] = s.pte_t.new(
        0, // xd
        hw.pptr_to_paddr(pptr), // page_base_address
        0, // global
        0, // pat
        0, // dirty
        0, // accessed
        0, // cache_disabled
        0, // write_through
        1, // super_user
        1, // read_write
        1, // present
    );
}

fn map_it_pdpt_cap(vspace_cap: st.cap_t, pdpt_cap: st.cap_t) void {
    const pml4 = tableAt(s.pml4e_t, st.pptr_of_cap(vspace_cap));
    const pdpt = pdpt_cap.pdpt_cap_get_capPDPTBasePtr();
    const vptr = pdpt_cap.pdpt_cap_get_capPDPTMappedAddress();
    std.debug.assert(pdpt_cap.pdpt_cap_get_capPDPTIsMapped() != 0);
    pml4[t.GET_PML4_INDEX(vptr)] = s.pml4e_t.new(
        0, // xd
        hw.pptr_to_paddr(pdpt), // pdpt_base_address
        0, // accessed
        0, // cache_disabled
        0, // write_through
        1, // super_user
        1, // read_write
        1, // present
    );
}

fn map_it_pd_cap(vspace_cap: st.cap_t, pd_cap: st.cap_t) void {
    const pml4 = tableAt(s.pml4e_t, st.pptr_of_cap(vspace_cap));
    const pd = pd_cap.page_directory_cap_get_capPDBasePtr();
    const vptr = pd_cap.page_directory_cap_get_capPDMappedAddress();
    std.debug.assert(pd_cap.page_directory_cap_get_capPDIsMapped() != 0);
    const pml4e = &pml4[t.GET_PML4_INDEX(vptr)];
    std.debug.assert(pml4e.ptr_get_present() != 0);
    const pdpt = tableAt(s.pdpte_t, hw.paddr_to_pptr(pml4e.ptr_get_pdpt_base_address()));
    pdpt[t.GET_PDPT_INDEX(vptr)] = s.pdpte_t.pdpte_pd_new(
        0, // xd
        hw.pptr_to_paddr(pd), // pd_base_address
        0, // accessed
        0, // cache_disabled
        0, // write_through
        1, // super_user
        1, // read_write
        1, // present
    );
}

fn map_it_pt_cap(vspace_cap: st.cap_t, pt_cap: st.cap_t) void {
    const pml4 = tableAt(s.pml4e_t, st.pptr_of_cap(vspace_cap));
    const pt = pt_cap.page_table_cap_get_capPTBasePtr();
    const vptr = pt_cap.page_table_cap_get_capPTMappedAddress();
    std.debug.assert(pt_cap.page_table_cap_get_capPTIsMapped() != 0);
    const pml4e = &pml4[t.GET_PML4_INDEX(vptr)];
    std.debug.assert(pml4e.ptr_get_present() != 0);
    const pdpte = &tableAt(s.pdpte_t, hw.paddr_to_pptr(pml4e.ptr_get_pdpt_base_address()))[t.GET_PDPT_INDEX(vptr)];
    std.debug.assert(pdpte.pdpte_pd_ptr_get_present() != 0);
    const pd = tableAt(s.pde_t, hw.paddr_to_pptr(pdpte.pdpte_pd_ptr_get_pd_base_address()));
    pd[t.GET_PD_INDEX(vptr)] = s.pde_t.pde_pt_new(
        0, // xd
        hw.pptr_to_paddr(pt), // pt_base_address
        0, // accessed
        0, // cache_disabled
        0, // write_through
        1, // super_user
        1, // read_write
        1, // present
    );
}

fn create_it_pdpt_cap(vspace_cap: st.cap_t, pptr: t.pptr_t, vptr: t.vptr_t, asid: st.asid_t) st.cap_t {
    const cap = st.cap_t.pdpt_cap_new(asid, pptr, 1, vptr);
    map_it_pdpt_cap(vspace_cap, cap);
    return cap;
}

fn create_it_pd_cap(vspace_cap: st.cap_t, pptr: t.pptr_t, vptr: t.vptr_t, asid: st.asid_t) st.cap_t {
    const cap = st.cap_t.page_directory_cap_new(asid, pptr, 1, vptr);
    map_it_pd_cap(vspace_cap, cap);
    return cap;
}

fn create_it_pt_cap(vspace_cap: st.cap_t, pptr: t.pptr_t, vptr: t.vptr_t, asid: st.asid_t) st.cap_t {
    const cap = st.cap_t.page_table_cap_new(asid, pptr, 1, vptr);
    map_it_pt_cap(vspace_cap, cap);
    return cap;
}

/// The number of paging structures needed to cover the initial thread's
/// region (seL4 arch_get_n_paging).
pub fn arch_get_n_paging(it_v_reg: t.v_region_t) t.word_t {
    var n = kboot.get_n_paging(it_v_reg, t.PD_INDEX_OFFSET);
    n += kboot.get_n_paging(it_v_reg, t.PDPT_INDEX_OFFSET);
    n += kboot.get_n_paging(it_v_reg, t.PML4_INDEX_OFFSET);
    if (config.iommu) n += if (sd.x86KSamdVi)
        amdvi.amdvi_get_n_paging(&boot_sys.boot_state.rmrr_list)
    else
        vtd.vtd_get_n_paging(&boot_sys.boot_state.rmrr_list);
    return n;
}

pub fn create_it_address_space(root_cnode_cap: st.cap_t, it_v_reg: t.v_region_t) st.cap_t {
    const slot_pos_before = kboot.ndks_boot.slot_pos_cur;
    copyGlobalMappings(tableAt(s.pml4e_t, kboot.rootserver.vspace));
    const vspace_cap = st.cap_t.pml4_cap_new(
        IT_ASID, // capPML4MappedASID
        kboot.rootserver.vspace, // capPML4BasePtr
        1, // capPML4IsMapped
    );
    kboot.write_slot(st.SLOT_PTR(st.pptr_of_cap(root_cnode_cap), sel4.seL4_CapInitThreadVSpace), vspace_cap);

    // Create any PDPTs needed for the user land image.
    var vptr = t.ROUND_DOWN(it_v_reg.start, t.PML4_INDEX_OFFSET);
    while (vptr < it_v_reg.end) : (vptr += t.BIT(t.PML4_INDEX_OFFSET)) {
        if (!kboot.provide_cap(root_cnode_cap, create_it_pdpt_cap(vspace_cap, kboot.it_alloc_paging(), vptr, IT_ASID))) {
            return st.cap_t.null_cap_new();
        }
    }
    // Create any PDs needed for the user land image.
    vptr = t.ROUND_DOWN(it_v_reg.start, t.PDPT_INDEX_OFFSET);
    while (vptr < it_v_reg.end) : (vptr += t.BIT(t.PDPT_INDEX_OFFSET)) {
        if (!kboot.provide_cap(root_cnode_cap, create_it_pd_cap(vspace_cap, kboot.it_alloc_paging(), vptr, IT_ASID))) {
            return st.cap_t.null_cap_new();
        }
    }
    // Create any PTs needed for the user land image.
    vptr = t.ROUND_DOWN(it_v_reg.start, t.PD_INDEX_OFFSET);
    while (vptr < it_v_reg.end) : (vptr += t.BIT(t.PD_INDEX_OFFSET)) {
        if (!kboot.provide_cap(root_cnode_cap, create_it_pt_cap(vspace_cap, kboot.it_alloc_paging(), vptr, IT_ASID))) {
            return st.cap_t.null_cap_new();
        }
    }

    kboot.ndks_boot.bi_frame.userImagePaging = .{ .start = slot_pos_before, .end = kboot.ndks_boot.slot_pos_cur };
    return vspace_cap;
}

/// Copy the kernel's mappings into a new top-level table.
pub fn copyGlobalMappings(new_vspace: *[512]s.pml4e_t) void {
    // Copy from the tlbbitmap_pptr so that we copy the default entries of the
    // tlb bitmap (if it exists). If it doesn't exist then this loop
    // will be equivalent to copying from PPTR_BASE
    var i = t.GET_PML4_INDEX(hw.TLBBITMAP_PPTR);
    while (i < t.BIT(t.PML4_INDEX_BITS)) : (i += 1) {
        new_vspace[i] = X86_GLOBAL_VSPACE_ROOT()[i];
    }
}

fn create_it_frame_cap(pptr: t.pptr_t, vptr: t.vptr_t, asid: st.asid_t, use_large: bool, map_type: t.word_t) st.cap_t {
    const frame_size: t.word_t = if (use_large) st.X86_LargePage else st.X86_SmallPage;
    return st.cap_t.frame_cap_new(
        asid, // capFMappedASID
        pptr, // capFBasePtr
        frame_size, // capFSize
        map_type, // capFMapType
        vptr, // capFMappedAddress
        st.VMReadWrite, // capFVMRights
        0, // capFIsDevice
    );
}

pub fn create_unmapped_it_frame_cap(pptr: t.pptr_t, use_large: bool) st.cap_t {
    return create_it_frame_cap(pptr, 0, st.asidInvalid, use_large, st.X86_MappingNone);
}

pub fn create_mapped_it_frame_cap(vspace_cap: st.cap_t, pptr: t.pptr_t, vptr: t.vptr_t, asid: st.asid_t, use_large: bool, executable: bool) st.cap_t {
    _ = executable;
    const cap = create_it_frame_cap(pptr, vptr, asid, use_large, st.X86_MappingVSpace);
    map_it_frame_cap(vspace_cap, cap);
    return cap;
}

pub fn write_it_asid_pool(it_ap_cap: st.cap_t, it_vspace_cap: st.cap_t) void {
    const ap: *st.asid_pool_t = @ptrFromInt(st.pptr_of_cap(it_ap_cap));
    ap.array[st.ASID_LOW(IT_ASID)] = s.asid_map_t.asid_map_vspace_new(st.pptr_of_cap(it_vspace_cap));
    sd.x86KSASIDTable[st.ASID_HIGH(IT_ASID)] = ap;
}

// ---- ASIDs and the current VM root ----

pub fn findMapForASID(asid: st.asid_t) s.asid_map_t {
    const poolPtr = sd.x86KSASIDTable[st.ASID_HIGH(asid)] orelse return s.asid_map_t.asid_map_none_new();
    return poolPtr.array[st.ASID_LOW(asid)];
}

pub const findVSpaceForASID_ret_t = struct {
    status: f.exception_t,
    vspace_root: ?*[512]s.pml4e_t,
};

pub fn findVSpaceForASID(asid: st.asid_t) findVSpaceForASID_ret_t {
    const asid_map = findMapForASID(asid);
    if (asid_map.get_type() != .asid_map_vspace) {
        f.current_lookup_fault = s.lookup_fault_t.invalid_root_new();
        return .{ .status = .EXCEPTION_LOOKUP_FAULT, .vspace_root = null };
    }
    return .{ .status = .EXCEPTION_NONE, .vspace_root = @ptrFromInt(asid_map.asid_map_vspace_get_vspace_root()) };
}

pub fn getCurrentUserCR3() s.cr3_t {
    if (config.kernel_skim_window) {
        // Construct a cr3_t from the state word, dropping any command
        // information if needed (only PCID adds any).
        const cr3_word = if (config.enable_smp_support) sd.MODE_NODE_STATE().x64KSCurrentUserCR3 else sd.x64KSCurrentUserCR3;
        return .{ .words = .{cr3_word} };
    }
    return getCurrentCR3();
}

/// there is no option for preservation translation when setting the user cr3
/// as it is assumed you want it preserved as you are doing a context switch.
/// If translation needs to be flushed then setCurrentCR3 should be used instead
pub fn setCurrentUserCR3(cr3: s.cr3_t) void {
    if (config.kernel_skim_window) {
        // The restore stubs load it into CR3 on the way out (without PCID
        // there is no preserve-translation bit to add).
        if (config.enable_smp_support) {
            sd.MODE_NODE_STATE().x64KSCurrentUserCR3 = cr3.words[0];
        } else {
            sd.x64KSCurrentUserCR3 = cr3.words[0];
        }
    } else {
        setCurrentCR3(cr3, 1);
    }
}

pub fn setCurrentUserVSpaceRoot(addr: t.paddr_t, pcid: t.word_t) void {
    if (config.kernel_skim_window) {
        setCurrentUserCR3(makeCR3(addr, pcid));
    } else {
        setCurrentVSpaceRoot(addr, pcid);
    }
}

/// Switch to `tcb`'s address space, or to the kernel's if it has no valid one.
pub fn setVMRoot(tcb: *st.tcb_t) void {
    const threadRoot = st.TCB_PTR_CTE_PTR(tcb, st.tcbVTable).cap;
    if (threadRoot.get_capType() != .pml4_cap or threadRoot.pml4_cap_get_capPML4IsMapped() == 0) {
        setCurrentUserVSpaceRoot(hw.kpptr_to_paddr(X86_GLOBAL_VSPACE_ROOT()), 0);
        return;
    }
    const pml4: *[512]s.pml4e_t = @ptrFromInt(threadRoot.pml4_cap_get_capPML4BasePtr());
    const asid = threadRoot.pml4_cap_get_capPML4MappedASID();
    const find_ret = findVSpaceForASID(asid);
    if (find_ret.status != .EXCEPTION_NONE or find_ret.vspace_root != pml4) {
        setCurrentUserVSpaceRoot(hw.kpptr_to_paddr(X86_GLOBAL_VSPACE_ROOT()), 0);
        return;
    }
    const cr3 = makeCR3(hw.pptr_to_paddr(@intFromPtr(pml4)), asid);
    if (getCurrentUserCR3().words[0] != cr3.words[0]) {
        if (config.enable_smp_support) tlb_bitmap.tlb_bitmap_set(pml4, ks.CURRENT_CPU_INDEX());
        setCurrentUserCR3(cr3);
    }
}

// ---- user address spaces (M4) ----
//
// Ported from seL4 src/arch/x86/kernel/vspace.c and
// src/arch/x86/64/kernel/vspace.c, with the inlines of
// include/arch/x86/arch/kernel/vspace.h, include/arch/x86/arch/64/mode/
// kernel/vspace.h, include/arch/x86/arch/kernel/tlb.h,
// include/arch/x86/arch/64/mode/kernel/tlb.h and the TLB parts of
// include/arch/x86/arch/64/mode/machine.h.

const api = @import("api");
const shared = @import("shared_types");
const ks = @import("../../../model/statedata.zig");
const thread = @import("../../../kernel/thread.zig");
const cspace = @import("../../../kernel/cspace.zig");
const cnode = @import("../../../object/cnode.zig");
const tcbo = @import("../../../object/tcb.zig");
const objecttype = @import("../../../object/objecttype.zig");
const syscall = @import("../../../api/syscall.zig");

const cap_t = st.cap_t;
const cte_t = st.cte_t;
const tcb_t = st.tcb_t;
const asid_t = st.asid_t;
const vm_rights_t = st.vm_rights_t;
const exception_t = f.exception_t;
const invocation_label_t = api.invocation_label_t;

/// The top-level paging structure (seL4 vspace_root_t, a PML4).
pub const vspace_root_t = [512]s.pml4e_t;

/// seL4 vm_fault_type_t (include/arch/x86/arch/machine/hardware.h).
pub const vm_fault_type_t = t.word_t;
pub const X86DataFault: vm_fault_type_t = 0; // seL4_DataFault
pub const X86InstructionFault: vm_fault_type_t = 1; // seL4_InstructionFault

/// CONFIG_USER_STACK_TRACE_LENGTH of the reference configuration.
const USER_STACK_TRACE_LENGTH = 16;

pub const isVTableRoot = st.isVTableRoot;

// ---- TLB maintenance (non-PCID) ----

pub const INVPCID_TYPE_ADDR: t.word_t = 0;
pub const INVPCID_TYPE_SINGLE: t.word_t = 1;
pub const INVPCID_TYPE_ALL_GLOBAL: t.word_t = 2; // also invalidate global
pub const INVPCID_TYPE_ALL: t.word_t = 3;

pub fn getCurrentCR3() s.cr3_t {
    if (config.kernel_skim_window) {
        // If we're running in the kernel to call this function, then by
        // definition this must be the current cr3
        return s.cr3_t.new(hw.kpptr_to_paddr(&sd.x64KSKernelPML4), 0);
    }
    return sd.MODE_NODE_STATE().x64KSCurrentCR3;
}

pub fn getCurrentUserVSpaceRoot() t.paddr_t {
    return getCurrentUserCR3().get_pml4_base_address();
}

/// Without PCID support every type but a single address becomes a CR3
/// reload (or, for global mappings, a CR4.PGE toggle).
pub fn invalidateLocalPCID(type_: t.word_t, vaddr: t.word_t, asid: asid_t) void {
    _ = asid;
    switch (type_) {
        INVPCID_TYPE_ADDR => asm volatile ("invlpg (%[vptr])"
            :
            : [vptr] "r" (vaddr),
            : .{ .memory = true }),
        // reload CR3 to perform a full flush
        INVPCID_TYPE_SINGLE, INVPCID_TYPE_ALL => setCurrentCR3(getCurrentCR3(), 0),
        // clear and reset the global bit to flush global mappings
        INVPCID_TYPE_ALL_GLOBAL => m.invalidateLocalTranslationAll(),
        else => {},
    }
}

pub fn invalidateLocalTranslationSingle(vptr: t.vptr_t) void {
    // Used for global kernel mappings, and only in boot code: flush everything.
    _ = vptr;
    invalidateLocalPCID(INVPCID_TYPE_ALL_GLOBAL, 0, 0);
}

pub fn invalidateLocalTranslationSingleASID(vptr: t.vptr_t, asid: asid_t) void {
    invalidateLocalPCID(INVPCID_TYPE_ADDR, vptr, asid);
}

pub fn invalidateLocalPageStructureCacheASID(root: t.paddr_t, asid: asid_t) void {
    _ = root;
    _ = asid;
    // Invalidate the page structure cache by a dummy invalidation of a TLB entry.
    asm volatile ("invlpg (%[vptr])"
        :
        : [vptr] "r" (@as(t.word_t, 0)),
        : .{ .memory = true });
}

pub fn invalidateLocalASID(vspace: *vspace_root_t, asid: asid_t) void {
    invalidateLocalPCID(INVPCID_TYPE_SINGLE, 0, asid);
    if (config.enable_smp_support) {
        if (hw.pptr_to_paddr(@intFromPtr(vspace)) != getCurrentUserVSpaceRoot()) {
            tlb_bitmap.tlb_bitmap_unset(vspace, ks.CURRENT_CPU_INDEX());
        }
    }
}

// tlb.h: `mask` selects remote cores for shootdowns, which only exist with
// SMP.

/// SMP_TERNARY(tlb_bitmap_get(vspace), 0)
inline fn tlbMask(vspace: *const vspace_root_t) t.word_t {
    return if (config.enable_smp_support) tlb_bitmap.tlb_bitmap_get(vspace) else 0;
}

pub fn invalidatePageStructureCacheASID(root: t.paddr_t, asid: asid_t, mask: t.word_t) void {
    invalidateLocalPageStructureCacheASID(root, asid);
    if (config.enable_smp_support) ipi.doRemoteInvalidatePageStructureCacheASID(root, asid, mask);
}

pub fn invalidateTranslationSingle(vptr: t.vptr_t, mask: t.word_t) void {
    invalidateLocalTranslationSingle(vptr);
    if (config.enable_smp_support) ipi.doRemoteInvalidateTranslationSingle(vptr, mask);
}

pub fn invalidateTranslationSingleASID(vptr: t.vptr_t, asid: asid_t, mask: t.word_t) void {
    invalidateLocalTranslationSingleASID(vptr, asid);
    if (config.enable_smp_support) ipi.doRemoteInvalidateTranslationSingleASID(vptr, asid, mask);
}

pub fn invalidateTranslationAll(mask: t.word_t) void {
    m.invalidateLocalTranslationAll();
    if (config.enable_smp_support) ipi.doRemoteInvalidateTranslationAll(mask);
}

pub fn invalidatePCID(type_: t.word_t, vaddr: t.word_t, asid: asid_t, mask: t.word_t) void {
    invalidateLocalPCID(type_, vaddr, asid);
    if (config.enable_smp_support) mode_ipi.doRemoteInvalidatePCID(type_, vaddr, asid, mask);
}

pub fn invalidateASID(vspace: *vspace_root_t, asid: asid_t, mask: t.word_t) void {
    invalidateLocalASID(vspace, asid);
    if (config.enable_smp_support) mode_ipi.doRemoteInvalidateASID(vspace, asid, mask);
}

// ---- include/arch/x86/arch/kernel/vspace.h ----

pub const lookupPTSlot_ret_t = struct {
    status: exception_t,
    ptSlot: ?*s.pte_t,
};

pub const lookupPDSlot_ret_t = struct {
    status: exception_t,
    pdSlot: ?*s.pde_t,
};

pub const lookupPDPTSlot_ret_t = struct {
    status: exception_t,
    pdptSlot: ?*s.pdpte_t,
};

pub inline fn checkVPAlignment(sz: t.word_t, w: t.word_t) bool {
    return t.IS_ALIGNED(w, st.pageBitsForSize(sz));
}

pub fn x86_make_empty_root_mapping() s.pml4e_t {
    return s.pml4e_t.new(0, 0, 0, 0, 0, 0, 0, 0);
}

// ---- src/arch/x86/kernel/vspace.c ----

fn performPageGetAddress(vbase_ptr: t.pptr_t, call: bool) exception_t {
    // Get the physical address of this frame.
    const capFBasePtr = hw.pptr_to_paddr(vbase_ptr);
    const thr = ks.NODE_STATE().ksCurThread;
    if (call) {
        const ipcBuffer = lookupIPCBuffer(true, thr);
        sd.setRegister(thr, sd.badgeRegister, 0);
        const length: t.word_t = tcbo.setMR(thr, ipcBuffer, 0, capFBasePtr);
        sd.setRegister(thr, sd.msgInfoRegister, shared.seL4_MessageInfo_t.new(0, 0, 0, length).words[0]);
    }
    thread.setThreadState(ks.NODE_STATE().ksCurThread, st.ThreadState_Running);
    return .EXCEPTION_NONE;
}

pub fn deleteASIDPool(asid_base: asid_t, pool: *st.asid_pool_t) void {
    // Haskell error: "ASID pool's base must be aligned"
    std.debug.assert(t.IS_ALIGNED(asid_base, st.asidLowBits));

    if (sd.x86KSASIDTable[st.ASID_HIGH(asid_base)] == pool) {
        // zeL4: first, as in deleteASID; upstream does it after the loop.
        sd.x86KSASIDTable[st.ASID_HIGH(asid_base)] = null;
        var offset: t.word_t = 0;
        while (offset < t.BIT(st.asidLowBits)) : (offset += 1) {
            const asid_map = pool.array[offset];
            if (asid_map.get_type() == .asid_map_vspace) {
                const vspace: *vspace_root_t = @ptrFromInt(asid_map.asid_map_vspace_get_vspace_root());
                hwASIDInvalidate(asid_base + offset, vspace);
            }
        }
        setVMRoot(ks.NODE_STATE().ksCurThread);
    }
}

pub fn performASIDControlInvocation(frame: t.pptr_t, slot: *cte_t, parent: *cte_t, asid_base: asid_t) exception_t {
    parent.cap.untyped_cap_ptr_set_capFreeIndex(st.MAX_FREE_INDEX(parent.cap.untyped_cap_get_capBlockSize()));

    const p: [*]u8 = @ptrFromInt(frame);
    @memset(p[0..t.BIT(st.pageBitsForSize(st.X86_SmallPage))], 0);

    cnode.cteInsert(
        cap_t.asid_pool_cap_new(
            asid_base, // capASIDBase
            frame, // capASIDPool
        ),
        parent,
        slot,
    );
    // Haskell error: "ASID pool's base must be aligned"
    std.debug.assert((asid_base & t.MASK(st.asidLowBits)) == 0);
    sd.x86KSASIDTable[st.ASID_HIGH(asid_base)] = @ptrFromInt(frame);

    return .EXCEPTION_NONE;
}

pub fn deleteASID(asid: asid_t, vspace: *vspace_root_t) void {
    const poolPtr = sd.x86KSASIDTable[st.ASID_HIGH(asid)] orelse return;
    const asid_map = poolPtr.array[st.ASID_LOW(asid)];
    if (asid_map.get_type() == .asid_map_vspace and
        asid_map.asid_map_vspace_get_vspace_root() == @intFromPtr(vspace))
    {
        // zeL4: the entry goes first, so that the other cores leave the
        // address space (Mode_handleRemoteCall). Upstream flushes first.
        poolPtr.array[st.ASID_LOW(asid)] = s.asid_map_t.asid_map_none_new();
        hwASIDInvalidate(asid, vspace);
        setVMRoot(ks.NODE_STATE().ksCurThread);
    }
}

/// The kernel address of `thread`'s IPC buffer, or null if it has no
/// usable one (the receiver needs write access).
pub fn lookupIPCBuffer(isReceiver: bool, thr: *tcb_t) ?[*]t.word_t {
    const w_bufferPtr = thr.tcbIPCBuffer;
    const bufferCap = st.TCB_PTR_CTE_PTR(thr, st.tcbBuffer).cap;

    if (bufferCap.get_capType() != .frame_cap) return null;
    if (bufferCap.frame_cap_get_capFIsDevice() != 0) return null;

    const vm_rights = bufferCap.frame_cap_get_capFVMRights();
    if (vm_rights == st.VMReadWrite or (!isReceiver and vm_rights == st.VMReadOnly)) {
        const basePtr = bufferCap.frame_cap_get_capFBasePtr();
        const pageBits = st.pageBitsForSize(bufferCap.frame_cap_get_capFSize());
        return @ptrFromInt(basePtr + (w_bufferPtr & t.MASK(pageBits)));
    } else {
        return null;
    }
}

pub fn isValidVTableRoot(cap: cap_t) bool {
    return isValidNativeRoot(cap);
}

pub fn handleVMFault(thr: *tcb_t, vm_faultType: vm_fault_type_t) exception_t {
    const addr = m.read_cr2(); // getFaultAddr
    const fault: u32 = @truncate(sd.getRegister(thr, sd.Error));

    switch (vm_faultType) {
        X86DataFault => {
            f.current_fault = s.seL4_Fault_t.VMFault_new(addr, fault, 0);
            return .EXCEPTION_FAULT;
        },
        X86InstructionFault => {
            f.current_fault = s.seL4_Fault_t.VMFault_new(addr, fault, 1);
            return .EXCEPTION_FAULT;
        },
        else => @panic("Invalid VM fault type"),
    }
}

pub fn WritableFromVMRights(vm_rights: vm_rights_t) u32 {
    return switch (vm_rights) {
        st.VMReadOnly => 0,
        st.VMKernelOnly, st.VMReadWrite => 1,
        else => @panic("Invalid VM rights"),
    };
}

pub fn SuperUserFromVMRights(vm_rights: vm_rights_t) u32 {
    return switch (vm_rights) {
        st.VMKernelOnly => 0,
        st.VMReadOnly, st.VMReadWrite => 1,
        else => @panic("Invalid VM rights"),
    };
}

pub fn lookupPTSlot(vspace: *vspace_root_t, vptr: t.vptr_t) lookupPTSlot_ret_t {
    const pdSlot = lookupPDSlot(vspace, vptr);
    if (pdSlot.status != .EXCEPTION_NONE) {
        return .{ .status = pdSlot.status, .ptSlot = null };
    }
    const pde = pdSlot.pdSlot.?;
    if (pde.ptr_get_page_size() != .pde_pt or pde.pde_pt_ptr_get_present() == 0) {
        f.current_lookup_fault = s.lookup_fault_t.missing_capability_new(t.PAGE_BITS + t.PT_INDEX_BITS);
        return .{ .status = .EXCEPTION_LOOKUP_FAULT, .ptSlot = null };
    } else {
        const pt = tableAt(s.pte_t, hw.paddr_to_pptr(pde.pde_pt_ptr_get_pt_base_address()));
        const ptIndex = (vptr >> t.PAGE_BITS) & t.MASK(t.PT_INDEX_BITS);
        return .{ .status = .EXCEPTION_NONE, .ptSlot = &pt[ptIndex] };
    }
}

pub fn checkValidIPCBuffer(vptr: t.vptr_t, cap: cap_t) exception_t {
    if (cap.get_capType() != .frame_cap) {
        io.userError(@src(), "IPC Buffer is an invalid cap.", .{});
        f.current_syscall_error.type = f.seL4_IllegalOperation;
        return .EXCEPTION_SYSCALL_ERROR;
    }
    if (cap.frame_cap_get_capFIsDevice() != 0) {
        io.userError(@src(), "Specifying a device frame as an IPC buffer is not permitted.", .{});
        f.current_syscall_error.type = f.seL4_IllegalOperation;
        return .EXCEPTION_SYSCALL_ERROR;
    }
    if (!t.IS_ALIGNED(vptr, sel4.seL4_IPCBufferSizeBits)) {
        io.userError(@src(), "IPC Buffer vaddr 0x{x} is not aligned.", .{@as(u32, @truncate(vptr))});
        f.current_syscall_error.type = f.seL4_AlignmentError;
        return .EXCEPTION_SYSCALL_ERROR;
    }
    return .EXCEPTION_NONE;
}

pub fn maskVMRights(vm_rights: vm_rights_t, cap_rights_mask: shared.seL4_CapRights_t) vm_rights_t {
    if (vm_rights == st.VMReadOnly and cap_rights_mask.get_capAllowRead() != 0) {
        return st.VMReadOnly;
    }
    if (vm_rights == st.VMReadWrite and cap_rights_mask.get_capAllowRead() != 0) {
        if (cap_rights_mask.get_capAllowWrite() == 0) {
            return st.VMReadOnly;
        } else {
            return st.VMReadWrite;
        }
    }
    if (vm_rights == st.VMReadWrite and
        cap_rights_mask.get_capAllowRead() == 0 and
        cap_rights_mask.get_capAllowWrite() != 0)
    {
        io.userError(@src(), "Attempted to make unsupported write only mapping", .{});
    }
    return st.VMKernelOnly;
}

pub fn flushTable(vspace: *vspace_root_t, vptr: t.word_t, pt: *[512]s.pte_t, asid: asid_t) void {
    std.debug.assert(t.IS_ALIGNED(vptr, t.PT_INDEX_BITS + t.PAGE_BITS));

    // check if page table belongs to current address space
    const threadRoot = st.TCB_PTR_CTE_PTR(ks.NODE_STATE().ksCurThread, st.tcbVTable).cap;
    // find valid mappings
    var i: t.word_t = 0;
    while (i < t.BIT(t.PT_INDEX_BITS)) : (i += 1) {
        if (pt[i].get_present() != 0) {
            // zeL4: with SMP always, as another core may run the changed
            // address space whatever the current thread's is. Upstream
            // checks only the current thread's and leaves that core's
            // translations in place.
            if (config.support_pcid or config.enable_smp_support or (isValidNativeRoot(threadRoot) and
                st.pptr_of_cap(threadRoot) == @intFromPtr(vspace)))
            {
                invalidateTranslationSingleASID(vptr +% (i << t.PAGE_BITS), asid, tlbMask(vspace));
            }
        }
    }
}

pub fn unmapPage(page_size: t.word_t, asid: asid_t, vptr: t.vptr_t, pptr: t.pptr_t) void {
    const find_ret = findVSpaceForASID(asid);
    if (find_ret.status != .EXCEPTION_NONE) return;
    const vroot = find_ret.vspace_root.?;

    switch (page_size) {
        st.X86_SmallPage => {
            const lu_ret = lookupPTSlot(vroot, vptr);
            if (lu_ret.status != .EXCEPTION_NONE) return;
            const pte = lu_ret.ptSlot.?;
            if (!(pte.ptr_get_present() != 0 and
                pte.ptr_get_page_base_address() == hw.pptr_to_paddr(pptr))) return;
            pte.* = makeUserPTEInvalid();
        },
        st.X86_LargePage => {
            const pd_ret = lookupPDSlot(vroot, vptr);
            if (pd_ret.status != .EXCEPTION_NONE) return;
            const pde = pd_ret.pdSlot.?;
            if (!(pde.ptr_get_page_size() == .pde_large and
                pde.pde_large_ptr_get_present() != 0 and
                pde.pde_large_ptr_get_page_base_address() == hw.pptr_to_paddr(pptr))) return;
            pde.* = makeUserPDEInvalid();
        },
        else => {
            if (!modeUnmapPage(page_size, vroot, vptr, pptr)) return;
        },
    }

    invalidateTranslationSingleASID(vptr, asid, tlbMask(vroot));
}

pub fn unmapPageTable(asid: asid_t, vaddr: t.vptr_t, pt: *[512]s.pte_t) void {
    const find_ret = findVSpaceForASID(asid);
    if (find_ret.status != .EXCEPTION_NONE) return;
    const vroot = find_ret.vspace_root.?;

    const lu_ret = lookupPDSlot(vroot, vaddr);
    if (lu_ret.status != .EXCEPTION_NONE) return;
    const pdSlot = lu_ret.pdSlot.?;

    // check if the PD actually refers to the PT
    if (!(pdSlot.ptr_get_page_size() == .pde_pt and
        pdSlot.pde_pt_ptr_get_present() != 0 and
        pdSlot.pde_pt_ptr_get_pt_base_address() == hw.pptr_to_paddr(@intFromPtr(pt)))) return;

    // zeL4: upstream flushes first, so a thread running on another core can
    // load the old translation again before the entry is cleared.
    pdSlot.* = makeUserPDEInvalid();

    flushTable(vroot, vaddr, pt, asid);

    invalidatePageStructureCacheASID(hw.pptr_to_paddr(@intFromPtr(vroot)), asid, tlbMask(vroot));
}

fn performX86PageInvocationMapPTE(cap: cap_t, ctSlot: *cte_t, ptSlot: *s.pte_t, pte: s.pte_t, vspace: *vspace_root_t) exception_t {
    ctSlot.cap = cap;
    ptSlot.* = pte;
    invalidatePageStructureCacheASID(hw.pptr_to_paddr(@intFromPtr(vspace)), cap.frame_cap_get_capFMappedASID(), tlbMask(vspace));
    return .EXCEPTION_NONE;
}

fn performX86PageInvocationMapPDE(cap: cap_t, ctSlot: *cte_t, pdSlot: *s.pde_t, pde: s.pde_t, vspace: *vspace_root_t) exception_t {
    ctSlot.cap = cap;
    pdSlot.* = pde;
    invalidatePageStructureCacheASID(hw.pptr_to_paddr(@intFromPtr(vspace)), cap.frame_cap_get_capFMappedASID(), tlbMask(vspace));
    return .EXCEPTION_NONE;
}

fn performX86PageInvocationUnmap(cap: cap_t, ctSlot: *cte_t) exception_t {
    std.debug.assert(cap.frame_cap_get_capFMappedASID() != 0);
    std.debug.assert(cap.frame_cap_get_capFMapType() == st.X86_MappingVSpace);
    if (cap.frame_cap_get_capFMappedASID() != 0) {
        unmapPage(
            cap.frame_cap_get_capFSize(),
            cap.frame_cap_get_capFMappedASID(),
            cap.frame_cap_get_capFMappedAddress(),
            cap.frame_cap_get_capFBasePtr(),
        );
    }

    ctSlot.cap.frame_cap_ptr_set_capFMappedAddress(0);
    ctSlot.cap.frame_cap_ptr_set_capFMappedASID(st.asidInvalid);
    ctSlot.cap.frame_cap_ptr_set_capFMapType(st.X86_MappingNone);

    return .EXCEPTION_NONE;
}

fn performX86FrameInvocationUnmap(cap: cap_t, cte: *cte_t) exception_t {
    if (cap.frame_cap_get_capFMappedASID() != st.asidInvalid) {
        switch (cap.frame_cap_get_capFMapType()) {
            st.X86_MappingVSpace => return performX86PageInvocationUnmap(cap, cte),
            st.X86_MappingIOSpace => if (config.iommu) return iospace.performX86IOUnMapInvocation(cap, cte),
            // X86_MappingEPT needs CONFIG_VTX.
            st.X86_MappingNone => @panic("Mapped frame cap was not mapped"),
            else => {},
        }
    }
    return .EXCEPTION_NONE;
}

const create_mapping_pte_return_t = struct {
    status: exception_t,
    pte: s.pte_t = undefined,
    ptSlot: ?*s.pte_t = null,
};

fn createSafeMappingEntries_PTE(base: t.paddr_t, vaddr: t.word_t, vmRights: vm_rights_t, attr: s.vm_attributes_t, vspace: *vspace_root_t) create_mapping_pte_return_t {
    const lu_ret = lookupPTSlot(vspace, vaddr);
    if (lu_ret.status != .EXCEPTION_NONE) {
        f.current_syscall_error.type = f.seL4_FailedLookup;
        f.current_syscall_error.failedLookupWasSource = false;
        // current_lookup_fault will have been set by lookupPTSlot
        return .{ .status = .EXCEPTION_SYSCALL_ERROR };
    }
    return .{
        .status = .EXCEPTION_NONE,
        .pte = makeUserPTE(base, attr, vmRights),
        .ptSlot = lu_ret.ptSlot,
    };
}

const create_mapping_pde_return_t = struct {
    status: exception_t,
    pde: s.pde_t = undefined,
    pdSlot: ?*s.pde_t = null,
};

fn createSafeMappingEntries_PDE(base: t.paddr_t, vaddr: t.word_t, vmRights: vm_rights_t, attr: s.vm_attributes_t, vspace: *vspace_root_t) create_mapping_pde_return_t {
    const lu_ret = lookupPDSlot(vspace, vaddr);
    if (lu_ret.status != .EXCEPTION_NONE) {
        f.current_syscall_error.type = f.seL4_FailedLookup;
        f.current_syscall_error.failedLookupWasSource = false;
        // current_lookup_fault will have been set by lookupPDSlot
        return .{ .status = .EXCEPTION_SYSCALL_ERROR };
    }
    const pdSlot = lu_ret.pdSlot.?;

    // check for existing page table
    if (pdSlot.ptr_get_page_size() == .pde_pt and pdSlot.pde_pt_ptr_get_present() != 0) {
        f.current_syscall_error.type = f.seL4_DeleteFirst;
        return .{ .status = .EXCEPTION_SYSCALL_ERROR, .pdSlot = pdSlot };
    }

    return .{
        .status = .EXCEPTION_NONE,
        .pde = makeUserPDELargePage(base, attr, vmRights),
        .pdSlot = pdSlot,
    };
}

pub fn decodeX86FrameInvocation(invLabel: t.word_t, length: t.word_t, cte: *cte_t, cap_in: cap_t, call: bool, buffer: ?[*]t.word_t) exception_t {
    var cap = cap_in;
    const label: invocation_label_t = @fromBackingInt(@intCast(invLabel));
    if (config.iommu) {
        // MapIO
        if (label == .X86PageMapIO) return iospace.decodeX86IOMapInvocation(length, cte, cap, buffer);
    }
    switch (label) {
        .X86PageMap => { // Map
            if (length < 3 or tcbo.current_extra_caps.excaprefs[0] == null) {
                f.current_syscall_error.type = f.seL4_TruncatedMessage;
                return .EXCEPTION_SYSCALL_ERROR;
            }

            const frameSize = cap.frame_cap_get_capFSize();
            const vaddr = syscall.getSyscallArg(0, buffer);
            const w_rightsMask = syscall.getSyscallArg(1, buffer);
            const vmAttr = st.vmAttributesFromWord(syscall.getSyscallArg(2, buffer));
            const vspaceCap = tcbo.current_extra_caps.excaprefs[0].?.cap;

            const capVMRights = cap.frame_cap_get_capFVMRights();

            if (!isValidNativeRoot(vspaceCap)) {
                io.userError(@src(), "X86FrameMap: Attempting to map frame into invalid page directory cap.", .{});
                f.current_syscall_error.type = f.seL4_InvalidCapability;
                f.current_syscall_error.invalidCapNumber = 1;
                return .EXCEPTION_SYSCALL_ERROR;
            }
            const vspace: *vspace_root_t = @ptrFromInt(st.pptr_of_cap(vspaceCap));
            const asid = st.cap_get_capMappedASID(vspaceCap);

            if (cap.frame_cap_get_capFMappedASID() != st.asidInvalid) {
                if (cap.frame_cap_get_capFMappedASID() != asid) {
                    f.current_syscall_error.type = f.seL4_InvalidCapability;
                    f.current_syscall_error.invalidCapNumber = 1;
                    return .EXCEPTION_SYSCALL_ERROR;
                }

                if (cap.frame_cap_get_capFMapType() != st.X86_MappingVSpace) {
                    io.userError(@src(), "X86Frame: Attempting to remap frame with different mapping type", .{});
                    f.current_syscall_error.type = f.seL4_IllegalOperation;
                    return .EXCEPTION_SYSCALL_ERROR;
                }

                if (cap.frame_cap_get_capFMappedAddress() != vaddr) {
                    io.userError(@src(), "X86Frame: Attempting to map frame into multiple addresses", .{});
                    f.current_syscall_error.type = f.seL4_InvalidArgument;
                    f.current_syscall_error.invalidArgumentNumber = 0;
                    return .EXCEPTION_SYSCALL_ERROR;
                }
            } else {
                const vtop = vaddr +% t.BIT(st.pageBitsForSize(frameSize));

                // check vaddr and vtop against USER_TOP to catch case where vaddr + frame_size wrapped around
                if (hw.USER_TOP < vaddr or hw.USER_TOP < vtop) {
                    io.userError(@src(), "X86Frame: Mapping address too high.", .{});
                    f.current_syscall_error.type = f.seL4_InvalidArgument;
                    f.current_syscall_error.invalidArgumentNumber = 0;
                    return .EXCEPTION_SYSCALL_ERROR;
                }
            }

            {
                const find_ret = findVSpaceForASID(asid);
                if (find_ret.status != .EXCEPTION_NONE) {
                    f.current_syscall_error.type = f.seL4_FailedLookup;
                    f.current_syscall_error.failedLookupWasSource = false;
                    return .EXCEPTION_SYSCALL_ERROR;
                }

                if (find_ret.vspace_root != vspace) {
                    f.current_syscall_error.type = f.seL4_InvalidCapability;
                    f.current_syscall_error.invalidCapNumber = 1;
                    return .EXCEPTION_SYSCALL_ERROR;
                }
            }

            // rightsFromWord
            const vmRights = maskVMRights(capVMRights, .{ .words = .{w_rightsMask} });

            if (!checkVPAlignment(frameSize, vaddr)) {
                f.current_syscall_error.type = f.seL4_AlignmentError;
                return .EXCEPTION_SYSCALL_ERROR;
            }

            const paddr = hw.pptr_to_paddr(cap.frame_cap_get_capFBasePtr());

            cap = cap.frame_cap_set_capFMappedASID(asid);
            cap = cap.frame_cap_set_capFMappedAddress(vaddr);
            cap = cap.frame_cap_set_capFMapType(st.X86_MappingVSpace);

            switch (frameSize) {
                // PTE mappings
                st.X86_SmallPage => {
                    const map_ret = createSafeMappingEntries_PTE(paddr, vaddr, vmRights, vmAttr, vspace);
                    if (map_ret.status != .EXCEPTION_NONE) return map_ret.status;

                    thread.setThreadState(ks.NODE_STATE().ksCurThread, st.ThreadState_Restart);
                    return performX86PageInvocationMapPTE(cap, cte, map_ret.ptSlot.?, map_ret.pte, vspace);
                },
                // PDE mappings
                st.X86_LargePage => {
                    const map_ret = createSafeMappingEntries_PDE(paddr, vaddr, vmRights, vmAttr, vspace);
                    if (map_ret.status != .EXCEPTION_NONE) return map_ret.status;

                    thread.setThreadState(ks.NODE_STATE().ksCurThread, st.ThreadState_Restart);
                    return performX86PageInvocationMapPDE(cap, cte, map_ret.pdSlot.?, map_ret.pde, vspace);
                },
                else => return decodeX86ModeMapPage(invLabel, frameSize, cte, cap, vspace, vaddr, paddr, vmRights, vmAttr),
            }
        },

        .X86PageUnmap => { // Unmap
            thread.setThreadState(ks.NODE_STATE().ksCurThread, st.ThreadState_Restart);
            return performX86FrameInvocationUnmap(cap, cte);
        },

        // X86PageMapIO is above the switch, as its label exists only with
        // CONFIG_IOMMU; X86PageMapEPT needs CONFIG_VTX.

        .X86PageGetAddress => {
            // Return it in the first message register.
            thread.setThreadState(ks.NODE_STATE().ksCurThread, st.ThreadState_Restart);
            return performPageGetAddress(cap.frame_cap_get_capFBasePtr(), call);
        },

        else => {
            f.current_syscall_error.type = f.seL4_IllegalOperation;
            return .EXCEPTION_SYSCALL_ERROR;
        },
    }
}

fn performX86PageTableInvocationUnmap(cap: cap_t, ctSlot: *cte_t) exception_t {
    if (cap.page_table_cap_get_capPTIsMapped() != 0) {
        const pt = tableAt(s.pte_t, cap.page_table_cap_get_capPTBasePtr());
        unmapPageTable(
            cap.page_table_cap_get_capPTMappedASID(),
            cap.page_table_cap_get_capPTMappedAddress(),
            pt,
        );
        kboot.clearMemory(@intFromPtr(pt), objecttype.cap_get_capSizeBits(cap));
    }
    ctSlot.cap.page_table_cap_ptr_set_capPTIsMapped(0);
    return .EXCEPTION_NONE;
}

fn performX86PageTableInvocationMap(cap: cap_t, ctSlot: *cte_t, pde: s.pde_t, pdSlot: *s.pde_t, root: *vspace_root_t) exception_t {
    ctSlot.cap = cap;
    pdSlot.* = pde;
    invalidatePageStructureCacheASID(hw.pptr_to_paddr(@intFromPtr(root)), cap.page_table_cap_get_capPTMappedASID(), tlbMask(root));
    return .EXCEPTION_NONE;
}

fn decodeX86PageTableInvocation(invLabel: t.word_t, length: t.word_t, cte: *cte_t, cap_in: cap_t, buffer: ?[*]t.word_t) exception_t {
    var cap = cap_in;
    const label: invocation_label_t = @fromBackingInt(@intCast(invLabel));

    if (label == .X86PageTableUnmap) {
        if (!cnode.isFinalCapability(cte)) {
            f.current_syscall_error.type = f.seL4_RevokeFirst;
            io.userError(@src(), "X86PageTable: Cannot unmap if more than one cap exists.", .{});
            return .EXCEPTION_SYSCALL_ERROR;
        }
        thread.setThreadState(ks.NODE_STATE().ksCurThread, st.ThreadState_Restart);
        return performX86PageTableInvocationUnmap(cap, cte);
    }

    if (label != .X86PageTableMap) {
        io.userError(@src(), "X86PageTable: Illegal operation.", .{});
        f.current_syscall_error.type = f.seL4_IllegalOperation;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    if (length < 2 or tcbo.current_extra_caps.excaprefs[0] == null) {
        io.userError(@src(), "X86PageTable: Truncated message.", .{});
        f.current_syscall_error.type = f.seL4_TruncatedMessage;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    if (cap.page_table_cap_get_capPTIsMapped() != 0) {
        io.userError(@src(), "X86PageTable: Page table is already mapped to a page directory.", .{});
        f.current_syscall_error.type = f.seL4_InvalidCapability;
        f.current_syscall_error.invalidCapNumber = 0;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    const vaddr = syscall.getSyscallArg(0, buffer) & ~t.MASK(t.PT_INDEX_BITS + t.PAGE_BITS);
    const attr = st.vmAttributesFromWord(syscall.getSyscallArg(1, buffer));
    const vspaceCap = tcbo.current_extra_caps.excaprefs[0].?.cap;

    if (!isValidNativeRoot(vspaceCap)) {
        f.current_syscall_error.type = f.seL4_InvalidCapability;
        f.current_syscall_error.invalidCapNumber = 1;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    const vspace: *vspace_root_t = @ptrFromInt(st.pptr_of_cap(vspaceCap));
    const asid = st.cap_get_capMappedASID(vspaceCap);

    if (hw.USER_TOP < vaddr) {
        io.userError(@src(), "X86PageTable: Mapping address too high.", .{});
        f.current_syscall_error.type = f.seL4_InvalidArgument;
        f.current_syscall_error.invalidArgumentNumber = 0;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    {
        const find_ret = findVSpaceForASID(asid);
        if (find_ret.status != .EXCEPTION_NONE) {
            f.current_syscall_error.type = f.seL4_FailedLookup;
            f.current_syscall_error.failedLookupWasSource = false;
            return .EXCEPTION_SYSCALL_ERROR;
        }

        if (find_ret.vspace_root != vspace) {
            f.current_syscall_error.type = f.seL4_InvalidCapability;
            f.current_syscall_error.invalidCapNumber = 1;
            return .EXCEPTION_SYSCALL_ERROR;
        }
    }

    const pdSlot = lookupPDSlot(vspace, vaddr);
    if (pdSlot.status != .EXCEPTION_NONE) {
        f.current_syscall_error.type = f.seL4_FailedLookup;
        f.current_syscall_error.failedLookupWasSource = false;
        return .EXCEPTION_SYSCALL_ERROR;
    }
    const pde_slot = pdSlot.pdSlot.?;

    if ((pde_slot.ptr_get_page_size() == .pde_pt and pde_slot.pde_pt_ptr_get_present() != 0) or
        (pde_slot.ptr_get_page_size() == .pde_large and pde_slot.pde_large_ptr_get_present() != 0))
    {
        f.current_syscall_error.type = f.seL4_DeleteFirst;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    const paddr = hw.pptr_to_paddr(cap.page_table_cap_get_capPTBasePtr());
    const pde = makeUserPDEPageTable(paddr, attr);

    cap = cap.page_table_cap_set_capPTIsMapped(1);
    cap = cap.page_table_cap_set_capPTMappedASID(asid);
    cap = cap.page_table_cap_set_capPTMappedAddress(vaddr);

    thread.setThreadState(ks.NODE_STATE().ksCurThread, st.ThreadState_Restart);
    return performX86PageTableInvocationMap(cap, cte, pde, pde_slot, vspace);
}

pub fn decodeX86MMUInvocation(invLabel: t.word_t, length: t.word_t, cptr: t.word_t, cte: *cte_t, cap: cap_t, call: bool, buffer: ?[*]t.word_t) exception_t {
    switch (cap.get_capType()) {
        .frame_cap => return decodeX86FrameInvocation(invLabel, length, cte, cap, call, buffer),

        .page_table_cap => return decodeX86PageTableInvocation(invLabel, length, cte, cap, buffer),

        .asid_control_cap => {
            if (@as(invocation_label_t, @fromBackingInt(@intCast(invLabel))) != .X86ASIDControlMakePool) {
                f.current_syscall_error.type = f.seL4_IllegalOperation;
                return .EXCEPTION_SYSCALL_ERROR;
            }

            if (length < 2 or tcbo.current_extra_caps.excaprefs[0] == null or
                tcbo.current_extra_caps.excaprefs[1] == null)
            {
                f.current_syscall_error.type = f.seL4_TruncatedMessage;
                return .EXCEPTION_SYSCALL_ERROR;
            }

            const index = syscall.getSyscallArg(0, buffer);
            const depth = syscall.getSyscallArg(1, buffer);
            const parentSlot = tcbo.current_extra_caps.excaprefs[0].?;
            const untyped = parentSlot.cap;
            const root = tcbo.current_extra_caps.excaprefs[1].?.cap;

            // Find first free pool
            var i: t.word_t = 0;
            while (i < st.nASIDPools and sd.x86KSASIDTable[i] != null) : (i += 1) {}

            if (i == st.nASIDPools) {
                io.userError(@src(), "ASIDControlMakePool: No unallocated pools found.", .{});
                f.current_syscall_error.type = f.seL4_DeleteFirst;
                return .EXCEPTION_SYSCALL_ERROR;
            }

            const asid_base: asid_t = i << st.asidLowBits;

            if (untyped.get_capType() != .untyped_cap or
                untyped.untyped_cap_get_capBlockSize() != sel4.seL4_ASIDPoolBits or
                untyped.untyped_cap_get_capIsDevice() != 0)
            {
                f.current_syscall_error.type = f.seL4_InvalidCapability;
                f.current_syscall_error.invalidCapNumber = 1;
                return .EXCEPTION_SYSCALL_ERROR;
            }

            var status = cnode.ensureNoChildren(parentSlot);
            if (status != .EXCEPTION_NONE) return status;

            const frame = untyped.untyped_cap_get_capPtr();

            const lu_ret = cspace.lookupTargetSlot(root, index, depth);
            if (lu_ret.status != .EXCEPTION_NONE) return lu_ret.status;
            const destSlot = lu_ret.slot.?;

            status = cnode.ensureEmptySlot(destSlot);
            if (status != .EXCEPTION_NONE) return status;

            thread.setThreadState(ks.NODE_STATE().ksCurThread, st.ThreadState_Restart);
            return performASIDControlInvocation(frame, destSlot, parentSlot, asid_base);
        },

        .asid_pool_cap => {
            if (@as(invocation_label_t, @fromBackingInt(@intCast(invLabel))) != .X86ASIDPoolAssign) {
                f.current_syscall_error.type = f.seL4_IllegalOperation;
                return .EXCEPTION_SYSCALL_ERROR;
            }
            if (tcbo.current_extra_caps.excaprefs[0] == null) {
                f.current_syscall_error.type = f.seL4_TruncatedMessage;
                return .EXCEPTION_SYSCALL_ERROR;
            }

            const vspaceCapSlot = tcbo.current_extra_caps.excaprefs[0].?;
            const vspaceCap = vspaceCapSlot.cap;

            // Order matters: cap_get_capMappedASID fails on non-root caps.
            if (!isVTableRoot(vspaceCap) or st.cap_get_capMappedASID(vspaceCap) != st.asidInvalid) {
                io.userError(@src(), "X86ASIDPool: Invalid vspace root.", .{});
                f.current_syscall_error.type = f.seL4_InvalidCapability;
                f.current_syscall_error.invalidCapNumber = 1;
                return .EXCEPTION_SYSCALL_ERROR;
            }

            const pool = sd.x86KSASIDTable[st.ASID_HIGH(cap.asid_pool_cap_get_capASIDBase())] orelse {
                f.current_syscall_error.type = f.seL4_FailedLookup;
                f.current_syscall_error.failedLookupWasSource = false;
                f.current_lookup_fault = s.lookup_fault_t.invalid_root_new();
                return .EXCEPTION_SYSCALL_ERROR;
            };

            if (@intFromPtr(pool) != cap.asid_pool_cap_get_capASIDPool()) {
                f.current_syscall_error.type = f.seL4_InvalidCapability;
                f.current_syscall_error.invalidCapNumber = 0;
                return .EXCEPTION_SYSCALL_ERROR;
            }

            // Find first free ASID
            var asid: asid_t = cap.asid_pool_cap_get_capASIDBase();
            var i: t.word_t = 0;
            while (i < t.BIT(st.asidLowBits) and (asid + i == 0 or
                pool.array[i].get_type() != .asid_map_none)) : (i += 1)
            {}

            if (i == t.BIT(st.asidLowBits)) {
                f.current_syscall_error.type = f.seL4_DeleteFirst;
                return .EXCEPTION_SYSCALL_ERROR;
            }

            asid += i;

            thread.setThreadState(ks.NODE_STATE().ksCurThread, st.ThreadState_Restart);
            return performASIDPoolInvocation(asid, pool, vspaceCapSlot);
        },

        else => return decodeX86ModeMMUInvocation(invLabel, length, cptr, cte, cap, call, buffer),
    }
}

// ---- src/arch/x86/64/kernel/vspace.c ----

pub fn performASIDPoolInvocation(asid: asid_t, poolPtr: *st.asid_pool_t, vspaceCapSlot: *cte_t) exception_t {
    std.debug.assert(vspaceCapSlot.cap.get_capType() == .pml4_cap);
    vspaceCapSlot.cap.pml4_cap_ptr_set_capPML4MappedASID(asid);
    vspaceCapSlot.cap.pml4_cap_ptr_set_capPML4IsMapped(1);
    const asid_map = s.asid_map_t.asid_map_vspace_new(vspaceCapSlot.cap.pml4_cap_get_capPML4BasePtr());
    poolPtr.array[st.ASID_LOW(asid)] = asid_map;
    return .EXCEPTION_NONE;
}

pub fn isValidNativeRoot(cap: cap_t) bool {
    return isVTableRoot(cap) and cap.pml4_cap_get_capPML4IsMapped() != 0;
}

fn makeUserPML4E(paddr: t.paddr_t, vm_attr: s.vm_attributes_t) s.pml4e_t {
    return s.pml4e_t.new(
        0,
        paddr,
        0,
        vm_attr.get_x86PCDBit(),
        vm_attr.get_x86PWTBit(),
        1,
        1,
        1,
    );
}

fn makeUserPML4EInvalid() s.pml4e_t {
    return s.pml4e_t.new(
        0, // xd
        0, // pdpt_base_addr
        0, // accessed
        0, // cache_disabled
        0, // write through
        0, // super user
        0, // read_write
        0, // present
    );
}

fn makeUserPDPTEHugePage(paddr: t.paddr_t, vm_attr: s.vm_attributes_t, vm_rights: vm_rights_t) s.pdpte_t {
    return s.pdpte_t.pdpte_1g_new(
        0, // xd
        paddr, // physical address
        0, // PAT
        0, // global
        0, // dirty
        0, // accessed
        vm_attr.get_x86PCDBit(), // cache disabled
        vm_attr.get_x86PWTBit(), // write through
        SuperUserFromVMRights(vm_rights), // super user
        WritableFromVMRights(vm_rights), // read write
        1, // present
    );
}

fn makeUserPDPTEPageDirectory(paddr: t.paddr_t, vm_attr: s.vm_attributes_t) s.pdpte_t {
    return s.pdpte_t.pdpte_pd_new(
        0, // xd
        paddr, // paddr
        0, // accessed
        vm_attr.get_x86PCDBit(), // cache disabled
        vm_attr.get_x86PWTBit(), // write through
        1, // super user
        1, // read write
        1, // present
    );
}

fn makeUserPDPTEInvalid() s.pdpte_t {
    return s.pdpte_t.pdpte_pd_new(0, 0, 0, 0, 0, 0, 0, 0);
}

pub fn makeUserPDELargePage(paddr: t.paddr_t, vm_attr: s.vm_attributes_t, vm_rights: vm_rights_t) s.pde_t {
    return s.pde_t.pde_large_new(
        0, // xd
        paddr, // page_base_address
        vm_attr.get_x86PATBit(), // pat
        0, // global
        0, // dirty
        0, // accessed
        vm_attr.get_x86PCDBit(), // cache_disabled
        vm_attr.get_x86PWTBit(), // write_through
        SuperUserFromVMRights(vm_rights), // super_user
        WritableFromVMRights(vm_rights), // read_write
        1, // present
    );
}

pub fn makeUserPDEPageTable(paddr: t.paddr_t, vm_attr: s.vm_attributes_t) s.pde_t {
    return s.pde_t.pde_pt_new(
        0, // xd
        paddr, // pt_base_address
        0, // accessed
        vm_attr.get_x86PCDBit(), // cache_disabled
        vm_attr.get_x86PWTBit(), // write_through
        1, // super_user
        1, // read_write
        1, // present
    );
}

/// An invalid (not present) PDE, built as a page-table entry.
pub fn makeUserPDEInvalid() s.pde_t {
    return s.pde_t.pde_pt_new(0, 0, 0, 0, 0, 0, 0, 0);
}

pub fn makeUserPTE(paddr: t.paddr_t, vm_attr: s.vm_attributes_t, vm_rights: vm_rights_t) s.pte_t {
    return s.pte_t.new(
        0, // xd
        paddr, // page_base_address
        0, // global
        vm_attr.get_x86PATBit(), // pat
        0, // dirty
        0, // accessed
        vm_attr.get_x86PCDBit(), // cache_disabled
        vm_attr.get_x86PWTBit(), // write_through
        SuperUserFromVMRights(vm_rights), // super_user
        WritableFromVMRights(vm_rights), // read_write
        1, // present
    );
}

pub fn makeUserPTEInvalid() s.pte_t {
    return s.pte_t.new(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0);
}

pub fn lookupPML4Slot(pml4: *vspace_root_t, vptr: t.vptr_t) *s.pml4e_t {
    return &pml4[t.GET_PML4_INDEX(vptr)];
}

pub fn lookupPDPTSlot(pml4: *vspace_root_t, vptr: t.vptr_t) lookupPDPTSlot_ret_t {
    const pml4Slot = lookupPML4Slot(pml4, vptr);
    if (pml4Slot.ptr_get_present() == 0) {
        f.current_lookup_fault = s.lookup_fault_t.missing_capability_new(t.PML4_INDEX_OFFSET);
        return .{ .status = .EXCEPTION_LOOKUP_FAULT, .pdptSlot = null };
    } else {
        const pdpt = tableAt(s.pdpte_t, hw.paddr_to_pptr(pml4Slot.ptr_get_pdpt_base_address()));
        return .{ .status = .EXCEPTION_NONE, .pdptSlot = &pdpt[t.GET_PDPT_INDEX(vptr)] };
    }
}

pub fn lookupPDSlot(pml4: *vspace_root_t, vptr: t.vptr_t) lookupPDSlot_ret_t {
    const pdptSlot = lookupPDPTSlot(pml4, vptr);
    if (pdptSlot.status != .EXCEPTION_NONE) {
        return .{ .status = pdptSlot.status, .pdSlot = null };
    }
    const pdpte = pdptSlot.pdptSlot.?;
    if (pdpte.ptr_get_page_size() != .pdpte_pd or pdpte.pdpte_pd_ptr_get_present() == 0) {
        f.current_lookup_fault = s.lookup_fault_t.missing_capability_new(t.PDPT_INDEX_OFFSET);
        return .{ .status = .EXCEPTION_LOOKUP_FAULT, .pdSlot = null };
    } else {
        const pd = tableAt(s.pde_t, hw.paddr_to_pptr(pdpte.pdpte_pd_ptr_get_pd_base_address()));
        return .{ .status = .EXCEPTION_NONE, .pdSlot = &pd[t.GET_PD_INDEX(vptr)] };
    }
}

fn flushPD(vspace: *vspace_root_t, vptr: t.word_t, pd: *[512]s.pde_t, asid: asid_t) void {
    _ = vptr;
    _ = pd;
    // Clearing the entire PCID vs flushing the virtual addresses one by one
    // using invlpg: choose the easy way, invalidate the PCID.
    invalidateASID(vspace, asid, tlbMask(vspace));
}

fn flushPDPT(vspace: *vspace_root_t, vptr: t.word_t, pdpt: *[512]s.pdpte_t, asid: asid_t) void {
    _ = vptr;
    _ = pdpt;
    invalidateASID(vspace, asid, tlbMask(vspace));
}

pub fn hwASIDInvalidate(asid: asid_t, vspace: *vspace_root_t) void {
    invalidateASID(vspace, asid, tlbMask(vspace));
}

pub fn unmapPageDirectory(asid: asid_t, vaddr: t.vptr_t, pd: *[512]s.pde_t) void {
    const find_ret = findVSpaceForASID(asid);
    if (find_ret.status != .EXCEPTION_NONE) return;
    const vroot = find_ret.vspace_root.?;

    const lu_ret = lookupPDPTSlot(vroot, vaddr);
    if (lu_ret.status != .EXCEPTION_NONE) return;
    const pdptSlot = lu_ret.pdptSlot.?;

    // check if the PDPT has the PD
    if (!(pdptSlot.ptr_get_page_size() == .pdpte_pd and
        pdptSlot.pdpte_pd_ptr_get_present() != 0 and
        pdptSlot.pdpte_pd_ptr_get_pd_base_address() == hw.pptr_to_paddr(@intFromPtr(pd)))) return;

    // zeL4: upstream flushes first, so a thread running on another core can
    // load the old translation again before the entry is cleared.
    pdptSlot.* = makeUserPDPTEInvalid();

    flushPD(vroot, vaddr, pd, asid);

    invalidatePageStructureCacheASID(hw.pptr_to_paddr(@intFromPtr(vroot)), asid, tlbMask(vroot));
}

fn performX64PageDirectoryInvocationUnmap(cap: cap_t, ctSlot: *cte_t) exception_t {
    if (cap.page_directory_cap_get_capPDIsMapped() != 0) {
        const pd = tableAt(s.pde_t, cap.page_directory_cap_get_capPDBasePtr());
        unmapPageDirectory(
            cap.page_directory_cap_get_capPDMappedASID(),
            cap.page_directory_cap_get_capPDMappedAddress(),
            pd,
        );
        kboot.clearMemory(@intFromPtr(pd), objecttype.cap_get_capSizeBits(cap));
    }
    ctSlot.cap.page_directory_cap_ptr_set_capPDIsMapped(0);
    return .EXCEPTION_NONE;
}

fn performX64PageDirectoryInvocationMap(cap: cap_t, ctSlot: *cte_t, pdpte: s.pdpte_t, pdptSlot: *s.pdpte_t, vspace: *vspace_root_t) exception_t {
    ctSlot.cap = cap;
    pdptSlot.* = pdpte;
    invalidatePageStructureCacheASID(hw.pptr_to_paddr(@intFromPtr(vspace)), cap.page_directory_cap_get_capPDMappedASID(), tlbMask(vspace));
    return .EXCEPTION_NONE;
}

fn decodeX64PageDirectoryInvocation(invLabel: t.word_t, length: t.word_t, cte: *cte_t, cap_in: cap_t, buffer: ?[*]t.word_t) exception_t {
    var cap = cap_in;
    const label: invocation_label_t = @fromBackingInt(@intCast(invLabel));

    if (label == .X86PageDirectoryUnmap) {
        if (!cnode.isFinalCapability(cte)) {
            f.current_syscall_error.type = f.seL4_RevokeFirst;
            io.userError(@src(), "X86PageDirectory: Cannot unmap if more than one cap exist.", .{});
            return .EXCEPTION_SYSCALL_ERROR;
        }
        thread.setThreadState(ks.NODE_STATE().ksCurThread, st.ThreadState_Restart);
        return performX64PageDirectoryInvocationUnmap(cap, cte);
    }

    if (label != .X86PageDirectoryMap) {
        io.userError(@src(), "X64Directory: Illegal operation.", .{});
        f.current_syscall_error.type = f.seL4_IllegalOperation;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    if (length < 2 or tcbo.current_extra_caps.excaprefs[0] == null) {
        io.userError(@src(), "X64PageDirectory: Truncated message.", .{});
        f.current_syscall_error.type = f.seL4_TruncatedMessage;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    if (cap.page_directory_cap_get_capPDIsMapped() != 0) {
        io.userError(@src(), "X64PageDirectory: PD is already mapped to a PML4.", .{});
        f.current_syscall_error.type = f.seL4_InvalidCapability;
        f.current_syscall_error.invalidCapNumber = 0;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    const vaddr = syscall.getSyscallArg(0, buffer) & ~t.MASK(t.PDPT_INDEX_OFFSET);
    const vm_attr = st.vmAttributesFromWord(syscall.getSyscallArg(1, buffer));
    const vspaceCap = tcbo.current_extra_caps.excaprefs[0].?.cap;

    if (!isValidNativeRoot(vspaceCap)) {
        f.current_syscall_error.type = f.seL4_InvalidCapability;
        f.current_syscall_error.invalidCapNumber = 1;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    const vspace: *vspace_root_t = @ptrFromInt(st.pptr_of_cap(vspaceCap));
    const asid = st.cap_get_capMappedASID(vspaceCap);

    if (hw.USER_TOP < vaddr) {
        io.userError(@src(), "X64PageDirectory: Mapping address too high.", .{});
        f.current_syscall_error.type = f.seL4_InvalidArgument;
        f.current_syscall_error.invalidArgumentNumber = 0;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    const find_ret = findVSpaceForASID(asid);
    if (find_ret.status != .EXCEPTION_NONE) {
        f.current_syscall_error.type = f.seL4_FailedLookup;
        f.current_syscall_error.failedLookupWasSource = false;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    if (find_ret.vspace_root != vspace) {
        f.current_syscall_error.type = f.seL4_InvalidCapability;
        f.current_syscall_error.invalidCapNumber = 1;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    const pdptSlot = lookupPDPTSlot(vspace, vaddr);
    if (pdptSlot.status != .EXCEPTION_NONE) {
        f.current_syscall_error.type = f.seL4_FailedLookup;
        f.current_syscall_error.failedLookupWasSource = false;
        return .EXCEPTION_SYSCALL_ERROR;
    }
    const slot = pdptSlot.pdptSlot.?;

    if ((slot.ptr_get_page_size() == .pdpte_pd and slot.pdpte_pd_ptr_get_present() != 0) or
        (slot.ptr_get_page_size() == .pdpte_1g and slot.pdpte_1g_ptr_get_present() != 0))
    {
        f.current_syscall_error.type = f.seL4_DeleteFirst;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    const paddr = hw.pptr_to_paddr(cap.page_directory_cap_get_capPDBasePtr());
    const pdpte = makeUserPDPTEPageDirectory(paddr, vm_attr);

    cap = cap.page_directory_cap_set_capPDIsMapped(1);
    cap = cap.page_directory_cap_set_capPDMappedASID(asid);
    cap = cap.page_directory_cap_set_capPDMappedAddress(vaddr);

    thread.setThreadState(ks.NODE_STATE().ksCurThread, st.ThreadState_Restart);
    return performX64PageDirectoryInvocationMap(cap, cte, pdpte, slot, vspace);
}

/// Static upstream, but Mode_finaliseCap calls it.
pub fn unmapPDPT(asid: asid_t, vaddr: t.vptr_t, pdpt: *[512]s.pdpte_t) void {
    const find_ret = findVSpaceForASID(asid);
    if (find_ret.status != .EXCEPTION_NONE) return;
    const vroot = find_ret.vspace_root.?;

    const pml4Slot = lookupPML4Slot(vroot, vaddr);

    // check if the PML4 has the PDPT
    if (!(pml4Slot.ptr_get_present() != 0 and
        pml4Slot.ptr_get_pdpt_base_address() == hw.pptr_to_paddr(@intFromPtr(pdpt)))) return;

    // zeL4: upstream flushes first, so a thread running on another core can
    // load the old translation again before the entry is cleared.
    pml4Slot.* = makeUserPML4EInvalid();

    flushPDPT(vroot, vaddr, pdpt, asid);
}

fn performX64PDPTInvocationUnmap(cap: cap_t, ctSlot: *cte_t) exception_t {
    if (cap.pdpt_cap_get_capPDPTIsMapped() != 0) {
        const pdpt = tableAt(s.pdpte_t, cap.pdpt_cap_get_capPDPTBasePtr());
        unmapPDPT(cap.pdpt_cap_get_capPDPTMappedASID(), cap.pdpt_cap_get_capPDPTMappedAddress(), pdpt);
        kboot.clearMemory(@intFromPtr(pdpt), objecttype.cap_get_capSizeBits(cap));
    }
    ctSlot.cap.pdpt_cap_ptr_set_capPDPTIsMapped(0);
    return .EXCEPTION_NONE;
}

fn performX64PDPTInvocationMap(cap: cap_t, ctSlot: *cte_t, pml4e: s.pml4e_t, pml4Slot: *s.pml4e_t, vspace: *vspace_root_t) exception_t {
    ctSlot.cap = cap;
    pml4Slot.* = pml4e;
    invalidatePageStructureCacheASID(hw.pptr_to_paddr(@intFromPtr(vspace)), cap.pdpt_cap_get_capPDPTMappedASID(), tlbMask(vspace));
    return .EXCEPTION_NONE;
}

fn decodeX64PDPTInvocation(invLabel: t.word_t, length: t.word_t, cte: *cte_t, cap_in: cap_t, buffer: ?[*]t.word_t) exception_t {
    var cap = cap_in;
    const label: invocation_label_t = @fromBackingInt(@intCast(invLabel));

    if (label == .X86PDPTUnmap) {
        if (!cnode.isFinalCapability(cte)) {
            f.current_syscall_error.type = f.seL4_RevokeFirst;
            io.userError(@src(), "X86PDPT: Cannot unmap if more than one cap exist.", .{});
            return .EXCEPTION_SYSCALL_ERROR;
        }
        thread.setThreadState(ks.NODE_STATE().ksCurThread, st.ThreadState_Restart);
        return performX64PDPTInvocationUnmap(cap, cte);
    }

    if (label != .X86PDPTMap) {
        io.userError(@src(), "X86PDPT: Illegal operation.", .{});
        f.current_syscall_error.type = f.seL4_IllegalOperation;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    if (length < 2 or tcbo.current_extra_caps.excaprefs[0] == null) {
        io.userError(@src(), "X64PDPT: Truncated message.", .{});
        f.current_syscall_error.type = f.seL4_TruncatedMessage;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    if (cap.pdpt_cap_get_capPDPTIsMapped() != 0) {
        io.userError(@src(), "X64PDPT: PDPT is already mapped to a PML4.", .{});
        f.current_syscall_error.type = f.seL4_InvalidCapability;
        f.current_syscall_error.invalidCapNumber = 0;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    const vaddr = syscall.getSyscallArg(0, buffer) & ~t.MASK(t.PML4_INDEX_OFFSET);
    const attr = st.vmAttributesFromWord(syscall.getSyscallArg(1, buffer));
    const vspaceCap = tcbo.current_extra_caps.excaprefs[0].?.cap;

    if (!isValidNativeRoot(vspaceCap)) {
        f.current_syscall_error.type = f.seL4_InvalidCapability;
        f.current_syscall_error.invalidCapNumber = 1;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    const vspace: *vspace_root_t = @ptrFromInt(st.pptr_of_cap(vspaceCap));
    const asid = st.cap_get_capMappedASID(vspaceCap);

    if (hw.USER_TOP < vaddr) {
        io.userError(@src(), "X64PDPT: Mapping address too high.", .{});
        f.current_syscall_error.type = f.seL4_InvalidArgument;
        f.current_syscall_error.invalidArgumentNumber = 0;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    const find_ret = findVSpaceForASID(asid);
    if (find_ret.status != .EXCEPTION_NONE) {
        f.current_syscall_error.type = f.seL4_FailedLookup;
        f.current_syscall_error.failedLookupWasSource = false;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    if (find_ret.vspace_root != vspace) {
        f.current_syscall_error.type = f.seL4_InvalidCapability;
        f.current_syscall_error.invalidCapNumber = 1;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    const pml4Slot = lookupPML4Slot(vspace, vaddr);

    if (pml4Slot.ptr_get_present() != 0) {
        f.current_syscall_error.type = f.seL4_DeleteFirst;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    const paddr = hw.pptr_to_paddr(cap.pdpt_cap_get_capPDPTBasePtr());
    const pml4e = makeUserPML4E(paddr, attr);

    cap = cap.pdpt_cap_set_capPDPTIsMapped(1);
    cap = cap.pdpt_cap_set_capPDPTMappedASID(asid);
    cap = cap.pdpt_cap_set_capPDPTMappedAddress(vaddr);

    thread.setThreadState(ks.NODE_STATE().ksCurThread, st.ThreadState_Restart);
    return performX64PDPTInvocationMap(cap, cte, pml4e, pml4Slot, vspace);
}

pub fn decodeX86ModeMMUInvocation(invLabel: t.word_t, length: t.word_t, cptr: t.word_t, cte: *cte_t, cap: cap_t, call: bool, buffer: ?[*]t.word_t) exception_t {
    _ = cptr;
    _ = call;
    switch (cap.get_capType()) {
        .pml4_cap => {
            f.current_syscall_error.type = f.seL4_IllegalOperation;
            return .EXCEPTION_SYSCALL_ERROR;
        },
        .pdpt_cap => return decodeX64PDPTInvocation(invLabel, length, cte, cap, buffer),
        .page_directory_cap => return decodeX64PageDirectoryInvocation(invLabel, length, cte, cap, buffer),
        else => @panic("Invalid arch cap type"),
    }
}

pub fn modeUnmapPage(page_size: t.word_t, vroot: *vspace_root_t, vaddr: t.vptr_t, pptr: t.pptr_t) bool {
    if (config.huge_page and page_size == st.X64_HugePage) {
        const pdpt_ret = lookupPDPTSlot(vroot, vaddr);
        if (pdpt_ret.status != .EXCEPTION_NONE) return false;
        const pdpte = pdpt_ret.pdptSlot.?;

        if (!(pdpte.ptr_get_page_size() == .pdpte_1g and
            pdpte.pdpte_1g_ptr_get_present() != 0 and
            pdpte.pdpte_1g_ptr_get_page_base_address() == hw.pptr_to_paddr(pptr))) return false;

        pdpte.* = makeUserPDPTEInvalid();
        return true;
    }
    @panic("Invalid page type");
}

fn updatePDPTE(asid: asid_t, pdpte: s.pdpte_t, pdptSlot: *s.pdpte_t, vspace: *vspace_root_t) exception_t {
    pdptSlot.* = pdpte;
    invalidatePageStructureCacheASID(hw.pptr_to_paddr(@intFromPtr(vspace)), asid, tlbMask(vspace));
    return .EXCEPTION_NONE;
}

fn performX64ModeMap(cap: cap_t, ctSlot: *cte_t, pdpte: s.pdpte_t, pdptSlot: *s.pdpte_t, vspace: *vspace_root_t) exception_t {
    ctSlot.cap = cap;
    return updatePDPTE(cap.frame_cap_get_capFMappedASID(), pdpte, pdptSlot, vspace);
}

const create_mapping_pdpte_return_t = struct {
    status: exception_t,
    pdpte: s.pdpte_t = undefined,
    pdptSlot: ?*s.pdpte_t = null,
};

fn createSafeMappingEntries_PDPTE(base: t.paddr_t, vaddr: t.word_t, vmRights: vm_rights_t, attr: s.vm_attributes_t, vspace: *vspace_root_t) create_mapping_pdpte_return_t {
    const lu_ret = lookupPDPTSlot(vspace, vaddr);
    if (lu_ret.status != .EXCEPTION_NONE) {
        f.current_syscall_error.type = f.seL4_FailedLookup;
        f.current_syscall_error.failedLookupWasSource = false;
        // current_lookup_fault will have been set by lookupPDPTSlot
        return .{ .status = .EXCEPTION_SYSCALL_ERROR };
    }
    const pdptSlot = lu_ret.pdptSlot.?;

    // check for existing page directory
    if (pdptSlot.ptr_get_page_size() == .pdpte_pd and pdptSlot.pdpte_pd_ptr_get_present() != 0) {
        f.current_syscall_error.type = f.seL4_DeleteFirst;
        return .{ .status = .EXCEPTION_SYSCALL_ERROR, .pdptSlot = pdptSlot };
    }

    return .{
        .status = .EXCEPTION_NONE,
        .pdpte = makeUserPDPTEHugePage(base, attr, vmRights),
        .pdptSlot = pdptSlot,
    };
}

pub fn decodeX86ModeMapPage(invLabel: t.word_t, page_size: t.word_t, cte: *cte_t, cap: cap_t, vroot: *vspace_root_t, vaddr: t.vptr_t, paddr: t.paddr_t, vm_rights: vm_rights_t, vm_attr: s.vm_attributes_t) exception_t {
    if (config.huge_page and page_size == st.X64_HugePage) {
        const map_ret = createSafeMappingEntries_PDPTE(paddr, vaddr, vm_rights, vm_attr, vroot);
        if (map_ret.status != .EXCEPTION_NONE) return map_ret.status;

        thread.setThreadState(ks.NODE_STATE().ksCurThread, st.ThreadState_Restart);

        switch (@as(invocation_label_t, @fromBackingInt(@intCast(invLabel)))) {
            .X86PageMap => return performX64ModeMap(cap, cte, map_ret.pdpte, map_ret.pdptSlot.?, vroot),
            else => {
                f.current_syscall_error.type = f.seL4_IllegalOperation;
                return .EXCEPTION_SYSCALL_ERROR;
            },
        }
    }
    @panic("Invalid Page type");
}

const readWordFromVSpace_ret_t = struct {
    status: exception_t,
    value: t.word_t = 0,
};

fn readWordFromVSpace(vspace: *vspace_root_t, vaddr: t.word_t) readWordFromVSpace_ret_t {
    var paddr: t.paddr_t = undefined;
    var offset: t.word_t = undefined;

    const pdptSlot = lookupPDPTSlot(vspace, vaddr);
    if (pdptSlot.status == .EXCEPTION_NONE and
        pdptSlot.pdptSlot.?.ptr_get_page_size() == .pdpte_1g and
        pdptSlot.pdptSlot.?.pdpte_1g_ptr_get_present() != 0)
    {
        paddr = pdptSlot.pdptSlot.?.pdpte_1g_ptr_get_page_base_address();
        offset = vaddr & t.MASK(sel4.seL4_HugePageBits);
    } else {
        const pdSlot = lookupPDSlot(vspace, vaddr);
        if (pdSlot.status == .EXCEPTION_NONE and
            pdSlot.pdSlot.?.ptr_get_page_size() == .pde_large and
            pdSlot.pdSlot.?.pde_large_ptr_get_present() != 0)
        {
            paddr = pdSlot.pdSlot.?.pde_large_ptr_get_page_base_address();
            offset = vaddr & t.MASK(sel4.seL4_LargePageBits);
        } else {
            const ptSlot = lookupPTSlot(vspace, vaddr);
            if (ptSlot.status == .EXCEPTION_NONE and ptSlot.ptSlot.?.ptr_get_present() != 0) {
                paddr = ptSlot.ptSlot.?.ptr_get_page_base_address();
                offset = vaddr & t.MASK(sel4.seL4_PageBits);
            } else {
                return .{ .status = .EXCEPTION_LOOKUP_FAULT };
            }
        }
    }

    const kernel_vaddr = hw.paddr_to_pptr(paddr);
    const value: *const t.word_t = @ptrFromInt(kernel_vaddr +% offset);
    return .{ .status = .EXCEPTION_NONE, .value = value.* };
}

pub fn Arch_userStackTrace(tptr: *tcb_t) void {
    if (!config.printing) return;
    const threadRoot = st.TCB_PTR_CTE_PTR(tptr, st.tcbVTable).cap;

    // lookup the PD
    if (threadRoot.get_capType() != .pml4_cap) {
        io.printf("Invalid vspace\n", .{});
        return;
    }

    const vspace_root: *vspace_root_t = @ptrFromInt(st.pptr_of_cap(threadRoot));

    const sp = sd.getRegister(tptr, sd.RSP);
    // check for alignment so we don't have to worry about accessing
    // words that might be on two different pages
    if (!t.IS_ALIGNED(sp, sel4.seL4_WordSizeBits)) {
        io.printf("RSP not aligned\n", .{});
        return;
    }

    var i: t.word_t = 0;
    while (i < USER_STACK_TRACE_LENGTH) : (i += 1) {
        const address = sp +% i * @sizeOf(t.word_t);
        const result = readWordFromVSpace(vspace_root, address);
        if (result.status == .EXCEPTION_NONE) {
            io.printf("0x{x}: 0x{x}\n", .{ address, result.value });
        } else {
            io.printf("0x{x}: INVALID\n", .{address});
        }
    }
}

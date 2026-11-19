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
    // Without SMP there is no TLB bitmap, so TLBBITMAP_PPTR is PPTR_BASE.
    var i = t.GET_PML4_INDEX(hw.PPTR_BASE);
    while (i < t.BIT(t.PML4_INDEX_BITS)) : (i += 1) {
        new_vspace[i] = sd.x64KSKernelPML4[i];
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
    return sd.x64KSCurrentCR3;
}

pub fn setCurrentUserCR3(cr3: s.cr3_t) void {
    setCurrentCR3(cr3, 1);
}

pub fn setCurrentUserVSpaceRoot(addr: t.paddr_t, pcid: t.word_t) void {
    setCurrentVSpaceRoot(addr, pcid);
}

/// Switch to `tcb`'s address space, or to the kernel's if it has no valid one.
pub fn setVMRoot(tcb: *st.tcb_t) void {
    const threadRoot = st.TCB_PTR_CTE_PTR(tcb, st.tcbVTable).cap;
    if (threadRoot.get_capType() != .pml4_cap or threadRoot.pml4_cap_get_capPML4IsMapped() == 0) {
        setCurrentUserVSpaceRoot(hw.kpptr_to_paddr(&sd.x64KSKernelPML4), 0);
        return;
    }
    const pml4: *[512]s.pml4e_t = @ptrFromInt(threadRoot.pml4_cap_get_capPML4BasePtr());
    const asid = threadRoot.pml4_cap_get_capPML4MappedASID();
    const find_ret = findVSpaceForASID(asid);
    if (find_ret.status != .EXCEPTION_NONE or find_ret.vspace_root != pml4) {
        setCurrentUserVSpaceRoot(hw.kpptr_to_paddr(&sd.x64KSKernelPML4), 0);
        return;
    }
    const cr3 = makeCR3(hw.pptr_to_paddr(@intFromPtr(pml4)), asid);
    if (getCurrentUserCR3().words[0] != cr3.words[0]) {
        setCurrentUserCR3(cr3);
    }
}

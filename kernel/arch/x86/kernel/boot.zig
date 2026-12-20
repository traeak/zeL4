// SPDX-License-Identifier: GPL-2.0-only
//
// Ported from seL4 src/arch/x86/kernel/boot.c and
// src/arch/x86/machine/hardware.c (init_ibrs):
//   Copyright 2014, General Dynamics C4 Systems
//
// Not ported, failing at compile time: MCS.

const std = @import("std");
const config = @import("config");
const s = @import("structures");
const t = @import("../../../types.zig");
const hw = @import("../../../plat/pc99/hardware.zig");
const tsc = @import("../../../plat/pc99/tsc.zig");
const acpi = @import("../../../plat/pc99/acpi.zig");
const sel4 = @import("../../../api/sel4.zig");
const st = @import("../../../object/structures.zig");
const interrupt = @import("../../../object/interrupt.zig");
const ks = @import("../../../model/statedata.zig");
const sd = @import("../model/statedata.zig");
const kboot = @import("../../../kernel/boot.zig");
const afpu = fpu;
const io = @import("../../../machine/io.zig");
const m = @import("../machine.zig");
const vspace = @import("vspace.zig");
const apic = @import("apic.zig");
const vtd = @import("../../../plat/pc99/intel-vtd.zig");
const amdvi = @import("../../../plat/pc99/amd-vi.zig");
const iospace = @import("../object/iospace.zig");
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

// ---- the root task's environment ----

fn init_irqs(root_cnode_cap: st.cap_t) void {
    var i: usize = 0;
    while (i <= hw.maxIRQ) : (i += 1) {
        if (i == hw.irq_timer) {
            interrupt.setIRQState(st.IRQTimer, i);
        } else if (config.enable_smp_support and (i == hw.irq_remote_call_ipi or i == hw.irq_reschedule_ipi)) {
            interrupt.setIRQState(st.IRQIPI, i);
        } else if (config.iommu and i == hw.irq_iommu) {
            interrupt.setIRQState(st.IRQReserved, i);
        } else if (i == 2 and !config.irq_ioapic) {
            // cascaded legacy PIC
            interrupt.setIRQState(st.IRQReserved, i);
        } else if (hw.irq_isa_min <= i and i <= hw.irq_isa_max) {
            // Inactive with CONFIG_IRQ_PIC; only the IOAPIC is ported.
            interrupt.setIRQState(st.IRQReserved, i);
        } else if (hw.irq_user_min <= i and i <= hw.irq_user_max) {
            interrupt.setIRQState(if (config.irq_ioapic) st.IRQInactive else st.IRQReserved, i);
        } else {
            interrupt.setIRQState(st.IRQReserved, i);
        }
    }
    interrupt.Arch_irqStateInit();
    // provide the IRQ control cap
    kboot.write_slot(st.SLOT_PTR(st.pptr_of_cap(root_cnode_cap), sel4.seL4_CapIRQControl), st.cap_t.irq_control_cap_new());
}

const MAX_RESERVED = 1;
var reserved: [MAX_RESERVED]t.region_t = undefined;

fn arch_init_freemem(ui_p_reg_in: t.p_region_t, it_v_reg: t.v_region_t, mem_p_regs: []const t.p_region_t, extra_bi_size_bits: t.word_t) bool {
    // Extend the reserved region down to the base of the kernel image
    // (KERNEL_ELF_PADDR_BASE, the lowest physical load address).
    var ui_p_reg = ui_p_reg_in;
    ui_p_reg.start = hw.KERNEL_ELF_PADDR_BASE;
    reserved[0] = kboot.paddr_to_pptr_reg(ui_p_reg);
    return kboot.init_freemem(mem_p_regs, &reserved, it_v_reg, extra_bi_size_bits);
}

/// Boot-time information passed to the root task in the extra bootinfo.
pub const ui_info_t = struct {
    /// Region where the userland image lies.
    p_reg: t.p_region_t = .{ .start = 0, .end = 0 },
    /// UI virtual address + pv_offset = UI physical address.
    pv_offset: t.sword_t = 0,
    /// Entry point (virtual address) of the userland image.
    v_entry: t.vptr_t = 0,
};

/// Initialise this node's kernel state (not the CPU): the root task's
/// CNode, address space, bootinfo, initial thread and untypeds.
pub fn init_sys_state(
    cpu_id: t.cpu_id_t,
    mem_p_regs: []const t.p_region_t,
    ui_info: ui_info_t,
    num_drhu: u32,
    rmrr_list: *const acpi.acpi_rmrr_list_t,
    acpi_rsdp: ?*const acpi.acpi_rsdp_t,
    vbe_mode: i32,
    mb_mmap: *sel4.seL4_X86_BootInfo_mmap_t,
    fb_info: ?*const sel4.seL4_X86_BootInfo_fb_t,
) bool {
    var extra_bi_size: t.word_t = 0;
    var extra_bi_offset: t.word_t = 0;

    // convert from physical addresses to kernel pptrs
    const ui_reg = kboot.paddr_to_pptr_reg(ui_info.p_reg);

    // convert from physical addresses to userland vptrs
    const pv: t.word_t = @bitCast(ui_info.pv_offset);
    const ui_v_reg: t.v_region_t = .{ .start = ui_info.p_reg.start -% pv, .end = ui_info.p_reg.end -% pv };

    const ipcbuf_vptr = ui_v_reg.end;
    const bi_frame_vptr = ipcbuf_vptr + t.BIT(t.PAGE_BITS);
    const extra_bi_frame_vptr = bi_frame_vptr + t.BIT(sel4.seL4_BootInfoFrameBits);

    if (vbe_mode != -1) @panic("VBE bootinfo is not supported yet");
    if (acpi_rsdp) |r| extra_bi_size += @sizeOf(sel4.seL4_BootInfoHeader) + @sizeOf(@TypeOf(r.*));
    if (fb_info) |fb| {
        if (fb.addr != 0) extra_bi_size += @sizeOf(sel4.seL4_BootInfoHeader) + @sizeOf(@TypeOf(fb.*));
    }
    const mb_mmap_size = @sizeOf(sel4.seL4_X86_BootInfo_mmap_t);
    extra_bi_size += mb_mmap_size;
    // room for tsc frequency
    extra_bi_size += @sizeOf(sel4.seL4_BootInfoHeader) + 4;
    const extra_bi_size_bits = kboot.calculate_extra_bi_size_bits(extra_bi_size);

    // The region of the initial thread is the user image + ipcbuf and boot info.
    const it_v_reg: t.v_region_t = .{
        .start = ui_v_reg.start,
        .end = t.ROUND_UP(extra_bi_frame_vptr + (if (0 < extra_bi_size_bits) t.BIT(extra_bi_size_bits) else 0), t.PAGE_BITS),
    };

    if (config.iommu) {
        // calculate the number of io pts before initialising memory
        if (sd.x86KSamdVi) {
            if (!amdvi.amdvi_init_num_iopts(num_drhu)) return false;
        } else if (!vtd.vtd_init_num_iopts(num_drhu)) return false;
    }

    if (!arch_init_freemem(ui_info.p_reg, it_v_reg, mem_p_regs, extra_bi_size_bits)) {
        io.printf("ERROR: free memory management initialization failed\n", .{});
        return false;
    }

    // create the root cnode
    const root_cnode_cap = kboot.create_root_cnode();

    // create the IO port cap
    kboot.write_slot(st.SLOT_PTR(st.pptr_of_cap(root_cnode_cap), sel4.seL4_CapIOPortControl), st.cap_t.io_port_control_cap_new());

    // create the cap for managing thread domains
    kboot.create_domain_cap(root_cnode_cap);

    // initialise the IRQ states and provide the IRQ control cap
    init_irqs(root_cnode_cap);

    const tsc_freq = tsc.tsc_init();

    // populate the bootinfo frame
    kboot.populate_bi_frame(0, ks.ksNumCPUs, ipcbuf_vptr, extra_bi_size);
    const extra_bi_region: t.region_t = .{
        .start = kboot.rootserver.extra_bi,
        .end = kboot.rootserver.extra_bi + (if (0 < extra_bi_size_bits) t.BIT(extra_bi_size_bits) else 0),
    };
    const extra: [*]u8 = @ptrFromInt(kboot.rootserver.extra_bi);

    // populate acpi rsdp block
    if (acpi_rsdp) |r| {
        const header: sel4.seL4_BootInfoHeader = .{
            .id = sel4.SEL4_BOOTINFO_HEADER_X86_ACPI_RSDP,
            .len = @sizeOf(sel4.seL4_BootInfoHeader) + @sizeOf(@TypeOf(r.*)),
        };
        @memcpy(extra[extra_bi_offset..][0..@sizeOf(sel4.seL4_BootInfoHeader)], std.mem.asBytes(&header));
        extra_bi_offset += @sizeOf(sel4.seL4_BootInfoHeader);
        @memcpy(extra[extra_bi_offset..][0..@sizeOf(@TypeOf(r.*))], std.mem.asBytes(r));
        extra_bi_offset += @sizeOf(@TypeOf(r.*));
    }

    // populate framebuffer information block
    if (fb_info) |fb| {
        if (fb.addr != 0) {
            const header: sel4.seL4_BootInfoHeader = .{
                .id = sel4.SEL4_BOOTINFO_HEADER_X86_FRAMEBUFFER,
                .len = @sizeOf(sel4.seL4_BootInfoHeader) + @sizeOf(@TypeOf(fb.*)),
            };
            @memcpy(extra[extra_bi_offset..][0..@sizeOf(sel4.seL4_BootInfoHeader)], std.mem.asBytes(&header));
            extra_bi_offset += @sizeOf(sel4.seL4_BootInfoHeader);
            @memcpy(extra[extra_bi_offset..][0..@sizeOf(@TypeOf(fb.*))], std.mem.asBytes(fb));
            extra_bi_offset += @sizeOf(@TypeOf(fb.*));
        }
    }

    // populate multiboot mmap block
    mb_mmap.header.id = sel4.SEL4_BOOTINFO_HEADER_X86_MBMMAP;
    mb_mmap.header.len = mb_mmap_size;
    @memcpy(extra[extra_bi_offset..][0..mb_mmap_size], std.mem.asBytes(mb_mmap));
    extra_bi_offset += mb_mmap_size;

    // populate tsc frequency block
    {
        const header: sel4.seL4_BootInfoHeader = .{
            .id = sel4.SEL4_BOOTINFO_HEADER_X86_TSC_FREQ,
            .len = @sizeOf(sel4.seL4_BootInfoHeader) + 4,
        };
        @memcpy(extra[extra_bi_offset..][0..@sizeOf(sel4.seL4_BootInfoHeader)], std.mem.asBytes(&header));
        extra_bi_offset += @sizeOf(sel4.seL4_BootInfoHeader);
        @memcpy(extra[extra_bi_offset..][0..4], std.mem.asBytes(&tsc_freq));
        extra_bi_offset += 4;
    }

    // Construct an initial address space with enough virtual addresses to
    // cover the user image + ipc buffer and bootinfo frames.
    const it_vspace_cap = vspace.create_it_address_space(root_cnode_cap, it_v_reg);
    if (it_vspace_cap.get_capType() == .null_cap) return false;

    // Create and map bootinfo frame cap
    kboot.create_bi_frame_cap(root_cnode_cap, it_vspace_cap, bi_frame_vptr);

    // create and map extra bootinfo region
    const extra_bi_ret = kboot.create_frames_of_region(
        root_cnode_cap,
        it_vspace_cap,
        extra_bi_region,
        true,
        @bitCast(hw.pptr_to_paddr(extra_bi_region.start -% extra_bi_frame_vptr)),
    );
    if (!extra_bi_ret.success) return false;
    kboot.ndks_boot.bi_frame.extraBIPages = extra_bi_ret.region;

    // create the initial thread's IPC buffer
    const ipcbuf_cap = kboot.create_ipcbuf_frame_cap(root_cnode_cap, it_vspace_cap, ipcbuf_vptr);
    if (ipcbuf_cap.get_capType() == .null_cap) return false;

    // create all userland image frames
    const create_frames_ret = kboot.create_frames_of_region(root_cnode_cap, it_vspace_cap, ui_reg, true, ui_info.pv_offset);
    if (!create_frames_ret.success) return false;
    kboot.ndks_boot.bi_frame.userImageFrames = create_frames_ret.region;

    // create the initial thread's ASID pool
    const it_ap_cap = kboot.create_it_asid_pool(root_cnode_cap);
    if (it_ap_cap.get_capType() == .null_cap) return false;
    vspace.write_it_asid_pool(it_ap_cap, it_vspace_cap);

    // create the idle thread
    kboot.create_idle_thread();

    // copy the initial FPU state from the FPU, and check it can be loaded
    afpu.saveFpuState(ks.NODE_STATE().ksIdleThread);
    sd.x86KSnullFpuState = ks.NODE_STATE().ksIdleThread.tcbArch.tcbContext.fpuState;
    afpu.loadFpuState(ks.NODE_STATE().ksIdleThread);

    // create the initial thread
    const initial = kboot.create_initial_thread(root_cnode_cap, it_vspace_cap, ui_info.v_entry, bi_frame_vptr, ipcbuf_vptr, ipcbuf_cap) orelse return false;
    kboot.init_core_state(st.TCB_REF(initial));

    if (config.iommu) {
        // initialise VTD-related data structures and the IOMMUs
        if (sd.x86KSamdVi) {
            if (!amdvi.amdvi_init(cpu_id, rmrr_list)) return false;
        } else if (!vtd.vtd_init(cpu_id, rmrr_list)) return false;

        // write number of IOMMU PT levels into bootinfo
        kboot.ndks_boot.bi_frame.numIOPTLevels = sd.x86KSnumIOPTLevels;

        // write IOSpace master cap
        kboot.write_slot(st.SLOT_PTR(st.pptr_of_cap(root_cnode_cap), sel4.seL4_CapIOSpace), iospace.master_iospace_cap());
    } else {
        kboot.ndks_boot.bi_frame.numIOPTLevels = @bitCast(@as(t.sword_t, -1));
    }

    // create all of the untypeds. Both devices and kernel window memory
    if (!kboot.create_untypeds(root_cnode_cap)) return false;

    // finalise the bootinfo frame
    kboot.bi_finalise();
    return true;
}

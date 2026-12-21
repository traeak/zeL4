// SPDX-License-Identifier: GPL-2.0-only
//
// Ported from seL4 src/arch/x86/kernel/boot_sys.c:
//   Copyright 2014, General Dynamics C4 Systems
//
// Kernel boot on x86_64: parse the Multiboot information, read ACPI, load the
// root task image, map the kernel window and initialise the CPU.
//
// Differences from upstream, also applied to the patched reference build
// (tools/ref/patches/):
//   - find_load_paddr skips regions that end at or below min_paddr instead of
//     letting the unsigned size wrap and returning min_paddr unchecked;
//   - try_boot_sys moves only the loaded userland image, to the first RAM at
//     or above the kernel image's end that holds it. Upstream moves
//     everything from the modules' end to the image's end down to the
//     kernel's end, which reads and writes any memory hole (firmware memory
//     under UEFI) between the modules and the image, or after the kernel.
//     Without a gap or a hole both move the same bytes to the same place.
//   - try_boot_sys loads the image from the higher of the modules' end and
//     the kernel image's end; upstream asserts the modules end above the
//     kernel, which GRUB's multiboot2 does not ensure: it puts a module that
//     fits below 1 MiB there
//     (tools/ref/patches/0002-x86-boot-allow-modules-below-the-kernel.patch).
//
// Not ported yet, with a loud failure where reachable:
//   - VBE information for the bootinfo frame (Multiboot 1 graphics modes)

const std = @import("std");
const config = @import("config");
const t = @import("../../../types.zig");
const io = @import("../../../machine/io.zig");
const hw = @import("../../../plat/pc99/hardware.zig");
const acpi = @import("../../../plat/pc99/acpi.zig");
const pic = @import("../../../plat/pc99/pic.zig");
const ioapic = @import("../../../plat/pc99/ioapic.zig");
const plat = @import("../../../plat/pc99/plat.zig");
const m = @import("../machine.zig");
const cpuid = @import("../machine/cpu_identification.zig");
const cmdline = @import("cmdline.zig");
const fbcon = @import("../../../plat/pc99/fbcon.zig");
const mb2 = @import("multiboot2.zig");
const elf = @import("elf.zig");
const vspace = @import("vspace.zig");
const boot = @import("boot.zig");
const kboot = @import("../../../kernel/boot.zig");
const s = @import("structures");
const statedata = @import("../model/statedata.zig");
const stack = @import("../../../machine/stack.zig");
const sel4 = @import("../../../api/sel4.zig");
const ks = @import("../../../model/statedata.zig");
const smp = @import("../64/model/smp.zig");
const thread = @import("../../../kernel/thread.zig");
const lock = @import("../../../smp/lock.zig");
const smp_sys = @import("smp_sys.zig");

extern const _start: u8;
extern const ki_end: u8;
extern const ki_skim_start: u8;
extern const ki_skim_end: u8;

const HIGHMEM_PADDR = 0x100000;
const MULTIBOOT_MAGIC = 0x2BADB002;
const MULTIBOOT2_MAGIC = mb2.MULTIBOOT2_MAGIC;

pub const MAX_NUM_FREEMEM_REG = kboot.MAX_NUM_FREEMEM_REG;

pub const mem_p_regs_t = struct {
    count: t.word_t = 0,
    list: [MAX_NUM_FREEMEM_REG]t.p_region_t = undefined,
};

pub const ui_info_t = boot.ui_info_t;

pub const boot_state_t = struct {
    ki_p_reg: t.p_region_t = .{ .start = 0, .end = 0 },
    ui_info: ui_info_t = .{},
    num_ioapic: u32 = 0,
    ioapic_paddr: [config.max_num_ioapic]t.paddr_t = @splat(0),
    /// number of IOMMUs
    num_drhu: u32 = 0,
    /// list of physical addresses of the IOMMUs
    drhu_list: [hw.MAX_NUM_DRHU]t.paddr_t = @splat(0),
    rmrr_list: acpi.acpi_rmrr_list_t = .{},
    /// zeL4: with AMD IOMMUs, the rest of what ACPI says about them
    ivhd_list: if (config.iommu) [acpi.MAX_NUM_IVHD]acpi.acpi_ivhd_t else void = if (config.iommu) @splat(.{}) else {},
    acpi_rsdp: acpi.acpi_rsdp_t = .{ .bytes = @splat(0) },
    mods_end_paddr: t.paddr_t = 0,
    boot_module_start: t.paddr_t = 0,
    boot_module_end: t.paddr_t = 0,
    num_cpus: u32 = 0,
    mem_lower: u32 = 0,
    cpus: [config.max_num_nodes]t.cpu_id_t = @splat(0),
    mem_p_regs: mem_p_regs_t = .{},
    /// -1: no VBE information (only the mode is tracked; VBE is not ported).
    vbe_mode: i32 = -1,
    mb_mmap_info: sel4.seL4_X86_BootInfo_mmap_t = std.mem.zeroes(sel4.seL4_X86_BootInfo_mmap_t),
    /// framebuffer information as set by bootloader
    fb_info: sel4.seL4_X86_BootInfo_fb_t = std.mem.zeroes(sel4.seL4_X86_BootInfo_fb_t),
};

pub var boot_state: boot_state_t = .{};
pub var cmdline_opt: cmdline.cmdline_opt_t = .{};

// ---- Multiboot 1 (packed structures, read in place) ----

const multiboot_module_t = extern struct { start: u32, end: u32, name: u32, reserved: u32 };

const MultibootInfo = struct {
    addr: t.word_t,
    fn field(mbi: MultibootInfo, comptime T: type, offset: usize) T {
        return @as(*align(1) const T, @ptrFromInt(mbi.addr + offset)).*;
    }
    fn flags(mbi: MultibootInfo) u32 {
        return mbi.field(u32, 0);
    }
    fn mem_lower(mbi: MultibootInfo) u32 {
        return mbi.field(u32, 4);
    }
    fn mem_upper(mbi: MultibootInfo) u32 {
        return mbi.field(u32, 8);
    }
    fn cmdline_addr(mbi: MultibootInfo) u32 {
        return mbi.field(u32, 16);
    }
    fn mod_count(mbi: MultibootInfo) u32 {
        return mbi.field(u32, 20);
    }
    fn mod_list(mbi: MultibootInfo) u32 {
        return mbi.field(u32, 24);
    }
    // part2 follows 4 words of symbol information.
    fn mmap_length(mbi: MultibootInfo) u32 {
        return mbi.field(u32, 44);
    }
    fn mmap_addr(mbi: MultibootInfo) u32 {
        return mbi.field(u32, 48);
    }
};

const MULTIBOOT_INFO_MEM_FLAG: u32 = 1 << 0;
const MULTIBOOT_INFO_MODS_FLAG: u32 = 1 << 3;
const MULTIBOOT_INFO_MMAP_FLAG: u32 = 1 << 6;
const MULTIBOOT_INFO_GRAPHICS_FLAG: u32 = 1 << 11;
const MULTIBOOT_MMAP_USEABLE_TYPE = 1;

// multiboot_mmap_t: u32 size, u64 base_addr, u64 length, u32 type (packed, 24 bytes)
const MMAP_ENTRY_SIZE = 24;

// ---- memory regions ----

fn find_load_paddr(min_paddr: t.paddr_t, image_size: t.word_t) t.paddr_t {
    for (boot_state.mem_p_regs.list[0..boot_state.mem_p_regs.count]) |r| {
        const start = @max(min_paddr, r.start);
        const end = r.end;
        // zeL4: upstream computes end - start unsigned, so a region wholly
        // below min_paddr wraps and passes.
        if (end <= start) continue;
        const region_size = end - start;
        if (image_size <= region_size) return start;
    }
    return 0;
}

fn load_boot_module(boot_module_start: t.word_t, boot_module_end: t.word_t, load_paddr_in: t.paddr_t) t.paddr_t {
    const elf_file: *const elf.Elf_Header_t = @ptrFromInt(boot_module_start);
    if (!elf.elf_checkFile(elf_file, boot_module_end - boot_module_start)) {
        io.printf("Boot module does not contain a valid ELF image\n", .{});
        return 0;
    }
    var v_reg = elf.elf_getMemoryBounds(elf_file);
    const entry = elf_file.e_entry;
    if (v_reg.end == 0) {
        io.printf("ELF image in boot module does not contain any segments\n", .{});
        return 0;
    }
    v_reg.end = t.ROUND_UP(v_reg.end, t.PAGE_BITS);
    io.printf("size=0x{x} v_entry=0x{x} v_start=0x{x} v_end=0x{x} ", .{ v_reg.end - v_reg.start, entry, v_reg.start, v_reg.end });
    if (!t.IS_ALIGNED(v_reg.start, t.PAGE_BITS)) {
        io.printf("Userland image virtual start address must be 4KB-aligned\n", .{});
        return 0;
    }
    if (hw.USER_TOP < v_reg.end + 2 * t.BIT(t.PAGE_BITS)) {
        io.printf("Userland image virtual end address too high\n", .{});
        return 0;
    }
    if (entry < v_reg.start or v_reg.end <= entry) {
        io.printf("Userland image entry point does not lie within userland image\n", .{});
        return 0;
    }
    var load_paddr = find_load_paddr(load_paddr_in, v_reg.end - v_reg.start);
    std.debug.assert(load_paddr != 0);

    boot_state.ui_info.pv_offset = @bitCast(load_paddr -% v_reg.start);
    boot_state.ui_info.p_reg.start = load_paddr;
    load_paddr += v_reg.end - v_reg.start;
    boot_state.ui_info.p_reg.end = load_paddr;
    boot_state.ui_info.v_entry = entry;
    io.printf("p_start=0x{x} p_end=0x{x}\n", .{ boot_state.ui_info.p_reg.start, boot_state.ui_info.p_reg.end });

    // Zero all initial userland memory, then load the possibly sparse image.
    const dst: [*]u8 = @ptrFromInt(boot_state.ui_info.p_reg.start);
    @memset(dst[0 .. boot_state.ui_info.p_reg.end - boot_state.ui_info.p_reg.start], 0);
    elf.elf_load(elf_file, @bitCast(boot_state.ui_info.pv_offset));
    return load_paddr;
}

fn add_mem_p_regs(reg_in: t.p_region_t) bool {
    var reg = reg_in;
    if (reg.start == reg.end) return true;
    if (hw.PADDR_TOP < reg.end and hw.PADDR_TOP <= reg.start) {
        // Memory outside the kernel window is left to be device memory.
        return true;
    }
    if (boot_state.mem_p_regs.count == MAX_NUM_FREEMEM_REG) {
        io.printf("Dropping memory region 0x{x}-0x{x}, try increasing MAX_NUM_FREEMEM_REG\n", .{ reg.start, reg.end });
        return false;
    }
    if (hw.PADDR_TOP < reg.end) {
        std.debug.assert(reg.start < hw.PADDR_TOP);
        reg.end = hw.PADDR_TOP;
    }
    io.printf("Adding physical memory region 0x{x}-0x{x}\n", .{ reg.start, reg.end });
    boot_state.mem_p_regs.list[boot_state.mem_p_regs.count] = reg;
    boot_state.mem_p_regs.count += 1;
    return true;
}

fn parse_mem_map(mmap_length: u32, mmap_addr: u32) bool {
    io.printf("Parsing GRUB physical memory map\n", .{});
    var mmap: t.word_t = mmap_addr;
    const end: t.word_t = @as(t.word_t, mmap_addr) + mmap_length;
    while (mmap < end) : (mmap += MMAP_ENTRY_SIZE) {
        const mem_start = @as(*align(1) const u64, @ptrFromInt(mmap + 4)).*;
        const mem_length = @as(*align(1) const u64, @ptrFromInt(mmap + 12)).*;
        const mtype = @as(*align(1) const u32, @ptrFromInt(mmap + 20)).*;
        io.printf("\tPhysical Memory Region from {x} size {x} type {d}\n", .{ mem_start, mem_length, mtype });
        if (mtype == MULTIBOOT_MMAP_USEABLE_TYPE and HIGHMEM_PADDR <= mem_start and t.BIT(t.PAGE_BITS) <= mem_length) {
            if (!add_mem_p_regs(.{
                .start = t.ROUND_UP(mem_start, t.PAGE_BITS),
                .end = t.ROUND_DOWN(mem_start + mem_length, t.PAGE_BITS),
            })) return false;
        }
    }
    return true;
}

fn get_p_reg_kernel_img() t.p_region_t {
    return .{ .start = hw.KERNEL_ELF_PADDR_BASE, .end = hw.kpptr_to_paddr(&ki_end) };
}

// ---- the boot sequence ----

fn try_boot_sys_node(cpu_id: t.cpu_id_t) bool {
    if (!vspace.map_kernel_window(boot_state.num_ioapic, boot_state.ioapic_paddr[0..boot_state.num_ioapic], boot_state.drhu_list[0..boot_state.num_drhu])) return false;
    vspace.setCurrentVSpaceRoot(hw.kpptr_to_paddr(&statedata.x64KSKernelPML4), 0);
    // Make the compiler finish all stores before continuing on the new tables.
    asm volatile ("" ::: .{ .memory = true });
    // zeL4: a framebuffer console with its own mapping starts now (fbcon.zig).
    fbcon.windowActive();
    if (config.kernel_skim_window) {
        if (!vspace.map_skim_window(@intFromPtr(&ki_skim_start), @intFromPtr(&ki_skim_end))) return false;
    }
    if (!boot.init_cpu(config.irq_ioapic)) return false;
    // initialise NDKS and kernel heap
    return boot.init_sys_state(
        cpu_id,
        boot_state.mem_p_regs.list[0..boot_state.mem_p_regs.count],
        boot_state.ui_info,
        boot_state.num_drhu,
        &boot_state.rmrr_list,
        &boot_state.acpi_rsdp,
        boot_state.vbe_mode,
        &boot_state.mb_mmap_info,
        &boot_state.fb_info,
    );
}

fn try_boot_sys() bool {
    boot_state.ki_p_reg = get_p_reg_kernel_img();

    if (!cpuid.x86_cpuid_initialize()) {
        io.printf("Warning: Your x86 CPU has an unsupported vendor, '{s}'.\n" ++
            "\tYour setup may not be able to competently run seL4 as intended.\n" ++
            "\tCurrently supported x86 vendors are AMD and Intel.\n", .{&cpuid.x86_cpuid_get_identity().vendor_string});
    }
    // Upstream warns here when the kernel was built for a newer Intel
    // microarchitecture than the CPU's. zeL4 targets x86-64-v3, so the check
    // (which only knows Intel model numbers) does not apply.

    const edx: s.cpuid_007h_edx_t = .{ .words = .{m.x86_cpuid_edx(0x7, 0)} };
    // see if we can definitively say whether or not we need the skim window by
    // checking whether the CPU is vulnerable to rogue data cache loads (rdcl)
    if (edx.get_ia32_arch_cap_msr() != 0) {
        const cap_msr: s.ia32_arch_capabilities_msr_t = .{ .words = .{@truncate(m.x86_rdmsr(m.IA32_ARCH_CAPABILITIES_MSR))} };
        if (cap_msr.get_rdcl_no() != 0 and config.kernel_skim_window) {
            io.printf("CPU reports not vulnerable to Rogue Data Cache Load (aka Meltdown https://meltdownattack.com) " ++
                "yet SKIM window is enabled. Performance is needlessly being impacted, consider disabling.\n", .{});
        } else if (cap_msr.get_rdcl_no() == 0 and !config.kernel_skim_window) {
            io.printf("CPU reports vulnerable to Rogue Data Cache Load (aka Meltdown https://meltdownattack.com) " ++
                "yet SKIM window is *not* enabled. Please re-build with SKIM window enabled.", .{});
            return false;
        }
    } else {
        // hardware doesn't tell us directly so guess based on CPU vendor
        if (config.kernel_skim_window and cpuid.x86_cpuid_get_identity().vendor == .amd) {
            io.printf("SKIM window for mitigating Meltdown (https://www.meltdownattack.com) " ++
                "not necessary for AMD and performance is being needlessly affected, " ++
                "consider disabling\n", .{});
        }
        if (!config.kernel_skim_window and cpuid.x86_cpuid_get_identity().vendor == .intel) {
            io.printf("***WARNING*** SKIM window not enabled, this machine is probably vulnerable " ++
                "to Meltdown (https://www.meltdownattack.com), consider enabling\n", .{});
        }
    }

    if (config.enable_smp_support) {
        // copy boot code for APs to lower memory to run in real mode
        if (!smp_sys.copy_boot_code_aps(boot_state.mem_lower)) return false;
        // Initialize any kernel TLS
        smp.mode_init_tls(0);
    }

    io.printf("Kernel loaded to: start=0x{x} end=0x{x} size=0x{x} entry=0x{x}\n", .{
        boot_state.ki_p_reg.start,                           boot_state.ki_p_reg.end,
        boot_state.ki_p_reg.end - boot_state.ki_p_reg.start, @intFromPtr(&_start),
    });

    // Remap legacy IRQs to their vectors, then disable the PIC before the APIC is set up.
    pic.pic_remap_irqs(hw.IRQ_INT_OFFSET);
    if (config.irq_ioapic) pic.pic_disable();

    if (!acpi.acpi_validate_rsdp(&boot_state.acpi_rsdp)) return false;
    if (!acpi.acpi_fadt_scan(&boot_state.acpi_rsdp)) return false;
    if (!config.iommu or cmdline_opt.disable_iommu) {
        boot_state.num_drhu = 0;
    } else {
        // query available IOMMUs from ACPI
        acpi.acpi_dmar_scan(&boot_state.acpi_rsdp, &boot_state.drhu_list, &boot_state.num_drhu, &boot_state.rmrr_list);
        // zeL4: or AMD's
        if (boot_state.num_drhu == 0) {
            statedata.x86KSamdVi = acpi.acpi_ivrs_scan(&boot_state.acpi_rsdp, &boot_state.drhu_list, &boot_state.ivhd_list, &boot_state.num_drhu, &boot_state.rmrr_list);
        }
    }

    boot_state.num_cpus = acpi.acpi_madt_scan(&boot_state.acpi_rsdp, &boot_state.cpus, &boot_state.num_ioapic, &boot_state.ioapic_paddr);
    if (boot_state.num_cpus == 0) {
        io.printf("No CPUs detected\n", .{});
        return false;
    }
    if (config.irq_ioapic and boot_state.num_ioapic == 0) {
        io.printf("No IOAPICs detected\n", .{});
        return false;
    }

    var mods_end_paddr = t.ROUND_UP(boot_state.mods_end_paddr, t.PAGE_BITS);
    // zeL4: upstream asserts the modules end above the kernel image. GRUB's
    // multiboot2 puts a module that fits in low memory below the kernel (see
    // the file header); the image is then loaded from the kernel's end.
    if (mods_end_paddr < boot_state.ki_p_reg.end) mods_end_paddr = boot_state.ki_p_reg.end;
    io.printf("ELF-loading userland images from boot modules:\n", .{});
    const load_paddr = load_boot_module(boot_state.boot_module_start, boot_state.boot_module_end, mods_end_paddr);
    if (load_paddr == 0) return false;

    // calculate final location of userland images
    // zeL4: only the loaded image moves, to the first RAM at or above the
    // kernel image's end that holds it (see the file header). It stays where
    // it is if that is not below its load address.
    const ui_src = boot_state.ui_info.p_reg.start;
    const ui_size = boot_state.ui_info.p_reg.end - ui_src;
    var ui_start = find_load_paddr(boot_state.ki_p_reg.end, ui_size);
    if (ui_start == 0 or ui_src < ui_start) ui_start = ui_src;
    io.printf("Moving loaded userland images to final location: from=0x{x} to=0x{x} size=0x{x}\n", .{ ui_src, ui_start, ui_size });
    const dst: [*]u8 = @ptrFromInt(ui_start);
    const src: [*]const u8 = @ptrFromInt(ui_src);
    // The regions overlap when the image is larger than the distance it
    // moves; dst is not above src, so a forward copy (what upstream's memcpy
    // does) is correct. @memcpy forbids overlap.
    std.mem.copyForwards(u8, dst[0..ui_size], src[0..ui_size]);

    // adjust p_reg and pv_offset to final load address
    boot_state.ui_info.p_reg.start -= ui_src - ui_start;
    boot_state.ui_info.p_reg.end -= ui_src - ui_start;
    boot_state.ui_info.pv_offset -= @intCast(ui_src - ui_start);

    if (!plat.platAddDevices()) return false;

    // Total number of cores we intend to boot
    ks.ksNumCPUs = boot_state.num_cpus;

    io.printf("Starting node #0 with APIC ID {d}\n", .{boot_state.cpus[0]});
    if (!try_boot_sys_node(boot_state.cpus[0])) return false;

    if (config.irq_ioapic) ioapic.ioapic_init(1, &boot_state.cpus, boot_state.num_ioapic);

    // initialize BKL before booting up APs
    if (config.enable_smp_support) lock.clh_lock_init();
    if (config.enable_smp_support) smp_sys.start_boot_aps();

    // grab BKL before leaving the kernel
    lock.NODE_LOCK_SYS();

    io.printf("Booting all finished, dropped to user space\n", .{});
    return true;
}

fn try_boot_sys_mbi1(mbi: MultibootInfo) bool {
    const modules: [*]align(1) const multiboot_module_t = @ptrFromInt(mbi.mod_list());
    cmdline.cmdline_parse(@ptrFromInt(mbi.cmdline_addr()), &cmdline_opt);

    if (mbi.flags() & MULTIBOOT_INFO_MEM_FLAG == 0) {
        io.printf("Boot loader did not provide information about physical memory size\n", .{});
        return false;
    }
    if (mbi.flags() & MULTIBOOT_INFO_MODS_FLAG == 0) {
        io.printf("Boot loader did not provide information about boot modules\n", .{});
        return false;
    }
    io.printf("Detected {d} boot module(s):\n", .{mbi.mod_count()});
    if (mbi.mod_count() < 1) {
        io.printf("Expect at least one boot module (containing a userland image)\n", .{});
        return false;
    }
    for (0..mbi.mod_count()) |i| {
        const mod = modules[i];
        const name: [*:0]const u8 = @ptrFromInt(mod.name);
        io.printf("  module #{d}: start=0x{x} end=0x{x} size=0x{x} name='{s}'\n", .{ i, mod.start, mod.end, mod.end -% mod.start, std.mem.span(name) });
        if (@as(i32, @bitCast(mod.end -% mod.start)) <= 0) {
            io.printf("Invalid boot module size! Possible cause: boot module file not found by QEMU\n", .{});
            return false;
        }
        if (boot_state.mods_end_paddr < mod.end) boot_state.mods_end_paddr = mod.end;
    }

    boot_state.mem_p_regs.count = 0;
    if (mbi.flags() & MULTIBOOT_INFO_MMAP_FLAG != 0) {
        if (!parse_mem_map(mbi.mmap_length(), mbi.mmap_addr())) return false;
        var multiboot_mmap_length: u32 = mbi.mmap_length();
        const max_len = sel4.SEL4_MULTIBOOT_MAX_MMAP_ENTRIES * @sizeOf(sel4.seL4_X86_mb_mmap_t);
        if (max_len < multiboot_mmap_length) {
            io.printf("Warning: Multiboot has reported more memory map entries, {d}, " ++
                "than the max amount that will be passed in the bootinfo, {d}. " ++
                "These extra regions will still be turned into untyped caps.", .{ multiboot_mmap_length / @sizeOf(sel4.seL4_X86_mb_mmap_t), sel4.SEL4_MULTIBOOT_MAX_MMAP_ENTRIES });
            multiboot_mmap_length = max_len;
        }
        const src: [*]const u8 = @ptrFromInt(mbi.mmap_addr());
        @memcpy(std.mem.asBytes(&boot_state.mb_mmap_info.mmap)[0..multiboot_mmap_length], src[0..multiboot_mmap_length]);
        boot_state.mb_mmap_info.mmap_length = multiboot_mmap_length;
    } else {
        // Calculate memory the old way.
        const start: t.paddr_t = HIGHMEM_PADDR;
        if (!add_mem_p_regs(.{ .start = start, .end = t.ROUND_DOWN(start + (@as(u64, mbi.mem_upper()) << 10), t.PAGE_BITS) })) return false;
    }

    if (mbi.flags() & MULTIBOOT_INFO_GRAPHICS_FLAG == 0) {
        boot_state.vbe_mode = -1;
        io.printf("Multiboot gave us no video information\n", .{});
    } else {
        // Copying VBE information into the bootinfo comes with M3.
        @panic("Multiboot VBE information is not supported yet");
    }

    boot_state.mem_lower = mbi.mem_lower();
    boot_state.boot_module_start = modules[0].start;
    boot_state.boot_module_end = modules[0].end;

    return acpi.acpi_init(&boot_state.acpi_rsdp);
}

fn try_boot_sys_mbi2(mbi2: *const mb2.multiboot2_header_t) bool {
    var mod_count: i32 = 0;
    var tag: t.word_t = @intFromPtr(mbi2) + @sizeOf(mb2.multiboot2_header_t);
    const tag_e: t.word_t = @intFromPtr(mbi2) + mbi2.total_size;

    // initialize the memory. We track two kinds of memory regions. Physical memory
    // that we will use for the kernel, and physical memory regions that we must
    // not give to the user. Memory regions that must not be given to the user
    // include all the physical memory in the kernel window, but also includes any
    // important or kernel devices.
    boot_state.mem_p_regs.count = 0;
    boot_state.mb_mmap_info.mmap_length = 0;
    boot_state.vbe_mode = -1;

    while (tag < tag_e and tagAt(tag).type != mb2.MULTIBOOT2_TAG_END) {
        const behind_tag: t.word_t = tag + @sizeOf(mb2.multiboot2_tag_t);
        const tag_type = tagAt(tag).type;
        const tag_size = tagAt(tag).size;

        if (tag_type == mb2.MULTIBOOT2_TAG_CMDLINE) {
            cmdline.cmdline_parse(@ptrFromInt(behind_tag), &cmdline_opt);
        } else if (tag_type == mb2.MULTIBOOT2_TAG_ACPI_1) {
            if (acpi.ACPI_V1_SIZE == tag_size -% @sizeOf(mb2.multiboot2_tag_t)) {
                const src: [*]const u8 = @ptrFromInt(behind_tag);
                @memcpy(boot_state.acpi_rsdp.bytes[0..acpi.ACPI_V1_SIZE], src[0..acpi.ACPI_V1_SIZE]);
            }
        } else if (tag_type == mb2.MULTIBOOT2_TAG_ACPI_2) {
            if (@sizeOf(acpi.acpi_rsdp_t) == tag_size -% @sizeOf(mb2.multiboot2_tag_t)) {
                const src: [*]const u8 = @ptrFromInt(behind_tag);
                @memcpy(&boot_state.acpi_rsdp.bytes, src[0..@sizeOf(acpi.acpi_rsdp_t)]);
            }
        } else if (tag_type == mb2.MULTIBOOT2_TAG_MODULE) {
            const module: *const mb2.multiboot2_module_t = @ptrFromInt(behind_tag);
            const name: [*:0]const u8 = @ptrCast(&module.string);
            io.printf("  module #{d}: start=0x{x} end=0x{x} size=0x{x} name='{s}'\n", .{
                mod_count,
                module.start,
                module.end,
                module.end -% module.start,
                std.mem.span(name),
            });

            if (mod_count == 0) {
                boot_state.boot_module_start = module.start;
                boot_state.boot_module_end = module.end;
            }

            mod_count += 1;
            // As upstream: the 32-bit difference is widened, not sign-extended.
            if (@as(t.sword_t, module.end -% module.start) <= 0) {
                io.printf("Invalid boot module size! Possible cause: boot module file not found\n", .{});
                return false;
            }
            if (boot_state.mods_end_paddr < module.end) {
                boot_state.mods_end_paddr = module.end;
            }
        } else if (tag_type == mb2.MULTIBOOT2_TAG_MEMORY) {
            // entry_size and entry_version precede the entries.
            var m_ptr: t.word_t = behind_tag + 8;
            const e: t.word_t = tag + tag_size;

            while (m_ptr < e) : (m_ptr += @sizeOf(mb2.multiboot2_memory_t)) {
                const mem: *const mb2.multiboot2_memory_t = @ptrFromInt(m_ptr);
                if (mem.addr == 0) {
                    boot_state.mem_lower = @truncate(mem.size);
                }

                io.printf("\tPhysical Memory Region from {x} size {x} type {d}\n", .{ mem.addr, mem.size, mem.type });
                // Upstream skips regions whose address does not fit a word
                // ("Physical memory region not addressable"); a word is 64
                // bits here, so every region fits.

                if (mem.type == MULTIBOOT_MMAP_USEABLE_TYPE and HIGHMEM_PADDR <= mem.addr) {
                    if (!add_mem_p_regs(.{ .start = mem.addr, .end = mem.addr +% mem.size }))
                        return false;
                }
            }
        } else if (tag_type == mb2.MULTIBOOT2_TAG_FB) {
            const fb: *const mb2.multiboot2_fb_t = @ptrFromInt(behind_tag);
            io.printf("Got framebuffer info in multiboot2. Current video mode is at physical address={x} pitch={d} resolution={d}x{d}@{d} type={d}\n", .{
                fb.addr, fb.pitch, fb.width, fb.height, fb.bpp, fb.type,
            });
            boot_state.fb_info = fb.*;
        }

        tag += t.ROUND_UP(@as(t.word_t, tag_size), 3);
    }

    io.printf("Detected {d} boot module(s):\n", .{mod_count});

    if (mod_count < 1) {
        io.printf("Expect at least one boot module (containing a userland image)\n", .{});
        return false;
    }

    return true;
}

fn tagAt(addr: t.word_t) *const mb2.multiboot2_tag_t {
    return @ptrFromInt(addr);
}

export fn boot_sys(multiboot_magic: u64, mbi: u64) callconv(.c) void {
    stack.paint(0);
    var result = false;
    if (multiboot_magic == MULTIBOOT_MAGIC) {
        result = try_boot_sys_mbi1(.{ .addr = mbi });
    } else if (multiboot_magic == MULTIBOOT2_MAGIC) {
        result = try_boot_sys_mbi2(@ptrFromInt(mbi));
    } else {
        io.printf("Boot loader is not multiboot 1 or 2 compliant {x}\n", .{multiboot_magic});
    }
    // zeL4: the framebuffer console (PLAN.md, M7 step 4) is decided once all
    // the boot information is read, since the command line and framebuffer
    // tags may come in either order. Multiboot 1 leaves fb_info zero (off).
    fbcon.setup(cmdline_opt.fb_console, cmdline_opt.fb_console_remap, &boot_state.fb_info);
    if (result) result = try_boot_sys();
    if (!result) @panic("boot_sys failed for some reason :(\n");

    statedata.ARCH_NODE_STATE().x86KScurInterrupt = hw.int_invalid;
    statedata.ARCH_NODE_STATE().x86KSPendingInterrupt = hw.int_invalid;

    lock.assertHeld();
    thread.schedule();
    thread.activateThread();
}

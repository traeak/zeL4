// SPDX-License-Identifier: GPL-2.0-only
//
// Intel VT-d (CONFIG_IOMMU). Ported from seL4
// src/plat/pc99/machine/intel-vtd.c:
//   Copyright 2014, General Dynamics C4 Systems
//
// Differences from upstream:
//   - vtd_create_context_table counts a reserved region's pages in 64 bits;
//     upstream's 32-bit count wraps, and never ends, for a region that
//     reaches the last page below 4 GiB.
// Kept as upstream has it: vtd_get_n_paging passes get_n_paging the number
// of address bits a table level does not cover, not the number it covers, so
// it reserves far more page tables than the reserved regions need, and a
// region of a few MiB stops the boot (PLAN.md, M9 step 2).

const std = @import("std");
const config = @import("config");
const hwgen = @import("hardware");
const t = @import("../../types.zig");
const io = @import("../../machine/io.zig");
const hw = @import("hardware.zig");
const acpi = @import("acpi.zig");
const sel4 = @import("../../api/sel4.zig");
const kboot = @import("../../kernel/boot.zig");
const m = @import("../../arch/x86/machine.zig");
const sd = @import("../../arch/x86/model/statedata.zig");
const apic = @import("../../arch/x86/kernel/apic.zig");
const iospace = @import("../../arch/x86/object/iospace.zig");

const vtd_rte_t = hwgen.vtd_rte_t;
const vtd_cte_t = hwgen.vtd_cte_t;
const vtd_pte_t = hwgen.vtd_pte_t;

const RTADDR_REG = 0x20;
const GCMD_REG = 0x18;
const GSTS_REG = 0x1C;
const CCMD_REG = 0x28;
const ECAP_REG = 0x10;
const IOTLB_REG = 0x08;
const FSTS_REG = 0x34;
const FECTL_REG = 0x38;
const FEDATA_REG = 0x3C;
const FEADDR_REG = 0x40;
const FEUADDR_REG = 0x44;
const CAP_REG = 0x08;

// Bit Positions within Registers
const SRTP = 30; // Set Root Table Pointer
const RTPS = 30; // Root Table Pointer Status
const TE = 31; // Translation Enable
const TES = 31; // Translation Enable Status

// ICC is 63rd bit in CCMD_REG, but since we will be
// accessing this register as 4 byte word, ICC becomes
// 31st bit in the upper 32bit word.
const ICC = 31 + 32; // Invalidate Context Cache
const CIRG = 29 + 32; // Context Invalidation Request Granularity
const IRO_MASK = 0x3FF;
const IVT = 31; // Invalidate IOTLB
const IIRG = 28; // IOTLB Invalidation Request Granularity
const FRI = 0x8; // Fault Recording Index
const FRI_MASK = 0xFF;
const FRO = 24;
const FRO_MASK = 0xFF;
const SID_MASK = 0xFFFF;
const FR_MASK = 0xFF;
const FAULT_TYPE = 30;
const FAULT = 31;
const NFR = 8; // high word of CAP_REG
const NFR_MASK = 0xff;
const PPF = 1;
const PPF_MASK = 1;
const WBF = 27;
const WBFS = 27;

const SAGAW = 8;
const SAGAW_2_LEVEL = 0x01;
const SAGAW_3_LEVEL = 0x02;
const SAGAW_4_LEVEL = 0x04;
const SAGAW_5_LEVEL = 0x08;
const SAGAW_6_LEVEL = 0x10;

const CM = 7; // CAP_REG: Caching Mode
const CM_MASK = 0x1;

const CONTEXT_GLOBAL_INVALIDATE: u64 = 0x1;
const IOTLB_GLOBAL_INVALIDATE: u32 = 0x1;

const DMA_TLB_READ_DRAIN: u32 = 1 << 17;
const DMA_TLB_WRITE_DRAIN: u32 = 1 << 16;

const N_VTD_CONTEXTS = 256;

// include/arch/x86/arch/object/structures.h
pub const VTD_RT_SIZE_BITS = 12;
pub const VTD_CTE_SIZE_BITS = 4;
pub const VTD_CT_BITS = 8;
pub const VTD_CT_SIZE_BITS = VTD_CT_BITS + VTD_CTE_SIZE_BITS;
pub const VTD_PTE_SIZE_BITS = sel4.seL4_IOPageTableEntryBits;
pub const VTD_PT_INDEX_BITS = sel4.seL4_IOPageTableIndexBits;

comptime {
    // vtd_pt_size_sane
    std.debug.assert(VTD_PT_INDEX_BITS + VTD_PTE_SIZE_BITS == sel4.seL4_IOPageTableBits);
    std.debug.assert(@sizeOf(vtd_cte_t) == 1 << VTD_CTE_SIZE_BITS);
    std.debug.assert(@sizeOf(vtd_pte_t) == 1 << VTD_PTE_SIZE_BITS);
    std.debug.assert(@sizeOf(vtd_rte_t) * N_VTD_CONTEXTS == 1 << VTD_RT_SIZE_BITS);
}

const drhu_id_t = u32;

inline fn SID_BUS(a: u32) u32 {
    return 0xff & (a >> 8);
}
inline fn SID_DEV(a: u32) u32 {
    return 0x1f & (a >> 3);
}
inline fn SID_FUNC(a: u32) u32 {
    return 0x7 & a;
}

inline fn vtd_reg(comptime T: type, drhu_id: drhu_id_t, offset: u32) *volatile T {
    return @ptrFromInt(hw.PPTR_DRHU_START + (@as(t.word_t, drhu_id) << t.PAGE_BITS) + offset);
}

fn vtd_read32(drhu_id: drhu_id_t, offset: u32) u32 {
    return vtd_reg(u32, drhu_id, offset).*;
}

fn vtd_write32(drhu_id: drhu_id_t, offset: u32, value: u32) void {
    vtd_reg(u32, drhu_id, offset).* = value;
}

fn vtd_read64(drhu_id: drhu_id_t, offset: u32) u64 {
    return vtd_reg(u64, drhu_id, offset).*;
}

fn vtd_write64(drhu_id: drhu_id_t, offset: u32, value: u64) void {
    vtd_reg(u64, drhu_id, offset).* = value;
}

fn get_iro(drhu_id: drhu_id_t) u32 {
    return ((vtd_read32(drhu_id, ECAP_REG) >> 8) & IRO_MASK) * 16;
}

fn get_fro_offset(drhu_id: drhu_id_t) u32 {
    // Get bits 31 to 24 from lower Capability Register
    var fro_offset = (vtd_read32(drhu_id, CAP_REG) >> FRO) & FRO_MASK;

    // Get bits 33 to 32 from higher Capability Register
    fro_offset |= (vtd_read32(drhu_id, CAP_REG + 4) & 0x3) << 8;

    return fro_offset << 4;
}

pub fn invalidate_context_cache() void {
    // FIXME - bugzilla bug 172
    // 1. Instead of assuming global invalidation, this function should
    //    accept a parameter to control the granularity of invalidation
    //    request.
    // 2. Instead of doing invalidation for all the IOMMUs, it should
    //    only do it for the IOMMU responsible for the requesting PCI
    //    device.

    var i: drhu_id_t = 0;
    while (i < sd.x86KSnumDrhu) : (i += 1) {
        // Wait till ICC bit is clear
        while ((vtd_read64(i, CCMD_REG) >> ICC) & 1 != 0) {}

        // Program CIRG for Global Invalidation by setting bit 61 which
        // will be bit 29 in upper 32 bits of CCMD_REG
        const ccmd = (CONTEXT_GLOBAL_INVALIDATE << CIRG) | (@as(u64, 1) << ICC);

        // Invalidate Context Cache
        vtd_write64(i, CCMD_REG, ccmd);

        // Wait for the invalidation to complete
        while ((vtd_read64(i, CCMD_REG) >> ICC) & 1 != 0) {}
    }
}

pub fn invalidate_iotlb() void {
    // FIXME - bugzilla bug 172
    // 1. Instead of assuming global invalidation, this function should
    //    accept a parameter to control the granularity of invalidation
    //    request.
    // 2. Instead of doing invalidation for all the IOMMUs, it should
    //    only do it for the IOMMU responsible for the requesting PCI
    //    device.

    const invalidate_command = IOTLB_GLOBAL_INVALIDATE;

    var i: drhu_id_t = 0;
    while (i < sd.x86KSnumDrhu) : (i += 1) {
        const iro_offset = get_iro(i);

        // Wait till IVT bit is clear
        while ((vtd_read32(i, iro_offset + IOTLB_REG + 4) >> IVT) & 1 != 0) {}

        // Program IIRG for Global Invalidation by setting bit 60 which
        // will be bit 28 in upper 32 bits of IOTLB_REG
        var iotlb_reg_upper = invalidate_command << IIRG;

        // Invalidate IOTLB
        iotlb_reg_upper |= @as(u32, 1) << IVT;
        iotlb_reg_upper |= DMA_TLB_READ_DRAIN | DMA_TLB_WRITE_DRAIN;

        vtd_write32(i, iro_offset + IOTLB_REG, 0);
        vtd_write32(i, iro_offset + IOTLB_REG + 4, iotlb_reg_upper);

        // Wait for the invalidation to complete
        while ((vtd_read32(i, iro_offset + IOTLB_REG + 4) >> IVT) & 1 != 0) {}
    }
}

fn vtd_clear_fault(i: drhu_id_t, fr_reg: u32) void {
    // Clear the 'F' (Fault) bit to indicate that this fault is processed
    vtd_write32(i, fr_reg + 12, @as(u32, 1) << FAULT);
}

fn vtd_process_faults(i: drhu_id_t) void {
    // Fault Recording register offset relative to the base register
    // Retrieves FRO by looking into Capability register bits 33 to 24
    const fro_offset = get_fro_offset(i);
    const fault_status = (vtd_read32(i, FSTS_REG) >> PPF) & PPF_MASK;

    if (fault_status != 0) {
        const num_fault_regs = ((vtd_read32(i, CAP_REG + 4) >> NFR) & NFR_MASK) + 1;
        var fault_record_index = (vtd_read32(i, FSTS_REG) >> FRI) & FRI_MASK;
        var fr_reg = fro_offset + 16 * fault_record_index;

        // Traverse the fault register ring buffer
        while (true) {
            const source_id = vtd_read32(i, fr_reg + 8) & SID_MASK;

            const fault_type = (vtd_read32(i, fr_reg + 12) >> FAULT_TYPE) & 1;
            const address = [2]u32{ vtd_read32(i, fr_reg), vtd_read32(i, fr_reg + 4) };
            const reason = vtd_read32(i, fr_reg + 12) & FR_MASK;

            io.printf("IOMMU: DMA {s} page fault ", .{if (fault_type != 0) "read" else "write"});
            io.printf("from 0x{x} (bus: 0x{x}/dev: 0x{x}/fun: 0x{x}) ", .{ source_id, SID_BUS(source_id), SID_DEV(source_id), SID_FUNC(source_id) });
            io.printf("on address 0x{x}:{x} ", .{ address[1], address[0] });
            io.printf("with reason code 0x{x}\n", .{reason});

            vtd_clear_fault(i, fr_reg);

            fault_record_index = (fault_record_index + 1) % num_fault_regs;
            fr_reg = fro_offset + 16 * fault_record_index;
            if ((vtd_read32(i, fr_reg + 12) >> FAULT) & 1 == 0) break;
        }

        // Check for Primary Fault Overflow
        if (vtd_read32(i, FSTS_REG) & 1 != 0) {
            // Clear PFO bit, so new faults will be generated again !
            vtd_write32(i, FSTS_REG, 1);
        }
    }
}

pub fn vtd_handle_fault() void {
    var i: drhu_id_t = 0;
    while (i < sd.x86KSnumDrhu) : (i += 1) vtd_process_faults(i);
}

/// calculate the number of IOPTs needed to map the rmrr regions
pub fn vtd_get_n_paging(rmrr_list: *const acpi.acpi_rmrr_list_t) t.word_t {
    if (sd.x86KSnumDrhu == 0) return 0;
    std.debug.assert(0 < sd.x86KSnumIOPTLevels);

    var size: t.word_t = 1; // one for the root table
    size += N_VTD_CONTEXTS; // one for each context
    size += rmrr_list.num; // one for each device

    if (rmrr_list.num == 0) return size;

    // filter the identical regions by pci bus id
    var filtered: acpi.acpi_rmrr_list_t = .{};
    filtered.entries[0] = rmrr_list.entries[0];
    filtered.num = 1;

    for (rmrr_list.entries[1..rmrr_list.num]) |entry| {
        const last = filtered.entries[filtered.num - 1];
        if (iospace.vtd_get_root_index(entry.device) != iospace.vtd_get_root_index(last.device) and
            entry.base != last.base and
            entry.limit != last.limit)
        {
            filtered.entries[filtered.num] = entry;
            filtered.num += 1;
        }
    }

    var i: t.word_t = sd.x86KSnumIOPTLevels - 1;
    while (0 < i) : (i -= 1) {
        // If we are still looking up bits beyond the 32bit of physical
        // that we support then we select entry 0 in the current PT
        if (32 <= VTD_PT_INDEX_BITS * i + sel4.seL4_PageBits) {
            size += 1;
        } else {
            for (filtered.entries[0..filtered.num]) |entry| {
                const region: t.v_region_t = .{ .start = entry.base, .end = entry.limit };
                size += kboot.get_n_paging(region, 32 - (VTD_PT_INDEX_BITS * i + sel4.seL4_PageBits));
            }
        }
    }
    return size;
}

/// This function is a simplistic duplication of some of the logic
/// in iospace.c
fn vtd_map_reserved_page(vtd_context_table: [*]vtd_cte_t, context_index: usize, addr: t.paddr_t) void {
    var iopt: [*]vtd_pte_t = undefined;
    // first check for the first page table
    const vtd_context_slot = &vtd_context_table[context_index];
    if (vtd_context_slot.ptr_get_present() == 0) {
        iopt = @ptrFromInt(kboot.it_alloc_paging());
        m.flushCacheRange(@intFromPtr(iopt), sel4.seL4_IOPageTableBits);

        vtd_context_slot.* = vtd_cte_t.new(
            sd.x86KSFirstValidIODomain, // Domain ID
            1, // RMRR Mapping
            sd.x86KSnumIOPTLevels - 2, // Address Width
            hw.pptr_to_paddr(@intFromPtr(iopt)), // Address Space Root
            0, // Translation Type
            1, // Present
        );
        sd.x86KSFirstValidIODomain += 1;
        m.flushCacheRange(@intFromPtr(vtd_context_slot), VTD_CTE_SIZE_BITS);
    } else {
        iopt = @ptrFromInt(hw.paddr_to_pptr(vtd_context_slot.ptr_get_asr()));
    }
    // now recursively find and map page tables
    var i: t.word_t = sd.x86KSnumIOPTLevels;
    while (i != 0) {
        i -= 1;
        // If we are still looking up bits beyond the 32bit of physical
        // that we support then we select entry 0 in the current PT
        const iopt_index = if (32 <= VTD_PT_INDEX_BITS * i + sel4.seL4_PageBits)
            0
        else
            ((addr >> sel4.seL4_PageBits) >> @intCast(VTD_PT_INDEX_BITS * i)) & t.MASK(VTD_PT_INDEX_BITS);
        const vtd_pte_slot = &iopt[iopt_index];
        if (i == 0) {
            // Now put the mapping in
            vtd_pte_slot.* = vtd_pte_t.new(addr, 1, 1);
            m.flushCacheRange(@intFromPtr(vtd_pte_slot), VTD_PTE_SIZE_BITS);
        } else {
            if (vtd_pte_slot.ptr_get_write() == 0) {
                iopt = @ptrFromInt(kboot.it_alloc_paging());
                m.flushCacheRange(@intFromPtr(iopt), sel4.seL4_IOPageTableBits);

                vtd_pte_slot.* = vtd_pte_t.new(hw.pptr_to_paddr(@intFromPtr(iopt)), 1, 1);
                m.flushCacheRange(@intFromPtr(vtd_pte_slot), VTD_PTE_SIZE_BITS);
            } else {
                iopt = @ptrFromInt(hw.paddr_to_pptr(vtd_pte_slot.ptr_get_addr()));
            }
        }
    }
}

fn vtd_create_context_table(bus: u8, rmrr_list: *const acpi.acpi_rmrr_list_t) void {
    const vtd_context_table: [*]vtd_cte_t = @ptrFromInt(kboot.it_alloc_paging());

    io.printf("IOMMU: Create VTD context table for PCI bus 0x{x} (pptr=0x{x})\n", .{ bus, @intFromPtr(vtd_context_table) });
    m.flushCacheRange(@intFromPtr(vtd_context_table), VTD_CT_SIZE_BITS);

    sd.x86KSvtdRootTable[bus] = vtd_rte_t.new(
        hw.pptr_to_paddr(@intFromPtr(vtd_context_table)), // Context Table Pointer
        1, // Present
    );
    // map in any RMRR regions
    for (rmrr_list.entries[0..rmrr_list.num]) |entry| {
        if (iospace.vtd_get_root_index(entry.device) == bus) {
            // zeL4: 64 bits, so that a region up to 4 GiB ends (see the
            // file header).
            var addr: t.paddr_t = entry.base;
            while (addr < entry.limit) : (addr += t.BIT(sel4.seL4_PageBits)) {
                vtd_map_reserved_page(vtd_context_table, iospace.vtd_get_context_index(entry.device), addr);
            }
        }
    }
}

fn vtd_enable(cpu_id: t.cpu_id_t) bool {
    var i: drhu_id_t = 0;
    while (i < sd.x86KSnumDrhu) : (i += 1) {
        const pa = hw.pptr_to_paddr(@intFromPtr(sd.x86KSvtdRootTable));

        // Set the Root Table Register
        vtd_write64(i, RTADDR_REG, pa);
        var status = vtd_read32(i, GSTS_REG);
        status |= @as(u32, 1) << SRTP;
        // Set SRTP bit in GCMD_REG
        vtd_write32(i, GCMD_REG, status);

        // Wait for SRTP operation to complete by polling
        // RTPS bit from GSTS_REG
        while ((vtd_read32(i, GSTS_REG) >> RTPS) & 1 == 0) {}
    }

    // Globally invalidate context cache of all IOMMUs
    invalidate_context_cache();

    // Globally invalidate IOTLB of all IOMMUs
    invalidate_iotlb();

    i = 0;
    while (i < sd.x86KSnumDrhu) : (i += 1) {
        const data: u32 = hw.int_iommu;
        var addr: u32 = @truncate(apic.apic_get_base_paddr());
        if (addr == 0) return false;
        addr |= cpu_id << 12;

        vtd_process_faults(i);
        vtd_write32(i, FECTL_REG, 0);
        vtd_write32(i, FEDATA_REG, data);
        vtd_write32(i, FEADDR_REG, addr);
        vtd_write32(i, FEUADDR_REG, 0);
        var status = vtd_read32(i, GSTS_REG);
        status |= @as(u32, 1) << WBF;
        // flush IOMMU write buffer
        vtd_write32(i, GCMD_REG, status);
        while ((vtd_read32(i, GSTS_REG) >> WBFS) & 1 != 0) {}

        io.printf("IOMMU 0x{x}: enabling...", .{i});

        status = vtd_read32(i, GSTS_REG);
        status |= @as(u32, 1) << TE;
        // Enable the DMA translation by setting TE bit in GCMD_REG
        vtd_write32(i, GCMD_REG, status);

        // Wait for Translation Enable operation to complete by polling
        // TES bit from GSTS_REG
        while ((vtd_read32(i, GSTS_REG) >> TES) & 1 == 0) {}

        io.printf(" enabled\n", .{});
    }
    return true;
}

/// initialise the number of IOPTs
pub fn vtd_init_num_iopts(num_drhu: u32) bool {
    sd.x86KSnumDrhu = num_drhu;
    sd.x86KSFirstValidIODomain = 0;

    if (sd.x86KSnumDrhu == 0) return true;

    var aw_bitmask: u32 = 0xffffffff;
    // Start the number of domains at 16 bits
    var num_domain_id_bits: u32 = 16;
    var i: drhu_id_t = 0;
    while (i < sd.x86KSnumDrhu) : (i += 1) {
        const bits_supported = 4 + 2 * (vtd_read32(i, CAP_REG) & 7);
        aw_bitmask &= vtd_read32(i, CAP_REG) >> SAGAW;
        io.printf("IOMMU 0x{x}: {d}-bit domain IDs supported\n", .{ i, bits_supported });
        if (bits_supported < num_domain_id_bits) num_domain_id_bits = bits_supported;
    }

    sd.x86KSnumIODomainIDBits = num_domain_id_bits;
    var max_num_iopt_levels: u32 = undefined;
    if (aw_bitmask & SAGAW_6_LEVEL != 0) {
        max_num_iopt_levels = 6;
    } else if (aw_bitmask & SAGAW_5_LEVEL != 0) {
        max_num_iopt_levels = 5;
    } else if (aw_bitmask & SAGAW_4_LEVEL != 0) {
        max_num_iopt_levels = 4;
    } else if (aw_bitmask & SAGAW_3_LEVEL != 0) {
        max_num_iopt_levels = 3;
    } else if (aw_bitmask & SAGAW_2_LEVEL != 0) {
        max_num_iopt_levels = 2;
    } else {
        io.printf("IOMMU: mismatch of supported number of PT levels between IOMMUs\n", .{});
        return false;
    }

    if (aw_bitmask & SAGAW_3_LEVEL != 0) {
        sd.x86KSnumIOPTLevels = 3;
    } else if (aw_bitmask & SAGAW_4_LEVEL != 0) {
        sd.x86KSnumIOPTLevels = 4;
    } else if (aw_bitmask & SAGAW_5_LEVEL != 0) {
        sd.x86KSnumIOPTLevels = 5;
    } else if (aw_bitmask & SAGAW_6_LEVEL != 0) {
        sd.x86KSnumIOPTLevels = 6;
    } else if (aw_bitmask & SAGAW_2_LEVEL != 0) {
        sd.x86KSnumIOPTLevels = 2;
    } else {
        io.printf("IOMMU: mismatch of supported number of PT levels between IOMMUs\n", .{});
        return false;
    }

    io.printf("IOMMU: Using {d} page-table levels (max. supported: {d})\n", .{ sd.x86KSnumIOPTLevels, max_num_iopt_levels });
    return true;
}

pub fn vtd_init(cpu_id: t.cpu_id_t, rmrr_list: *const acpi.acpi_rmrr_list_t) bool {
    if (sd.x86KSnumDrhu == 0) return true;

    var i: drhu_id_t = 0;
    while (i < sd.x86KSnumDrhu) : (i += 1) {
        // Do not support caching mode.
        // Caching Mode can only be set when hardware is being emulated.
        // By default QEMU doesn't set Caching Mode so we disallow it altogether.
        const caching_mode = (vtd_read64(i, CAP_REG) >> CM) & CM_MASK;
        if (caching_mode == 1) {
            io.printf("IOMMU 0x{x}: A Caching Mode of 1 is unsupported\n", .{i});
            return false;
        }
    }

    sd.x86KSvtdRootTable = @ptrFromInt(kboot.it_alloc_paging());
    for (0..N_VTD_CONTEXTS) |bus| vtd_create_context_table(@intCast(bus), rmrr_list);

    m.flushCacheRange(@intFromPtr(sd.x86KSvtdRootTable), VTD_RT_SIZE_BITS);

    if (!vtd_enable(cpu_id)) return false;
    return true;
}

comptime {
    if (!config.iommu) @compileError("intel-vtd.zig is for CONFIG_IOMMU only");
}

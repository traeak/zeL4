// SPDX-License-Identifier: GPL-2.0-only
//
// Ported from seL4 src/plat/pc99/machine/acpi.c and
// include/plat/pc99/plat/machine/acpi.h:
//   Copyright 2014, General Dynamics C4 Systems
//
// ACPI tables are packed and unaligned, so fields are read at the byte
// offsets of upstream's PACKED structs (their sizes are asserted below, as
// upstream's compile_asserts do). Tables are read through the boot page
// tables' 1:1 map of the low 4 GiB (map_temp_boot_page is the identity on
// x86_64).

const std = @import("std");
const config = @import("config");
const t = @import("../../types.zig");
const io = @import("../../machine/io.zig");
const hw = @import("hardware.zig");
const pci = @import("pci.zig");

pub const ACPI_V1_SIZE = 20;
pub const ACPI_V2_SIZE = 36;

// acpi_header_t
const HDR_SIGNATURE = 0;
const HDR_LENGTH = 4;
const HDR_SIZE = 36;
// acpi_rsdp_t
const RSDP_SIGNATURE = 0;
const RSDP_REVISION = 15;
const RSDP_RSDT_ADDRESS = 16;
// acpi_fadt_t: header, 76 reserved bytes, flags
const FADT_FLAGS = HDR_SIZE + 76;
// acpi_madt_t: header, apic_addr, flags; entries follow
const MADT_APIC_ADDR = HDR_SIZE;
const MADT_FLAGS = HDR_SIZE + 4;
const MADT_SIZE = HDR_SIZE + 8;

const MADT_APIC = 0;
const MADT_IOAPIC = 1;
const MADT_ISO = 2;
const MADT_x2APIC = 9;
// acpi_dmar_t: header, host_addr_width, flags, 10 reserved bytes; entries follow
const DMAR_HOST_ADDR_WIDTH = HDR_SIZE;
const DMAR_SIZE = HDR_SIZE + 12;
// acpi_dmar_header_t
const DMAR_ENTRY_TYPE = 0;
const DMAR_ENTRY_LENGTH = 2;
const dmar_header_size = 4;
// DMA Remapping Structure Types
const DMAR_DRHD = 0;
const DMAR_RMRR = 1;
const DMAR_ATSR = 2;
// acpi_dmar_drhd_t: DMA Remapping Hardware unit Definition
const DRHD_REG_BASE = dmar_header_size + 4;
// acpi_dmar_rmrr_t: Reserved Memory Region Reporting structure Definition
const RMRR_REG_BASE = dmar_header_size + 4;
const RMRR_REG_LIMIT = dmar_header_size + 12;
const RMRR_DEVSCOPE_0 = dmar_header_size + 20;
const dmar_rmrr_size = RMRR_DEVSCOPE_0 + dmar_devscope_size;
// acpi_dmar_devscope_t
const DEVSCOPE_TYPE = 0;
const DEVSCOPE_LENGTH = 1;
const DEVSCOPE_START_BUS = 5;
const DEVSCOPE_PATH_0_DEV = 6;
const DEVSCOPE_PATH_0_FUN = 7;
const dmar_devscope_size = 8;
// Entry sizes (sizeof the PACKED structs upstream).
const madt_apic_size = 2 + 6;
const madt_x2apic_size = 2 + 14;
const madt_ioapic_size = 2 + 10;
const madt_iso_size = 2 + 8;

comptime {
    std.debug.assert(RSDP_RSDT_ADDRESS + 4 + 4 + 8 + 1 + 3 == ACPI_V2_SIZE);
    std.debug.assert(FADT_FLAGS + 4 == HDR_SIZE + 80);
}

/// A copy of the RSDP (seL4 acpi_rsdp_t), kept in boot_state.
pub const acpi_rsdp_t = extern struct {
    bytes: [ACPI_V2_SIZE]u8,

    fn revision(r: *const acpi_rsdp_t) u8 {
        return r.bytes[RSDP_REVISION];
    }
    pub fn rsdt_address(r: *const acpi_rsdp_t) u32 {
        return std.mem.readInt(u32, r.bytes[RSDP_RSDT_ADDRESS..][0..4], .little);
    }
};

pub const acpi_rmrr_entry_t = struct {
    device: pci.dev_id_t = 0,
    base: u32 = 0,
    limit: u32 = 0,
};

pub const acpi_rmrr_list_t = struct {
    entries: [config.max_rmrr_entries]acpi_rmrr_entry_t = @splat(.{}),
    num: usize = 0,
};

fn read32(addr: t.word_t) u32 {
    return @as(*align(1) const u32, @ptrFromInt(addr)).*;
}
fn read16(addr: t.word_t) u16 {
    return @as(*align(1) const u16, @ptrFromInt(addr)).*;
}
fn read8(addr: t.word_t) u8 {
    return @as(*const u8, @ptrFromInt(addr)).*;
}
fn bytesAt(addr: t.word_t, len: usize) []const u8 {
    return @as([*]const u8, @ptrFromInt(addr))[0..len];
}

fn acpi_calc_checksum(bytes: []const u8) u8 {
    var sum: u8 = 0;
    for (bytes) |b| sum +%= b;
    return sum;
}

fn acpi_get_rsdp() ?t.word_t {
    var addr: t.word_t = hw.BIOS_PADDR_START;
    while (addr < hw.BIOS_PADDR_END) : (addr += 16) {
        if (std.mem.eql(u8, bytesAt(addr, 8), "RSD PTR ") and acpi_calc_checksum(bytesAt(addr, ACPI_V1_SIZE)) == 0)
            return addr;
    }
    return null;
}

/// upstream acpi_table_init: on x86_64 the table is already reachable
/// through the 1:1 map of the low 4 GiB.
fn acpi_table_init(entry: t.word_t) t.word_t {
    std.debug.assert(entry < t.BIT(32));
    return entry;
}

pub fn acpi_init(rsdp_data: *acpi_rsdp_t) bool {
    const rsdp = acpi_get_rsdp() orelse {
        io.printf("BIOS: No ACPI support detected\n", .{});
        return false;
    };
    io.printf("ACPI: RSDP paddr=0x{x}\n", .{rsdp});
    const mapped = acpi_table_init(rsdp);
    io.printf("ACPI: RSDP vaddr=0x{x}\n", .{mapped});
    @memcpy(&rsdp_data.bytes, bytesAt(mapped, ACPI_V2_SIZE));
    return acpi_validate_rsdp(rsdp_data);
}

pub fn acpi_validate_rsdp(rsdp: *const acpi_rsdp_t) bool {
    if (acpi_calc_checksum(rsdp.bytes[0..ACPI_V1_SIZE]) != 0) {
        io.printf("BIOS: ACPIv1 information corrupt\n", .{});
        return false;
    }
    if (0 < rsdp.revision() and acpi_calc_checksum(&rsdp.bytes) != 0) {
        io.printf("BIOS: ACPIv2 information corrupt\n", .{});
        return false;
    }
    const rsdt: t.word_t = rsdp.rsdt_address();
    io.printf("ACPI: RSDT paddr=0x{x}\n", .{rsdt});
    const rsdt_mapped = acpi_table_init(rsdt);
    io.printf("ACPI: RSDT vaddr=0x{x}\n", .{rsdt_mapped});
    const len = read32(rsdt_mapped + HDR_LENGTH);
    std.debug.assert(0 < len);
    if (acpi_calc_checksum(bytesAt(rsdt_mapped, len)) != 0) {
        io.printf("ACPI: RSDT checksum failure\n", .{});
        return false;
    }
    return true;
}

/// Physical addresses of the tables listed in the RSDT.
fn rsdtEntries(rsdp: *const acpi_rsdp_t) struct { base: t.word_t, count: usize } {
    const rsdt = acpi_table_init(rsdp.rsdt_address());
    const len = read32(rsdt + HDR_LENGTH);
    std.debug.assert(HDR_SIZE <= len);
    return .{ .base = rsdt + HDR_SIZE, .count = (len - HDR_SIZE) / 4 };
}

pub fn acpi_fadt_scan(rsdp: *const acpi_rsdp_t) bool {
    const e = rsdtEntries(rsdp);
    for (0..e.count) |i| {
        const fadt: t.word_t = read32(e.base + i * 4);
        const mapped = acpi_table_init(fadt);
        if (std.mem.eql(u8, bytesAt(mapped + HDR_SIGNATURE, 4), "FACP")) {
            io.printf("ACPI: FADT paddr=0x{x}\n", .{fadt});
            io.printf("ACPI: FADT vaddr=0x{x}\n", .{mapped});
            const flags = read32(mapped + FADT_FLAGS);
            io.printf("ACPI: FADT flags=0x{x}\n", .{flags});
            if (config.use_logical_ids and flags & (1 << 19) != 0) {
                io.printf("system requires apic physical mode\n", .{});
                return false;
            }
        }
    }
    return true;
}

pub fn acpi_dmar_scan(
    rsdp: *const acpi_rsdp_t,
    drhu_list: []t.paddr_t,
    num_drhu: *u32,
    rmrr_list: *acpi_rmrr_list_t,
) void {
    const e = rsdtEntries(rsdp);

    num_drhu.* = 0;
    var rmrr_count: usize = 0;

    for (0..e.count) |count| {
        const acpi_dmar: t.word_t = read32(e.base + count * 4);
        const acpi_dmar_mapped = acpi_table_init(acpi_dmar);

        if (std.mem.eql(u8, bytesAt(acpi_dmar_mapped + HDR_SIGNATURE, 4), "DMAR")) {
            io.printf("ACPI: DMAR paddr=0x{x}\n", .{acpi_dmar});
            io.printf("ACPI: DMAR vaddr=0x{x}\n", .{acpi_dmar_mapped});
            io.printf("ACPI: IOMMU host address width: {d}\n", .{@as(u32, read8(acpi_dmar_mapped + DMAR_HOST_ADDR_WIDTH)) + 1});
            var acpi_dmar_header = acpi_dmar_mapped + DMAR_SIZE;

            while (acpi_dmar_header < acpi_dmar_mapped + read32(acpi_dmar_mapped + HDR_LENGTH)) {
                const length = read16(acpi_dmar_header + DMAR_ENTRY_LENGTH);
                switch (read16(acpi_dmar_header + DMAR_ENTRY_TYPE)) {
                    DMAR_DRHD => {
                        if (num_drhu.* == drhu_list.len) {
                            io.printf("ACPI: too many IOMMUs, disabling IOMMU support\n", .{});
                            // try to increase MAX_NUM_DRHU in config.h
                            num_drhu.* = 0; // report zero IOMMUs
                            return;
                        }
                        const reg_basel = read32(acpi_dmar_header + DRHD_REG_BASE);
                        const reg_baseh = read32(acpi_dmar_header + DRHD_REG_BASE + 4);
                        // check if value fits into uint32_t
                        if (reg_baseh != 0) {
                            io.printf("ACPI: DMAR_DRHD reg_base exceeds 32 bit, disabling IOMMU support\n", .{});
                            // try to make BIOS map it below 4G
                            num_drhu.* = 0; // report zero IOMMUs
                            return;
                        }
                        drhu_list[num_drhu.*] = reg_basel;
                        num_drhu.* += 1;
                    },

                    DMAR_RMRR => {
                        // loop through all device scopes of this RMRR
                        if (read32(acpi_dmar_header + RMRR_REG_BASE + 4) != 0 or
                            read32(acpi_dmar_header + RMRR_REG_LIMIT + 4) != 0)
                        {
                            io.printf("ACPI: RMRR device above 4GiB, disabling IOMMU support\n", .{});
                            num_drhu.* = 0;
                            return;
                        }

                        // As in C, the count wraps for an entry too short to
                        // hold a device scope; every turn then either returns
                        // or uses up an RMRR entry.
                        var i: t.word_t = 0;
                        while (i <= (@as(t.word_t, length) -% dmar_rmrr_size) / dmar_devscope_size) : (i += 1) {
                            const acpi_dmar_devscope = acpi_dmar_header + RMRR_DEVSCOPE_0 + i * dmar_devscope_size;

                            if (read8(acpi_dmar_devscope + DEVSCOPE_TYPE) != 1) {
                                // FIXME - bugzilla bug 170
                                io.printf("ACPI: RMRR device scope: non-PCI-Endpoint-Devices not supported yet, disabling IOMMU support\n", .{});
                                num_drhu.* = 0; // report zero IOMMUs
                                return;
                            }

                            if (dmar_devscope_size < read8(acpi_dmar_devscope + DEVSCOPE_LENGTH)) {
                                // FIXME - bugzilla bug 170
                                io.printf("ACPI: RMRR device scope: devices behind bridges not supported yet, disabling IOMMU support\n", .{});
                                num_drhu.* = 0; // report zero IOMMUs
                                return;
                            }

                            const bus = read8(acpi_dmar_devscope + DEVSCOPE_START_BUS);
                            const dev = read8(acpi_dmar_devscope + DEVSCOPE_PATH_0_DEV);
                            const fun = read8(acpi_dmar_devscope + DEVSCOPE_PATH_0_FUN);
                            const dev_id = pci.get_dev_id(bus, dev, fun);

                            if (rmrr_count == config.max_rmrr_entries) {
                                io.printf("ACPI: Too many RMRR entries, disabling IOMMU support\n", .{});
                                num_drhu.* = 0;
                                return;
                            }
                            io.printf("\tACPI: registering RMRR entry for region for device: bus=0x{x} dev=0x{x} fun=0x{x}\n", .{ bus, dev, fun });

                            rmrr_list.entries[rmrr_count].device = dev_id;
                            rmrr_list.entries[rmrr_count].base = read32(acpi_dmar_header + RMRR_REG_BASE);
                            rmrr_list.entries[rmrr_count].limit = read32(acpi_dmar_header + RMRR_REG_LIMIT);
                            rmrr_count += 1;
                        }
                    },

                    DMAR_ATSR => {
                        // not implemented yet
                    },

                    else => |type_| io.printf("ACPI: Unknown DMA remapping structure type: {x}\n", .{type_}),
                }
                if (length == 0) break; // malformed table; upstream would loop forever
                acpi_dmar_header += length;
            }
        }
    }
    rmrr_list.num = rmrr_count;
    io.printf("ACPI: {d} IOMMUs detected\n", .{num_drhu.*});
}

fn acpi_madt_valid(entry: t.word_t, name: []const u8, expected: u8) bool {
    const len = read8(entry + 1);
    if (len < expected) {
        io.printf("ACPI: BIOS bug, MADT {s} entry size {d} < {d} expected bytes.\n", .{ name, len, expected });
        return false;
    }
    return true;
}

pub fn acpi_madt_scan(
    rsdp: *const acpi_rsdp_t,
    cpu_list: []t.cpu_id_t,
    num_ioapic: *u32,
    ioapic_paddrs: []t.paddr_t,
) u32 {
    var num_cpu: u32 = 0;
    num_ioapic.* = 0;
    const e = rsdtEntries(rsdp);
    for (0..e.count) |i| {
        const madt: t.word_t = read32(e.base + i * 4);
        const mapped = acpi_table_init(madt);
        if (!std.mem.eql(u8, bytesAt(mapped + HDR_SIGNATURE, 4), "APIC")) continue;
        io.printf("ACPI: MADT paddr=0x{x}\n", .{madt});
        io.printf("ACPI: MADT vaddr=0x{x}\n", .{mapped});
        io.printf("ACPI: MADT apic_addr=0x{x}\n", .{read32(mapped + MADT_APIC_ADDR)});
        io.printf("ACPI: MADT flags=0x{x}\n", .{read32(mapped + MADT_FLAGS)});

        const end = mapped + read32(mapped + HDR_LENGTH);
        var entry = mapped + MADT_SIZE;
        while (entry < end) {
            const len = read8(entry + 1);
            switch (read8(entry)) {
                // ACPI lists the boot processor first.
                MADT_APIC => if (acpi_madt_valid(entry, "APIC", madt_apic_size)) {
                    const cpu_id = read8(entry + 3);
                    const flags = read32(entry + 4);
                    if (flags == 1) {
                        io.printf("ACPI: MADT_APIC apic_id=0x{x}\n", .{cpu_id});
                        if (num_cpu == config.max_num_nodes) {
                            io.printf("ACPI: Not recording this APIC, only support {d}\n", .{config.max_num_nodes});
                        } else {
                            cpu_list[num_cpu] = cpu_id;
                            num_cpu += 1;
                        }
                    }
                },
                MADT_x2APIC => if (acpi_madt_valid(entry, "x2APIC", madt_x2apic_size)) {
                    const cpu_id = read32(entry + 4);
                    const flags = read32(entry + 8);
                    if (flags == 1) {
                        io.printf("ACPI: MADT_x2APIC apic_id=0x{x}\n", .{cpu_id});
                        if (num_cpu == config.max_num_nodes) {
                            io.printf("ACPI: Not recording this APIC, only support {d}\n", .{config.max_num_nodes});
                        } else {
                            cpu_list[num_cpu] = cpu_id;
                            num_cpu += 1;
                        }
                    }
                },
                MADT_IOAPIC => if (acpi_madt_valid(entry, "IOAPIC", madt_ioapic_size)) {
                    const id = read8(entry + 2);
                    const addr = read32(entry + 4);
                    const gsib = read32(entry + 8);
                    io.printf("ACPI: MADT_IOAPIC ioapic_id={d} ioapic_addr=0x{x} gsib={d}\n", .{ id, addr, gsib });
                    if (num_ioapic.* == config.max_num_ioapic) {
                        io.printf("ACPI: Not recording this IOAPIC, only support {d}\n", .{config.max_num_ioapic});
                    } else {
                        ioapic_paddrs[num_ioapic.*] = addr;
                        num_ioapic.* += 1;
                    }
                },
                MADT_ISO => if (acpi_madt_valid(entry, "ISO", madt_iso_size)) {
                    io.printf("ACPI: MADT_ISO bus={d} source={d} gsi=0x{x}{x:0>2} flags=0x{x}\n", .{
                        read8(entry + 2), read8(entry + 3), read16(entry + 6), read16(entry + 4), read16(entry + 8),
                    });
                },
                else => {},
            }
            if (len == 0) break; // malformed table; upstream would loop forever
            entry += len;
        }
    }
    io.printf("ACPI: {d} CPU(s) detected\n", .{num_cpu});
    return num_cpu;
}

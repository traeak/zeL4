// SPDX-License-Identifier: GPL-2.0-only
//
// Ported from seL4 src/kernel/boot.c and include/kernel/boot.h:
//   Copyright 2014, General Dynamics C4 Systems
//
// M2 scope: the reserved-region list. Free memory, the bootinfo frame and the
// root task's objects come with M3.

const std = @import("std");
const config = @import("config");
const t = @import("../types.zig");
const io = @import("../machine/io.zig");

pub const MAX_NUM_FREEMEM_REG = 16;
/// Upstream: MAX_NUM_FREEMEM_REG + CONFIG_MAX_NUM_IOAPIC + MAX_NUM_DRHU + 2.
/// MAX_NUM_DRHU is 0 here (no IOMMU support yet).
pub const MAX_NUM_RESV_REG = MAX_NUM_FREEMEM_REG + config.max_num_ioapic + 0 + 2;

pub const ndks_boot_t = struct {
    reserved: [MAX_NUM_RESV_REG]t.p_region_t = undefined,
    resv_count: t.word_t = 0,
};

pub var ndks_boot: ndks_boot_t = .{};

fn merge_regions() void {
    // Walk through reserved regions and see if any can be merged.
    var top: t.word_t = 0;
    var i: t.word_t = 1;
    while (i < ndks_boot.resv_count) : (i += 1) {
        if (ndks_boot.reserved[top].end == ndks_boot.reserved[i].start) {
            ndks_boot.reserved[top].end = ndks_boot.reserved[i].end;
        } else {
            top += 1;
            ndks_boot.reserved[top] = ndks_boot.reserved[i];
        }
    }
    ndks_boot.resv_count = if (ndks_boot.resv_count > 0) top + 1 else 0;
}

pub fn reserve_region(reg: t.p_region_t) bool {
    std.debug.assert(reg.start <= reg.end);
    if (reg.start == reg.end) return true;

    // Keep the regions in order.
    var i: t.word_t = 0;
    while (i < ndks_boot.resv_count) : (i += 1) {
        // Try to merge the region into an existing one.
        if (ndks_boot.reserved[i].start == reg.end) {
            ndks_boot.reserved[i].start = reg.start;
            merge_regions();
            return true;
        }
        if (ndks_boot.reserved[i].end == reg.start) {
            ndks_boot.reserved[i].end = reg.end;
            merge_regions();
            return true;
        }
        // Otherwise find where it goes.
        if (ndks_boot.reserved[i].start > reg.end) {
            if (ndks_boot.resv_count + 1 >= MAX_NUM_RESV_REG) {
                io.printf("Can't mark region 0x{x}-0x{x} as reserved, try increasing MAX_NUM_RESV_REG (currently {d})\n", .{ reg.start, reg.end, MAX_NUM_RESV_REG });
                return false;
            }
            var j = ndks_boot.resv_count;
            while (j > i) : (j -= 1) ndks_boot.reserved[j] = ndks_boot.reserved[j - 1];
            ndks_boot.reserved[i] = reg;
            ndks_boot.resv_count += 1;
            return true;
        }
    }
    if (i + 1 == MAX_NUM_RESV_REG) {
        io.printf("Can't mark region 0x{x}-0x{x} as reserved, try increasing MAX_NUM_RESV_REG (currently {d})\n", .{ reg.start, reg.end, MAX_NUM_RESV_REG });
        return false;
    }
    ndks_boot.reserved[i] = reg;
    ndks_boot.resv_count += 1;
    return true;
}

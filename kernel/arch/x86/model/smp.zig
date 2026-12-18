// SPDX-License-Identifier: GPL-2.0-only
//
// Node index to APIC ID (SMP only). Ported from seL4
// include/arch/x86/arch/model/smp.h and src/arch/x86/model/statedata.c
// (cpu_mapping):
//   Copyright 2020, Data61, CSIRO (ABN 41 687 119 230)
//
// start_boot_aps fills cpu_mapping. CONFIG_USE_LOGICAL_IDS is not ported.

const config = @import("config");
const t = @import("../../../types.zig");
const smp = @import("../64/model/smp.zig");

pub const cpu_id_mapping_t = extern struct {
    index_to_cpu_id: [config.max_num_nodes]smp.cpu_id_t,
};

pub var cpu_mapping: cpu_id_mapping_t = .{ .index_to_cpu_id = @splat(0) };

pub inline fn cpuIndexToID(index: t.word_t) smp.cpu_id_t {
    return cpu_mapping.index_to_cpu_id[index];
}

pub inline fn getCurrentCPUID() smp.cpu_id_t {
    return cpu_mapping.index_to_cpu_id[smp.getCurrentCPUIndex()];
}

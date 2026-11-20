// SPDX-License-Identifier: GPL-2.0-only
//
// TSC frequency. Ported from seL4 src/plat/pc99/machine/hardware.c:
//   Copyright 2014, General Dynamics C4 Systems

const config = @import("config");
const io = @import("../../machine/io.zig");
const m = @import("../../arch/x86/machine.zig");
const cpuid = @import("../../arch/x86/machine/cpu_identification.zig");
const pit = @import("pit.zig");

const TSC_FREQ_RETRIES = 10;

const IA32_PREFETCHER_COMPATIBLE_FAMILIES_ID = 0x06;
const NEHALEM_1_MODEL_ID = 0x1E;
const NEHALEM_2_MODEL_ID = 0x1A;
const NEHALEM_3_MODEL_ID = 0x2E;
const SANDY_BRIDGE_1_MODEL_ID = 0x2A;
const SANDY_BRIDGE_2_MODEL_ID = 0x2D;
const HASWELL_1_MODEL_ID = 0x3C;
const HASWELL_2_MODEL_ID = 0x3F;
const HASWELL_3_MODEL_ID = 0x45;
const HASWELL_4_MODEL_ID = 0x46;
const IVY_BRIDGE_1_MODEL_ID = 0x9A;
const IVY_BRIDGE_2_MODEL_ID = 0x3E;
const IVY_BRIDGE_3_MODEL_ID = 0x3A;
const BROADWELL_2_MODEL_ID = 0x56;
const BROADWELL_3_MODEL_ID = 0x4F;
const BROADWELL_4_MODEL_ID = 0x47;
const BROADWELL_5_MODEL_ID = 0x3D;
const SKYLAKE_1_MODEL_ID = 0x4E;
const SKYLAKE_2_MODEL_ID = 0x5E;

/// TSC ticks per millisecond, measured against the PIT. The measurement is
/// repeated until the ticks in one PIT wraparound (~50 ms) fit in 32 bits,
/// which an emulator does not always guarantee.
fn measure_tsc_khz() u32 {
    var i: u32 = 0;
    while (i < TSC_FREQ_RETRIES) : (i += 1) {
        const old_ticks = m.x86_rdtsc();
        // measure how many tsc cycles pass while PIT wraps around
        pit.pit_wait_wraparound();
        const new_ticks = m.x86_rdtsc();
        const diff = new_ticks -% old_ticks;
        if (@as(u32, @truncate(diff)) == diff and old_ticks < new_ticks) {
            return @as(u32, @truncate(diff)) / pit.PIT_WRAPAROUND_MS;
        }
        io.printf("warning: TSC frequency too high ({d} retries remaining)\n", .{TSC_FREQ_RETRIES - i - 1});
    }
    @panic("TSC frequency too high");
}

/// The TSC frequency in MHz.
pub fn tsc_init() u32 {
    if (0 < config.pc99_tsc_frequency) return @intCast(config.pc99_tsc_frequency / 1000000);

    const model_info = cpuid.x86_cpuid_get_model_info();
    const valid_models = [_]u8{
        NEHALEM_1_MODEL_ID,      NEHALEM_2_MODEL_ID,      NEHALEM_3_MODEL_ID,
        SANDY_BRIDGE_1_MODEL_ID, SANDY_BRIDGE_2_MODEL_ID, HASWELL_1_MODEL_ID,
        HASWELL_2_MODEL_ID,      HASWELL_3_MODEL_ID,      HASWELL_4_MODEL_ID,
        IVY_BRIDGE_1_MODEL_ID,   IVY_BRIDGE_2_MODEL_ID,   IVY_BRIDGE_3_MODEL_ID,
        // BROADWELL_1_MODEL_ID is an Atom that doesn't support the MSR
        BROADWELL_2_MODEL_ID,    BROADWELL_3_MODEL_ID,    BROADWELL_4_MODEL_ID,
        BROADWELL_5_MODEL_ID,    SKYLAKE_1_MODEL_ID,      SKYLAKE_2_MODEL_ID,
    };

    // try to read the frequency from the platform info MSR
    if (model_info.family == IA32_PREFETCHER_COMPATIBLE_FAMILIES_ID) {
        for (valid_models) |model| {
            if (model_info.model == model) {
                // Under some environments such as KVM this MSR GP faults
                // even though it should be there, hence the safe read.
                const info = m.x86_rdmsr_safe(m.IA32_PLATFORM_INFO_MSR);
                if (info.success) {
                    const ratio: u32 = (@as(u32, @truncate(info.value)) & 0xFF00) >> 8;
                    // Ignore hardware that claims a tsc frequency of zero
                    if (ratio != 0) {
                        // Convert to MHz
                        if (model == NEHALEM_1_MODEL_ID or model == NEHALEM_2_MODEL_ID or model == NEHALEM_3_MODEL_ID) {
                            return ratio * 13333 / 100;
                        }
                        return ratio * 100;
                    }
                }
                // We found the matching model, no point continuing.
                break;
            }
        }
    }

    // otherwise use the pit to find out the tsc freq
    pit.pit_init();
    // wait for pit to wraparound
    pit.pit_wait_wraparound();
    // count tsc ticks per ms
    const tsc_khz = measure_tsc_khz();
    // finally, return mhz
    return tsc_khz / 1000;
}

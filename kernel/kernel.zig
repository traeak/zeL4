// SPDX-License-Identifier: GPL-2.0-only
//
// zeL4 kernel root: pulls in every part of the kernel and defines the
// symbols the assembly entry points need.

const std = @import("std");
pub const config = @import("config");
const io = @import("machine/io.zig");
const machine = @import("arch/x86/machine.zig");
const boot_sys = @import("arch/x86/kernel/boot_sys.zig");

comptime {
    _ = @import("arch/x86/64/head.zig");
    _ = @import("arch/x86/64/traps.zig");
    _ = @import("arch/x86/64/c_traps.zig");
    _ = @import("machine/stack.zig");
    _ = boot_sys;
}

/// Zig analyses only what is reachable. Ported functions that nothing calls
/// yet (they wait for the code of a later milestone) would otherwise go
/// unchecked, so reference every declaration of every kernel file.
const all_files = .{
    @import("api/failures.zig"),
    @import("api/faults.zig"),
    @import("api/sel4.zig"),
    @import("api/syscall.zig"),
    @import("arch/x86/64/c_traps.zig"),
    @import("arch/x86/64/machine/registerset.zig"),
    @import("arch/x86/64/object/objecttype.zig"),
    @import("arch/x86/64/traps.zig"),
    @import("arch/x86/api/faults.zig"),
    @import("arch/x86/kernel/apic.zig"),
    @import("arch/x86/kernel/boot.zig"),
    @import("arch/x86/kernel/boot_sys.zig"),
    @import("arch/x86/kernel/cmdline.zig"),
    @import("arch/x86/kernel/multiboot2.zig"),
    @import("arch/x86/kernel/elf.zig"),
    @import("arch/x86/kernel/thread.zig"),
    @import("arch/x86/kernel/vspace.zig"),
    @import("arch/x86/machine.zig"),
    @import("arch/x86/machine/cpu_identification.zig"),
    @import("arch/x86/machine/fpu.zig"),
    @import("arch/x86/machine/registerset.zig"),
    @import("arch/x86/model/statedata.zig"),
    @import("arch/x86/object/interrupt.zig"),
    @import("arch/x86/object/ioport.zig"),
    @import("arch/x86/object/objecttype.zig"),
    @import("arch/x86/object/tcb.zig"),
    @import("fastpath/fastpath.zig"),
    @import("kernel/boot.zig"),
    @import("kernel/cspace.zig"),
    @import("kernel/faulthandler.zig"),
    @import("kernel/thread.zig"),
    @import("machine/fpu.zig"),
    @import("machine/io.zig"),
    @import("machine/registerset.zig"),
    @import("machine/stack.zig"),
    @import("model/preemption.zig"),
    @import("model/statedata.zig"),
    @import("object/cnode.zig"),
    @import("object/domain.zig"),
    @import("object/endpoint.zig"),
    @import("object/interrupt.zig"),
    @import("object/notification.zig"),
    @import("object/objecttype.zig"),
    @import("object/structures.zig"),
    @import("object/tcb.zig"),
    @import("object/untyped.zig"),
    @import("plat/pc99/acpi.zig"),
    @import("plat/pc99/fbcon.zig"),
    @import("plat/pc99/font.zig"),
    @import("plat/pc99/hardware.zig"),
    @import("plat/pc99/interrupt.zig"),
    @import("plat/pc99/ioapic.zig"),
    @import("plat/pc99/pci.zig"),
    @import("plat/pc99/pic.zig"),
    @import("plat/pc99/pit.zig"),
    @import("plat/pc99/plat.zig"),
    @import("plat/pc99/tsc.zig"),
    @import("types.zig"),
};

/// Files that only the SMP configuration uses.
const smp_files = if (config.enable_smp_support) .{
    @import("arch/x86/64/model/smp.zig"),
    @import("arch/x86/64/smp/ipi.zig"),
    @import("model/smp.zig"),
    @import("arch/x86/kernel/smp_sys.zig"),
    @import("arch/x86/kernel/tlb_bitmap.zig"),
    @import("arch/x86/model/smp.zig"),
    @import("arch/x86/smp/ipi.zig"),
    @import("smp/ipi.zig"),
    @import("smp/lock.zig"),
} else .{};

/// Files that only the IOMMU configuration uses.
const iommu_files = if (config.iommu) .{
    @import("arch/x86/object/iospace.zig"),
    @import("plat/pc99/intel-vtd.zig"),
    @import("plat/pc99/amd-vi.zig"),
} else .{};

comptime {
    @setEvalBranchQuota(100000);
    for (all_files ++ smp_files ++ iommu_files) |file| {
        for (std.meta.declarations(file)) |name| {
            const T = @TypeOf(@field(file, name));
            switch (@typeInfo(T)) {
                .@"fn" => |f| if (!f.is_generic) {
                    _ = &@field(file, name);
                },
                else => {},
            }
        }
    }
}

pub const panic = std.debug.FullPanic(io.panicHandler);

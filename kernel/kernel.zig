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
    @import("api/sel4.zig"),
    @import("api/syscall.zig"),
    @import("arch/x86/64/c_traps.zig"),
    @import("arch/x86/64/traps.zig"),
    @import("arch/x86/kernel/apic.zig"),
    @import("arch/x86/kernel/boot.zig"),
    @import("arch/x86/kernel/boot_sys.zig"),
    @import("arch/x86/kernel/cmdline.zig"),
    @import("arch/x86/kernel/elf.zig"),
    @import("arch/x86/kernel/thread.zig"),
    @import("arch/x86/kernel/vspace.zig"),
    @import("arch/x86/machine.zig"),
    @import("arch/x86/machine/cpu_identification.zig"),
    @import("arch/x86/machine/fpu.zig"),
    @import("arch/x86/model/statedata.zig"),
    @import("kernel/boot.zig"),
    @import("kernel/cspace.zig"),
    @import("kernel/thread.zig"),
    @import("machine/fpu.zig"),
    @import("machine/io.zig"),
    @import("machine/stack.zig"),
    @import("model/statedata.zig"),
    @import("object/cnode.zig"),
    @import("object/interrupt.zig"),
    @import("object/objecttype.zig"),
    @import("object/structures.zig"),
    @import("object/tcb.zig"),
    @import("plat/pc99/acpi.zig"),
    @import("plat/pc99/hardware.zig"),
    @import("plat/pc99/interrupt.zig"),
    @import("plat/pc99/ioapic.zig"),
    @import("plat/pc99/pic.zig"),
    @import("plat/pc99/pit.zig"),
    @import("plat/pc99/plat.zig"),
    @import("plat/pc99/tsc.zig"),
    @import("types.zig"),
};

comptime {
    for (all_files) |file| {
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

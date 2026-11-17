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

pub const panic = std.debug.FullPanic(io.panicHandler);

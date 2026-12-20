// SPDX-License-Identifier: BSD-2-Clause
//
// The IPC fastpath check that only zeL4 passes (`zig build test-fastpath`):
// registers written to a thread that waits in an IPC. See fastpath.zig and
// PLAN.md, "IPC fastpath".

const c = @import("common.zig");
const rt = @import("rt");

pub const panic = rt.panic;

comptime {
    _ = rt; // links in rt's _start
}

pub const rt_stack_size: usize = 1024 * 1024;

pub fn main(bi: *const c.BootInfo) void {
    c.bi = bi;
    c.findUntyped();
    @import("fastpath.zig").runRegs();
    if (c.failures == 0) c.print("ZEL4-REGS-OK\n", .{});
}

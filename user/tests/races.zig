// SPDX-License-Identifier: BSD-2-Clause
//
// The root task of test-races-smp: checks of races between cores that zeL4
// fixes and the reference kernel has (PLAN.md, M8 steps 7 and 8). Only zeL4
// runs it; the rest of the tests are in main.zig.

const c = @import("common.zig");
const rt = @import("rt");

pub const panic = rt.panic;

comptime {
    _ = rt; // links in rt's _start
}

/// As main.zig's.
pub const rt_stack_size: usize = 1024 * 1024;

pub fn main(bi: *const c.BootInfo) void {
    c.bi = bi;
    c.findUntyped();
    @import("smp.zig").races();
    c.print("ZEL4-RACES-END failures={d}\n", .{c.failures});
    if (c.failures == 0) c.print("ZEL4-RACES-OK\n", .{});
}

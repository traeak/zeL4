// SPDX-License-Identifier: BSD-2-Clause
//
// M4 kernel tests: a root task that exercises system calls and object
// invocations and prints every result, so its output can be compared line
// for line between zeL4 and the reference kernel (`zig build test-bootlog`).
//
// Output must not depend on timing or on which kernel runs it:
// - Objects come from an untyped above 16 MiB, whose address is the same on
//   both kernels (the RAM untypeds below 8 MiB differ, see PLAN.md M3).
// - Slots are fixed offsets in the root CNode, not taken from the bootinfo.
// - Threads are ordered by priority and blocking, never by the timer, and
//   only the root task prints while more than one thread is runnable (on
//   several cores: see smp.zig).

const c = @import("common.zig");
const rt = @import("rt");
const print = c.print;

pub const panic = rt.panic;

comptime {
    _ = rt; // links in rt's _start
}

/// Debug builds give every temporary its own stack slot, and the test
/// functions have hundreds of message temporaries.
pub const rt_stack_size: usize = 1024 * 1024;

pub fn main(bi: *const c.BootInfo) void {
    print("ZEL4-TESTS-BEGIN\n", .{});
    c.bi = bi;
    c.findUntyped();

    @import("cnode.zig").run();
    @import("threads.zig").run();
    @import("ipc.zig").run();
    @import("vspace.zig").run();
    @import("io.zig").run();
    @import("hostile.zig").run();
    if (@import("sel4").types.CONFIG_ENABLE_SMP_SUPPORT) @import("smp.zig").run();
    if (@import("sel4").types.CONFIG_IOMMU) @import("iommu.zig").run();

    @import("fastpath.zig").run();

    print("ZEL4-TESTS-END failures={d}\n", .{c.failures});
    if (c.failures == 0) print("ZEL4-TESTS-OK\n", .{});
}

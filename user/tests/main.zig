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
//   only the root task prints while more than one thread is runnable.

const std = @import("std");
const sel4 = @import("sel4.zig");
const c = @import("common.zig");
const print = c.print;

pub fn panic(msg: []const u8, _: ?*std.builtin.StackTrace, _: ?usize) noreturn {
    print("tests panic: {s}\n", .{msg});
    sel4.halt();
}

// ---- entry ----

var root_tls: sel4.Tls = undefined;

export fn _start() callconv(.naked) noreturn {
    asm volatile (
        \\leaq stack+1048576(%%rip), %%rsp
        \\call %[main:P]
        \\ud2
        :
        : [main] "X" (&main),
    );
}

export var stack: [1024 * 1024]u8 align(16) = undefined;

fn main(bi: *const c.BootInfo) callconv(.c) noreturn {
    root_tls = .{ .ipc_buffer = bi.ipcBuffer };
    sel4.setTls(&root_tls);
    print("ZEL4-TESTS-BEGIN\n", .{});
    c.bi = bi;
    c.findUntyped();

    @import("cnode.zig").run();
    @import("threads.zig").run();
    @import("ipc.zig").run();
    @import("vspace.zig").run();
    @import("io.zig").run();
    @import("hostile.zig").run();

    print("ZEL4-TESTS-END failures={d}\n", .{c.failures});
    if (c.failures == 0) print("ZEL4-TESTS-OK\n", .{});
    sel4.halt();
}

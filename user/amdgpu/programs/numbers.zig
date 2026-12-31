// SPDX-License-Identifier: BSD-2-Clause
//
// M19 step 3: a program for the card in Zig. Each thread writes a number of its own, which depends on one
// that the program is given, to its word of a buffer. For groups of 64 threads.

const std = @import("std");

pub const panic = std.debug.no_panic;

export fn numbers(out: [*]addrspace(.global) volatile u32, seed: u32) callconv(.amdgcn_kernel) void {
    const i = @workGroupId(0) * 64 + @workItemId(0);
    out[i] = (i +% seed) *% 0x9e37_79b9;
}

// SPDX-License-Identifier: GPL-2.0-only
//
// The kernel stacks, one per node (seL4 kernel_stack_alloc), an overflow
// canary and a high-water measurement: boot_sys paints the unused part of node 0's stack with a
// pattern on entry, and highWater() finds the deepest byte that no longer
// holds it. The kernel's top-level page table may lie directly below the
// stack, so an overflow must never go unnoticed: checkCanary() runs on every
// kernel exit.

const config = @import("config");

pub const size = 1 << config.kernel_stack_bits;
const pattern: u8 = 0xa5;

pub export var kernel_stack_alloc: [config.max_num_nodes][size]u8 align(size) = undefined;

/// Fill the stack below the current stack pointer (less a margin for this
/// function's own frame) with the pattern.
pub fn paint(node: usize) void {
    const sp = asm volatile ("movq %%rsp, %[sp]"
        : [sp] "=r" (-> usize),
    );
    const bottom = @intFromPtr(&kernel_stack_alloc[node]);
    const limit = sp - 256;
    if (limit <= bottom or bottom + size < sp) return;
    @memset(kernel_stack_alloc[node][0 .. limit - bottom], pattern);
    setCanary(node);
}

pub fn highWater(node: usize) usize {
    for (kernel_stack_alloc[node][canary_words * 8 ..], canary_words * 8..) |b, i| {
        if (b != pattern) return size - i;
    }
    return 0;
}

const canary_words = 4;
const canary: u64 = 0x5e14_57ac_cafe_f00d;

/// Fill the lowest words of the stack with the canary. Called by paint().
fn setCanary(node: usize) void {
    const words: *[canary_words]u64 = @ptrCast(&kernel_stack_alloc[node]);
    words.* = @splat(canary);
}

/// Halt if anything has written to the bottom of the stack.
pub fn checkCanary(node: usize) void {
    const words: *const [canary_words]u64 = @ptrCast(&kernel_stack_alloc[node]);
    for (words) |w| if (w != canary) @panic("kernel stack overflow");
}

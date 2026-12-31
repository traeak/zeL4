// SPDX-License-Identifier: BSD-2-Clause
//
// M19 step 4: work for all of the card's units. Each thread makes a number in many rounds; then the 64 of a group mix
// theirs in six stages, by memory that the group shares, with a barrier in each, after which each number
// depends on all 64. The same source runs on the CPU, one thread after another. Whole numbers only.

const builtin = @import("builtin");
const std = @import("std");

pub const panic = std.debug.no_panic;

/// Threads in a group, and stages: two to the power of these are the threads.
pub const group = 64;
pub const stages = 6;

/// What the program is given.
pub const Arguments = extern struct { out: u64, units: u64, seed: u32, rounds: u32 };

/// What thread `number` of all begins with.
pub fn begin(number: u32, seed: u32, rounds: u32) u32 {
    var x = number +% seed;
    for (0..rounds) |_| {
        x ^= x << 13;
        x ^= x >> 17;
        x ^= x << 5;
        x +%= number *% 0x9e37_79b9 | 1;
    }
    return x;
}

/// Whose number thread `i` of a group takes in a stage.
pub fn partner(i: u32, stage: u32) u32 {
    return i ^ @as(u32, 1) << @intCast(stage);
}

/// What it makes of its own and that.
pub fn mix(i: u32, stage: u32, own: u32, other: u32) u32 {
    return (own ^ std.math.rotl(u32, other, 7 + stage)) *% 0x85eb_ca6b +% (i << 8 | stage);
}

/// A whole group on the CPU.
pub fn onCpu(number: u32, seed: u32, rounds: u32) [group]u32 {
    var x: [group]u32 = undefined;
    for (&x, 0..) |*own, i| own.* = begin(number * group + @as(u32, @intCast(i)), seed, rounds);
    for (0..stages) |s| {
        const old = x;
        for (&x, 0..) |*own, j| {
            const i: u32 = @intCast(j);
            own.* = mix(i, @intCast(s), old[i], old[partner(i, @intCast(s))]);
        }
    }
    return x;
}

/// Two, by turns: what is written in one stage is still read by others when the next is written.
var shared: [2][group]u32 addrspace(.shared) = undefined;

/// All that the group's threads wrote is there, and all threads are here.
inline fn barrier() void {
    asm volatile (
        \\s_waitcnt 0
        \\s_waitcnt_vscnt null, 0
        \\s_barrier
        ::: .{ .memory = true });
}

fn onCard(out: [*]addrspace(.global) volatile u32, units: [*]addrspace(.global) volatile u32, seed: u32, rounds: u32) callconv(.amdgcn_kernel) void {
    const i = @workItemId(0);
    const number = @workGroupId(0) * group + i;
    var x = begin(number, seed, rounds);
    const p: *addrspace(.shared) volatile [2][group]u32 = &shared;
    inline for (0..stages) |s| {
        p[s % 2][i] = x;
        barrier();
        x = mix(i, s, x, p[s % 2][partner(i, s)]);
    }
    out[number] = x;
    // Where the group ran, which only the card knows.
    if (i == 0) units[@workGroupId(0)] = asm volatile ("s_getreg_b32 %[to], hwreg(HW_REG_HW_ID1)"
        : [to] "=s" (-> u32),
    );
}

comptime {
    if (builtin.cpu.arch == .amdgcn) @export(&onCard, .{ .name = "mix" });
}

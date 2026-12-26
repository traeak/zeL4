// SPDX-License-Identifier: BSD-2-Clause
//
// M18: a file for QEMU's shared memory device, which user/amdgpu takes for a card if it
// is built for that: registers that hold what the card's hold, and memory with the
// table in it. Both are only memory, so nothing in it reacts. tools/amd-parts writes it.

const std = @import("std");
const card = @import("card.zig");
const discovery = @import("discovery.zig");

pub const memory_at = 32 << 20;
pub const memory_len = 32 << 20;
pub const len = memory_at + memory_len;

pub fn fill(file: []u8) void {
    @memset(file, 0);
    put(file, 4 * card.register.ready, 1 << 31);
    put(file, 4 * card.register.memory_size, memory_len >> 20);
    const table: discovery.Made = .init(&discovery.navi24);
    @memcpy(file[len - discovery.from_end ..][0..table.bytes.len], &table.bytes);
}

fn put(file: []u8, at: usize, v: u32) void {
    std.mem.writeInt(u32, file[at..][0..4], v, .little);
}

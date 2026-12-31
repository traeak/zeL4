// SPDX-License-Identifier: BSD-2-Clause
//
// M18: what tools use of user/amdgpu. Has host tests, those of its files.

pub const card = @import("card.zig");
pub const compute = @import("compute.zig");
pub const discovery = @import("discovery.zig");
pub const firmware = @import("firmware.zig");
pub const state = @import("state.zig");
pub const paging = @import("paging.zig");
pub const pretend = @import("pretend.zig");
pub const program = @import("program.zig");
pub const psp = @import("psp.zig");
pub const sdma = @import("sdma.zig");
pub const vbios = @import("vbios.zig");
pub const work = @import("work.zig");

test {
    _ = card;
    _ = compute;
    _ = discovery;
    _ = firmware;
    _ = state;
    _ = paging;
    _ = program;
    _ = psp;
    _ = sdma;
    _ = vbios;
    _ = work;
}

test "the file that stands in for a card" {
    const std = @import("std");
    const file = try std.testing.allocator.alignedAlloc(u8, .@"4", pretend.len);
    defer std.testing.allocator.free(file);
    pretend.fill(file);
    const Io = struct {
        words: []const u32,
        pub fn read(io: @This(), register: u32) u32 {
            return io.words[register];
        }
        pub fn write(_: @This(), _: u32, _: u32) !void {
            return error.TestUnexpectedResult;
        }
        pub fn memory(io: @This(), at: u64, len: usize) ?[*]const volatile u32 {
            return if (pretend.memory_len < at + len) null else io.words[(pretend.memory_at + at) / 4 ..].ptr;
        }
        pub fn wait(_: @This()) void {}
    };
    var room: [discovery.max_len]u8 align(4) = undefined;
    const io: Io = .{ .words = @ptrCast(file) };
    const found = try card.readTable(io, .read(io), &room);
    var parts: [64]discovery.Part = undefined;
    // The digest of what Linux lists on `weak-agent`.
    try std.testing.expectEqual(@as(u32, 0x7a93afd3), discovery.digest(try discovery.parse(found.bytes, &parts)));
}

// SPDX-License-Identifier: BSD-2-Clause
//
// Host tests of user/proc (zig build test): the ELF reader, on images
// made by the tests and on the child image user/spawn embeds.

const std = @import("std");
const elf = @import("elf.zig");

test {
    _ = elf;
}

test "the spawn child's image" {
    const bytes = @embedFile("spawn_child_elf");
    const img = try elf.parse(bytes);
    // Text, read-only data, data (with the TLS image) and bss, as
    // user/user.ld lays them out from 4 MiB.
    try std.testing.expect(3 <= img.count);
    try std.testing.expectEqual(@as(u64, 0x400000), img.segments()[0].vaddr);
    try std.testing.expectEqual(elf.PF_R | elf.PF_X, img.segments()[0].flags);
    var writable: usize = 0;
    for (img.segments()) |s| {
        if (s.flags & elf.PF_W != 0) writable += 1;
        // Writable segments are not executable, executable ones not writable.
        try std.testing.expect(s.flags & (elf.PF_W | elf.PF_X) != elf.PF_W | elf.PF_X);
    }
    try std.testing.expect(1 <= writable);
    // Cut anywhere in its headers or segments, it is refused.
    for ([_]usize{ 3, 63, 64 + 55, img.segments()[0].offset + 10 }) |n| {
        if (elf.parse(bytes[0..n])) |_| return error.TestExpectedError else |_| {}
    }
}

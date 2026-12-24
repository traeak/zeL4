// SPDX-License-Identifier: BSD-2-Clause
//
// Writes the image of the disk that user/disk reads and writes in QEMU
// (user/disk/pattern.zig says what is on it).
//
// Usage: diskimg <output-file>

const std = @import("std");
const pattern = @import("pattern");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 2) {
        std.debug.print("usage: diskimg <output-file>\n", .{});
        std.process.exit(2);
    }
    const image = try arena.alloc(u8, pattern.sectors * pattern.sector);
    for (image, 0..) |*x, i| x.* = pattern.byteAt(i / pattern.sector, i % pattern.sector);
    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = args[1], .data = image });
}

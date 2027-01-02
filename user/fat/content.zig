// SPDX-License-Identifier: BSD-2-Clause
//
// What is in the file systems that tools/diskimg/files.zig writes (M22), for that, for
// tools/fat-check, and for those who read them in QEMU.

const std = @import("std");

pub const File = struct {
    path: []const u8,
    size: u32,
    /// Its clusters are not beside each other, but every third one at most.
    spread: bool = false,
    /// Its clusters' numbers don't fit in 16 bits, where there are that many.
    far: bool = false,
};

/// 255 letters, the most there can be.
const longest = blk: {
    var name: [255]u8 = undefined;
    for (&name, 0..) |*x, i| x.* = "a name as long as they can be "[i % 30];
    // No name ends in a space.
    name[254] = 'x';
    break :blk name;
};

/// No two have the same content, nor does a file have the same sector twice.
pub const files = [_]File{
    .{ .path = "README.TXT", .size = 700 },
    // Small letters in a short name need no long one.
    .{ .path = "hello.txt", .size = 13 },
    .{ .path = "MIXED.txt", .size = 512 },
    .{ .path = "empty", .size = 0 },
    .{ .path = "one byte", .size = 1 },
    .{ .path = "a cluster or two.bin", .size = 4096 },
    .{ .path = "and a byte.bin", .size = 4097 },
    .{ .path = "big.bin", .size = 1_500_000 },
    .{ .path = "in pieces.bin", .size = 300_001, .spread = true },
    .{ .path = "thirteen.long", .size = 30 },
    .{ .path = "fourteen.lengt", .size = 31 },
    .{ .path = "Grüße 😀.txt", .size = 99 },
    .{ .path = &longest, .size = 255 },
    .{ .path = "zel4/a program.elf", .size = 200_000, .spread = true },
    .{ .path = "zel4/deep/er/and/deeper still/file", .size = 5000, .far = true },
    .{ .path = "EFI/BOOT/BOOTX64.EFI", .size = 2048 },
};
/// Empty folders, and one with so many files, called "file 0" and so on, each as long
/// as its number.
pub const empty_folder = "nothing in here";
pub const many_folder = "many";
pub const many = 300;

/// Another for each file: what `byteAt` needs.
pub fn seedOf(path: []const u8) u64 {
    return std.hash.Wyhash.hash(0, path);
}

pub fn byteAt(seed: u64, offset: u64) u8 {
    return @truncate(eightAt(seed, offset) >> @intCast(8 * (offset % 8)));
}

/// How many of these, which are to be a file's from that byte on, are others.
pub fn wrongIn(seed: u64, offset: u64, bytes: []const volatile u8) u64 {
    var n: u64 = 0;
    var eight = eightAt(seed, offset) >> @intCast(8 * (offset % 8));
    for (bytes, offset..) |x, i| {
        if (i % 8 == 0) eight = eightAt(seed, i);
        n += @intFromBool(x != @as(u8, @truncate(eight)));
        eight >>= 8;
    }
    return n;
}

fn eightAt(seed: u64, offset: u64) u64 {
    var x = seed +% (offset / 8) *% 0x9e37_79b9_7f4a_7c15;
    x ^= x >> 29;
    x *%= 0xbf58_476d_1ce4_e5b9;
    x ^= x >> 32;
    return x;
}

// ---- the disk ----

pub const Part = struct { first: u64, count: u64, name: []const u8 };
/// FAT32 with a sector in a cluster, as on the machine; one that is not FAT; and FAT16,
/// with four.
pub const parts = [3]Part{
    .{ .first = 2048, .count = 64 * 2048, .name = "EFI" },
    .{ .first = 2048 + 64 * 2048, .count = 2048, .name = "not FAT" },
    .{ .first = 2048 + 65 * 2048, .count = 32 * 2048, .name = "Daten für später" },
};
pub const disk_sectors = 99 * 2048;

test "wrongIn and byteAt agree, from any byte on" {
    const seed = seedOf("big.bin");
    for (0..20) |from| for (0..40) |len| {
        var bytes: [40]u8 = undefined;
        for (bytes[0..len], from..) |*x, i| x.* = byteAt(seed, i);
        try std.testing.expectEqual(0, wrongIn(seed, from, bytes[0..len]));
        for (0..len) |i| {
            bytes[i] ^= 1;
            try std.testing.expectEqual(1, wrongIn(seed, from, bytes[0..len]));
            bytes[i] ^= 1;
        }
        // What is read from another place is wrong nearly everywhere.
        if (len == 40) try std.testing.expect(20 < wrongIn(seed, from + 1, &bytes));
    };
}

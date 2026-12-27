// SPDX-License-Identifier: BSD-2-Clause
//
// usage: amd-firmware <directory>
//
// M18 step 2: takes AMD's firmware files (tools/ref/amd-firmware.sh) apart with the reader
// of user/amdgpu, and fails unless their versions and pieces are those below.

const std = @import("std");
const firmware = @import("amdgpu").firmware;

const Want = struct {
    kind: firmware.Kind,
    /// What Linux reported on `weak-agent`, which has the card, on 2026-12-26, in
    /// /sys/class/drm/card0/device/fw_version; for `ta`, that of `asd`.
    version: u32,
    /// Name, place in the file, length: from the headers, read by hand.
    pieces: []const struct { firmware.Name, usize, usize },
};

const files = [_]Want{
    .{ .kind = .sos, .version = 0x00300909, .pieces = &.{ .{ .sys, 0x100, 0x1c790 }, .{ .sos, 0x1c890, 0x14350 }, .{ .toc, 0x30be0, 0x600 }, .{ .kdb, 0x311e0, 0xf20 }, .{ .spl, 0x32100, 0x3a0 } } },
    .{ .kind = .ta, .version = 0x21000115, .pieces = &.{ .{ .asd, 0x100, 0x33100 }, .{ .hdcp, 0x33200, 0x7100 }, .{ .dtm, 0x3a300, 0x2100 }, .{ .rap, 0x3c400, 0x3100 } } },
    .{ .kind = .smc, .version = 0x00492500, .pieces = &.{.{ .smc, 0x100, 0x3b200 }} },
    .{ .kind = .rlc, .version = 0x24, .pieces = &.{ .{ .rlc_list_cntl, 0x6300, 0x250 }, .{ .rlc_list_gpm, 0x6550, 0x600 }, .{ .rlc_list_srm, 0x6b50, 0x47d8 }, .{ .rlc_iram, 0xb328, 0x10200 }, .{ .rlc_dram, 0x1b528, 0x4200 }, .{ .tap_delays, 0x1f728, 0x300 }, .{ .tap_delays_se0, 0x1fa28, 0x380 }, .{ .rlc, 0x100, 0x6200 } } },
    .{ .kind = .pfp, .version = 0x6d, .pieces = &.{.{ .pfp, 0x100, 0x40400 }} },
    .{ .kind = .me, .version = 0x40, .pieces = &.{.{ .me, 0x100, 0x40400 }} },
    .{ .kind = .ce, .version = 0x25, .pieces = &.{.{ .ce, 0x100, 0x40380 }} },
    .{ .kind = .mec, .version = 0x86, .pieces = &.{ .{ .mec, 0x100, 0x41300 }, .{ .mec_table, 0x41400, 0x380 } } },
    .{ .kind = .mec2, .version = 0x86, .pieces = &.{ .{ .mec2, 0x100, 0x41300 }, .{ .mec2_table, 0x41400, 0x380 } } },
    .{ .kind = .sdma, .version = 0x27, .pieces = &.{.{ .sdma, 0x100, 0x8400 }} },
    .{ .kind = .dmcub, .version = 0x02020022, .pieces = &.{.{ .dmcub, 0x100, 0x1bc74 }} },
    .{ .kind = .vcn, .version = 0x04121015, .pieces = &.{.{ .vcn, 0x100, 0x8e110 }} },
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    const args = try init.minimal.args.toSlice(gpa);
    if (args.len != 2) return error.Usage;
    var buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buf);
    const w = &stdout.interface;
    const dir = try std.Io.Dir.cwd().openDir(init.io, args[1], .{});
    var wrong: usize = 0;
    for (files) |want| {
        const name = try std.fmt.allocPrint(gpa, "beige_goby_{t}.bin", .{want.kind});
        const bytes = try dir.readFileAlloc(init.io, name, gpa, .limited(1 << 20));
        var room: [firmware.max_pieces]firmware.Piece = undefined;
        const got = firmware.parse(want.kind, bytes, &room) catch |e| {
            try w.print("{s}: {t}\n", .{ name, e });
            wrong += 1;
            continue;
        };
        try w.print("{s}: version 0x{x}\n", .{ name, got.version });
        for (got.pieces) |p| try w.print("  {t}: at 0x{x}, 0x{x} bytes\n", .{ p.name, place(bytes, p), p.bytes.len });
        if (!same(want, bytes, got)) {
            try w.print("  not as expected\n", .{});
            wrong += 1;
        }
    }
    try w.print("{d} files, {d} wrong\n", .{ files.len, wrong });
    try w.flush();
    if (wrong != 0) std.process.exit(1);
}

fn place(file: []const u8, p: firmware.Piece) usize {
    return @intFromPtr(p.bytes.ptr) - @intFromPtr(file.ptr);
}

fn same(want: Want, file: []const u8, got: firmware.File) bool {
    if (got.version != want.version or got.pieces.len != want.pieces.len) return false;
    for (want.pieces, got.pieces) |a, b| {
        if (a[0] != b.name or a[1] != place(file, b) or a[2] != b.bytes.len) return false;
    }
    return true;
}

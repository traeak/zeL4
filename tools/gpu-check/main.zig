// SPDX-License-Identifier: BSD-2-Clause
//
// Compare the GPUs that user/vulkan lists with those the host has: each that is on
// PCI is one of /sys/class/drm, with the same vendor and device, and there is at
// least one. The host may have more, without a driver for Vulkan. One that is a
// program on the processor is in no list of the host's.
//
// Usage: gpu-check <serial log> </sys/class/drm>

const std = @import("std");

const Id = struct { vendor: u32, device: u32 };

/// The root task's: a line with their number, and then a line for each.
fn parse(gpa: std.mem.Allocator, text: []const u8) ![]Id {
    var lines = std.mem.splitScalar(u8, text, '\n');
    const n = while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "GPUs: ")) break try std.fmt.parseInt(usize, std.mem.trim(u8, line["GPUs: ".len..], " \r"), 10);
    } else return error.NoList;
    var list: std.ArrayList(Id) = .empty;
    for (0..n) |_| {
        // GPU 1002:743f discrete "AMD Radeon RX 6400 (RADV NAVI24)"
        var w = std.mem.tokenizeAny(u8, lines.next() orelse return error.CutShort, " :\r");
        if (!std.mem.eql(u8, w.next() orelse "", "GPU")) return error.CutShort;
        const id: Id = .{
            .vendor = try std.fmt.parseInt(u32, w.next() orelse return error.BadLine, 16),
            .device = try std.fmt.parseInt(u32, w.next() orelse return error.BadLine, 16),
        };
        if (!std.mem.eql(u8, w.next() orelse return error.BadLine, "processor")) try list.append(gpa, id);
    }
    return list.items;
}

/// How many of ours the host has not. Two that are the same have to be there twice.
fn missing(ours: []const Id, host: []const Id) usize {
    var n: usize = 0;
    for (ours, 0..) |id, i| {
        const want = count(ours[0 .. i + 1], id);
        n += @intFromBool(count(host, id) < want);
    }
    return n;
}

fn count(list: []const Id, id: Id) usize {
    var n: usize = 0;
    for (list) |x| n += @intFromBool(std.meta.eql(x, id));
    return n;
}

/// A file with a number such as 0x1002.
fn number(io: std.Io, dir: std.Io.Dir, path: []const u8) !u32 {
    var room: [32]u8 = undefined;
    const text = std.mem.trim(u8, try dir.readFile(io, path, &room), " \n");
    return std.fmt.parseInt(u32, text, 0);
}

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 3) {
        std.debug.print("usage: gpu-check <serial log> </sys/class/drm>\n", .{});
        return 2;
    }
    const ours = try parse(arena, try std.Io.Dir.cwd().readFileAlloc(io, args[1], arena, .limited(16 << 20)));

    // One GPU has several names there, of which renderD<n> is the one that programs
    // draw with.
    var host: std.ArrayList(Id) = .empty;
    var dir = try std.Io.Dir.cwd().openDir(io, args[2], .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |e| {
        if (!std.mem.startsWith(u8, e.name, "renderD")) continue;
        // One that is not on PCI has no such files.
        const vendor = number(io, dir, try std.fmt.allocPrint(arena, "{s}/device/vendor", .{e.name})) catch continue;
        const device = try number(io, dir, try std.fmt.allocPrint(arena, "{s}/device/device", .{e.name}));
        try host.append(arena, .{ .vendor = vendor, .device = device });
    }

    const bad = missing(ours, host.items);
    if (ours.len == 0 or bad != 0) {
        std.debug.print("gpu-check: FAIL\nlisted:\n", .{});
        for (ours) |id| std.debug.print("  {x:0>4}:{x:0>4}\n", .{ id.vendor, id.device });
        std.debug.print("the host has:\n", .{});
        for (host.items) |id| std.debug.print("  {x:0>4}:{x:0>4}\n", .{ id.vendor, id.device });
        return 1;
    }
    std.debug.print("gpu-check: PASS, {d} of the host's {d}\n", .{ ours.len, host.items.len });
    return 0;
}

test "the root task's list" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const list = try parse(a, "x\r\nGPUs: 3\r\n  GPU 1002:743f discrete \"A: B\"\r\n  GPU 10005:0000 processor \"C\"\r\n  GPU 10de:2504 discrete \"D\"\r\ny\r\n");
    try std.testing.expectEqualSlices(Id, &.{ .{ .vendor = 0x1002, .device = 0x743f }, .{ .vendor = 0x10de, .device = 0x2504 } }, list);
    try std.testing.expectEqual(0, (try parse(a, "GPUs: 0\n")).len);
    try std.testing.expectError(error.NoList, parse(a, "GPU 1002:743f discrete\n"));
    try std.testing.expectError(error.CutShort, parse(a, "GPUs: 1\n"));
    try std.testing.expectError(error.CutShort, parse(a, "GPUs: 1\nno answer\n"));
    try std.testing.expectError(error.BadLine, parse(a, "GPUs: 1\n  GPU 1002\n"));
}

test "what the host does not have" {
    const x: Id = .{ .vendor = 1, .device = 2 };
    const y: Id = .{ .vendor = 1, .device = 3 };
    const z: Id = .{ .vendor = 2, .device = 2 };
    try std.testing.expectEqual(0, missing(&.{ x, y }, &.{ y, z, x }));
    try std.testing.expectEqual(1, missing(&.{ x, x }, &.{ x, y }));
    try std.testing.expectEqual(0, missing(&.{ x, x }, &.{ x, x }));
    try std.testing.expectEqual(1, missing(&.{z}, &.{ x, y }));
    try std.testing.expectEqual(1, missing(&.{x}, &.{}));
}

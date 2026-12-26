// SPDX-License-Identifier: BSD-2-Clause
//
// usage: amd-parts [directory]
//        amd-parts --pretend <file>
//
// M18: the parts of this machine's AMD cards as Linux lists them, in the lines that
// user/amdgpu prints, and their digest, to compare a photo of that with. Linux
// has them in /sys/class/drm/card<n>/device/ip_discovery, which needs no root.
// The second form writes what user/amdgpu takes for a card in QEMU.

const std = @import("std");
const amdgpu = @import("amdgpu");
const discovery = amdgpu.discovery;
const pretend = amdgpu.pretend;

pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    const args = try init.minimal.args.toSlice(gpa);
    if (args.len == 3 and std.mem.eql(u8, args[1], "--pretend")) {
        const data = try gpa.alloc(u8, pretend.len);
        pretend.fill(data);
        return std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = args[2], .data = data });
    }
    var buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buf);
    const w = &stdout.interface;
    const drm = try std.Io.Dir.cwd().openDir(init.io, if (1 < args.len) args[1] else "/sys/class/drm", .{});
    var cards: usize = 0;
    for (0..16) |n| {
        const path = try std.fmt.allocPrint(gpa, "card{d}/device/ip_discovery/die", .{n});
        const dies = drm.openDir(init.io, path, .{ .iterate = true }) catch |e| switch (e) {
            error.FileNotFound, error.NotDir => continue,
            else => return e,
        };
        cards += 1;
        const parts = try list(init.io, gpa, dies);
        for (parts) |p| try p.write(w);
        try w.print("card{d}: {d} parts, digest 0x{x:0>8}\n", .{ n, parts.len, discovery.digest(parts) });
    }
    if (cards == 0) try w.writeAll("no card with a list of its parts\n");
    try w.flush();
}

/// <die>/<number>/<instance>/{major,minor,revision,base_addr}, and the same
/// again by names instead of numbers.
fn list(io: std.Io, gpa: std.mem.Allocator, dies: std.Io.Dir) ![]discovery.Part {
    var parts: std.ArrayList(discovery.Part) = .empty;
    for (try numbers(io, gpa, dies)) |d| {
        const die = try open(io, dies, d);
        for (try numbers(io, gpa, die)) |id| {
            const part = try open(io, die, id);
            for (try numbers(io, gpa, part)) |instance| {
                const dir = try open(io, part, instance);
                var bases: std.ArrayList(u8) = .empty;
                var it = std.mem.tokenizeAny(u8, try dir.readFileAlloc(io, "base_addr", gpa, .limited(4096)), " \n");
                while (it.next()) |word| {
                    var le: [4]u8 = undefined;
                    std.mem.writeInt(u32, &le, try std.fmt.parseInt(u32, word, 0), .little);
                    try bases.appendSlice(gpa, &le);
                }
                try parts.append(gpa, .{
                    .id = id,
                    .instance = @intCast(instance),
                    .version = .{ try number(io, gpa, dir, "major"), try number(io, gpa, dir, "minor"), try number(io, gpa, dir, "revision") },
                    .harvested = false,
                    .bases = bases.items,
                });
            }
        }
    }
    return parts.items;
}

fn open(io: std.Io, dir: std.Io.Dir, n: u16) !std.Io.Dir {
    var buf: [8]u8 = undefined;
    return dir.openDir(io, try std.fmt.bufPrint(&buf, "{d}", .{n}), .{ .iterate = true });
}

fn number(io: std.Io, gpa: std.mem.Allocator, dir: std.Io.Dir, name: []const u8) !u8 {
    return std.fmt.parseInt(u8, std.mem.trim(u8, try dir.readFileAlloc(io, name, gpa, .limited(4096)), " \n"), 0);
}

/// The entries that are numbers, in their order.
fn numbers(io: std.Io, gpa: std.mem.Allocator, dir: std.Io.Dir) ![]u16 {
    var found: std.ArrayList(u16) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |e| try found.append(gpa, std.fmt.parseInt(u16, e.name, 10) catch continue);
    std.mem.sort(u16, found.items, {}, std.sort.asc(u16));
    return found.items;
}

test "a list in files" {
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    for (discovery.navi24) |p| {
        const path = try std.fmt.allocPrint(gpa, "0/{d}/{d}", .{ p[0], p[1] });
        try tmp.dir.createDirPath(io, path);
        const dir = try tmp.dir.openDir(io, path, .{});
        for ([_][]const u8{ "major", "minor", "revision" }, p[2]) |name, v| try dir.writeFile(io, .{ .sub_path = name, .data = try std.fmt.allocPrint(gpa, "{d}\n", .{v}) });
        var text: std.ArrayList(u8) = .empty;
        for (p[3]) |b| try text.print(gpa, "0x{X:0>8}\n", .{b});
        try dir.writeFile(io, .{ .sub_path = "base_addr", .data = text.items });
    }
    try tmp.dir.createDirPath(io, "0/GC/0");
    const made: discovery.Made = .init(&discovery.navi24);
    var room: [64]discovery.Part = undefined;
    const want = try discovery.parse(&made.bytes, &room);
    const got = try list(io, gpa, tmp.dir);
    try std.testing.expectEqual(want.len, got.len);
    try std.testing.expectEqual(discovery.digest(want), discovery.digest(got));
}

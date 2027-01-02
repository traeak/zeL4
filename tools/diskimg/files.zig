// SPDX-License-Identifier: BSD-2-Clause
//
// Writes the image of a disk with partitions, and files in two of them (M22; what they
// are is in user/fat/content.zig). Other people's programs do as much of it as they can,
// so that not all of what user/gpt and user/fat read is written as they think it is:
// sfdisk makes the table, mkfs.fat the empty file systems, and fsck.fat looks at them
// with the files in. None of them needs to be root for that.
//
// Usage: filesimg <output-file>

const std = @import("std");
const content = @import("content");
const names = @import("fat_name");

const sector = 512;

/// A file or folder, before it is written.
const Node = struct {
    name: []const u8,
    /// Null is a folder.
    data: ?[]const u8 = null,
    spread: bool = false,
    far: bool = false,
    children: std.ArrayList(*Node) = .empty,

    fn child(n: *Node, arena: std.mem.Allocator, name: []const u8) !*Node {
        for (n.children.items) |c| if (std.mem.eql(u8, c.name, name)) return c;
        const c = try arena.create(Node);
        c.* = .{ .name = name };
        try n.children.append(arena, c);
        return c;
    }
};

const Fs = struct {
    arena: std.mem.Allocator,
    image: []u8,
    wide: bool,
    cluster_len: usize,
    tables: usize,
    table: usize,
    table_len: usize,
    root: usize,
    root_len: usize,
    data: usize,
    last: u32,

    fn open(arena: std.mem.Allocator, image: []u8, wide: bool) Fs {
        const table = int(u16, image, 14) * @as(usize, sector);
        const table_len = @as(usize, if (wide) int(u32, image, 36) else int(u16, image, 22)) * sector;
        const root = table + image[16] * table_len;
        const root_len = int(u16, image, 17) * @as(usize, 32);
        const cluster_len = image[13] * @as(usize, sector);
        return .{
            .arena = arena,
            .image = image,
            .wide = wide,
            .cluster_len = cluster_len,
            .tables = image[16],
            .table = table,
            .table_len = table_len,
            .root = root,
            .root_len = root_len,
            .data = root + root_len,
            .last = @intCast((image.len - root - root_len) / cluster_len + 1),
        };
    }

    fn get(fs: Fs, cluster: u32) u32 {
        return if (fs.wide) int(u32, fs.image, fs.table + 4 * cluster) else int(u16, fs.image, fs.table + 2 * cluster);
    }

    fn set(fs: Fs, cluster: u32, to: u32) void {
        for (0..fs.tables) |i| {
            const table = fs.image[fs.table + i * fs.table_len ..];
            if (fs.wide) std.mem.writeInt(u32, table[4 * cluster ..][0..4], to, .little) else std.mem.writeInt(u16, table[2 * cluster ..][0..2], @truncate(to), .little);
        }
    }

    /// The first ones that are free from there on, or every third.
    fn chain(fs: Fs, len: usize, from: u32, spread: bool) ![]u32 {
        const list = try fs.arena.alloc(u32, std.math.divCeil(usize, len, fs.cluster_len) catch unreachable);
        var at = from;
        for (list, 0..) |*c, i| {
            if (spread and i != 0) at += 2;
            while (fs.get(at) != 0) at += 1;
            c.* = at;
            at += 1;
        }
        for (list, 0..) |c, i| fs.set(c, if (i + 1 < list.len) list[i + 1] else 0x0fff_ffff);
        return list;
    }

    fn put(fs: Fs, list: []const u32, bytes: []const u8) void {
        for (list, 0..) |c, i| {
            const rest = bytes[@min(bytes.len, i * fs.cluster_len)..];
            const n = @min(rest.len, fs.cluster_len);
            @memcpy(fs.image[fs.data + (c - 2) * fs.cluster_len ..][0..n], rest[0..n]);
        }
    }

    /// Everything in it, and where it goes: after the volume's name at the root.
    fn folder(fs: Fs, n: *const Node, self: u32, parent: ?u32) anyerror!u32 {
        var shorts: std.ArrayList([11]u8) = .empty;
        var len: usize = if (parent == null) 1 else 2;
        for (n.children.items, 0..) |c, i| {
            const s = try shortOf(c.name, shorts.items);
            try shorts.append(fs.arena, s.letters);
            len += 1 + @as(usize, if (s.long) (try units(fs.arena, c.name)).len / 13 + 1 else 0) + @intFromBool(i == 0);
        }
        const entries = try fs.arena.alloc(u8, 32 * len);
        @memset(entries, 0);
        var first = self;
        var list: []const u32 = &.{};
        if (parent != null or fs.wide) {
            if (parent == null) {
                // mkfs.fat has given it its first cluster.
                const more = try fs.chain(entries.len - fs.cluster_len, 2, false);
                fs.set(self, more[0]);
                list = try std.mem.concat(fs.arena, u32, &.{ &.{self}, more });
            } else list = try fs.chain(entries.len, 2, false);
            first = list[0];
        }
        if (parent) |up| {
            entry(entries[0..32], ".          ", 0, true, first, 0);
            entry(entries[32..64], "..         ", 0, true, up, 0);
        } else {
            const at = if (fs.wide) fs.data + (self - 2) * fs.cluster_len else fs.root;
            @memcpy(entries[0..32], fs.image[at..][0..32]);
        }
        var out: usize = if (parent == null) 32 else 64;
        for (n.children.items, 0..) |c, i| {
            const s = try shortOf(c.name, shorts.items[0..i]);
            if (s.long) {
                const u = try units(fs.arena, c.name);
                const parts: u8 = @intCast((u.len + 12) / 13);
                for (0..parts) |k| {
                    @memcpy(entries[out..][0..32], &names.partOf(u, @intCast(parts - k), names.sumOf(&s.letters)));
                    out += 32;
                }
            }
            var at: u32 = 0;
            if (c.data) |data| {
                if (data.len != 0) {
                    const clusters = try fs.chain(data.len, if (c.far and fs.wide) 0x1_2345 else 2, c.spread);
                    fs.put(clusters, data);
                    at = clusters[0];
                }
            } else at = try fs.folder(c, 0, if (parent == null) 0 else first);
            entry(entries[out..][0..32], &s.letters, s.small, c.data == null, at, if (c.data) |d| @intCast(d.len) else 0);
            out += 32;
            if (i == 0) {
                // One that was deleted.
                entry(entries[out..][0..32], "\xe5ONE    TXT", 0, false, 0, 0);
                out += 32;
            }
        }
        if (parent != null or fs.wide) fs.put(list, entries) else @memcpy(fs.image[fs.root..][0..entries.len], entries);
        return first;
    }
};

fn entry(e: *[32]u8, letters: *const [11]u8, small: u8, is_folder: bool, first: u32, size: u32) void {
    e.* = @splat(0);
    e[0..11].* = letters.*;
    e[11] = if (is_folder) 0x10 else 0x20;
    e[12] = small;
    // Noon on the first day of 2027.
    std.mem.writeInt(u16, e[22..24], 12 << 11, .little);
    std.mem.writeInt(u16, e[24..26], 47 << 9 | 1 << 5 | 1, .little);
    std.mem.writeInt(u16, e[20..22], @truncate(first >> 16), .little);
    std.mem.writeInt(u16, e[26..28], @truncate(first), .little);
    std.mem.writeInt(u32, e[28..32], size, .little);
}

const Short = struct { letters: [11]u8, small: u8 = 0, long: bool = false };

fn shortOf(name: []const u8, taken: []const [11]u8) !Short {
    const dot = std.mem.findScalarLast(u8, name, '.') orelse name.len;
    const parts = [2][]const u8{ name[0..dot], name[@min(dot + 1, name.len)..] };
    var s: Short = .{ .letters = @splat(' ') };
    for (parts, [_]usize{ 0, 8 }, [_]usize{ 8, 3 }, [_]u8{ 0x08, 0x10 }) |part, at, room, bit| {
        var capitals = false;
        var small = false;
        if (room < part.len) s.long = true;
        for (part) |x| switch (x) {
            'A'...'Z' => capitals = true,
            'a'...'z' => small = true,
            '0'...'9', '_', '-' => {},
            else => s.long = true,
        };
        if (capitals and small) s.long = true;
        if (small) s.small |= bit;
        var n: usize = 0;
        for (part) |x| if (n < room and (std.ascii.isAlphanumeric(x) or x == '_' or x == '-')) {
            s.letters[at + n] = std.ascii.toUpper(x);
            n += 1;
        };
    }
    if (!s.long) return s;
    s.small = 0;
    const base = s.letters;
    var number: usize = 1;
    search: while (true) : (number += 1) {
        var room: [8]u8 = undefined;
        const tail = try std.fmt.bufPrint(&room, "~{d}", .{number});
        const used = std.mem.trimEnd(u8, base[0..8], " ").len;
        const at = @min(used, 8 - tail.len);
        s.letters = base;
        @memcpy(s.letters[at..][0..tail.len], tail);
        for (taken) |t| if (std.mem.eql(u8, &t, &s.letters)) continue :search;
        return s;
    }
}

fn units(arena: std.mem.Allocator, name: []const u8) ![]u16 {
    return std.unicode.utf8ToUtf16LeAlloc(arena, name);
}

fn int(comptime T: type, buf: []const u8, at: usize) T {
    return std.mem.readInt(T, buf[at..][0..@sizeOf(T)], .little);
}

fn dataOf(arena: std.mem.Allocator, path: []const u8, size: usize) ![]const u8 {
    const data = try arena.alloc(u8, size);
    const seed = content.seedOf(path);
    for (data, 0..) |*x, i| x.* = content.byteAt(seed, i);
    return data;
}

fn tree(arena: std.mem.Allocator) !*Node {
    const root = try arena.create(Node);
    root.* = .{ .name = "" };
    for (content.files) |f| {
        var at = root;
        var words = std.mem.splitScalar(u8, f.path, '/');
        while (words.next()) |word| at = try at.child(arena, word);
        at.data = try dataOf(arena, f.path, f.size);
        at.spread = f.spread;
        at.far = f.far;
    }
    _ = try root.child(arena, content.empty_folder);
    const many = try root.child(arena, content.many_folder);
    for (0..content.many) |i| {
        const name = try std.fmt.allocPrint(arena, "file {d}", .{i});
        (try many.child(arena, name)).data = try dataOf(arena, name, i);
    }
    return root;
}

/// What is not an administrator's path has no /sbin.
fn run(arena: std.mem.Allocator, io: std.Io, argv: []const []const u8) !void {
    for ([_][]const u8{ "/usr/sbin/", "/sbin/", "/usr/bin/", "/bin/" }) |dir| {
        const whole = try arena.dupe([]const u8, argv);
        whole[0] = try std.mem.concat(arena, u8, &.{ dir, argv[0] });
        const r = std.process.run(arena, io, .{ .argv = whole }) catch |e| switch (e) {
            error.FileNotFound => continue,
            else => return e,
        };
        if (r.term == .exited and r.term.exited == 0) return;
        std.debug.print("filesimg: {s} failed:\n{s}{s}", .{ argv[0], r.stdout, r.stderr });
        return error.ProgramFailed;
    }
    std.debug.print("filesimg: no {s}\n", .{argv[0]});
    return error.NoProgram;
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 2) {
        std.debug.print("usage: filesimg <output-file>\n", .{});
        std.process.exit(2);
    }
    const cwd = std.Io.Dir.cwd();
    const out = try cwd.createFile(io, args[1], .{});
    defer out.close(io);
    try out.setLength(io, content.disk_sectors * sector);

    var script: std.ArrayList(u8) = .empty;
    try script.appendSlice(arena, "label: gpt\nlabel-id: 7A654C34-0022-4000-8000-000000000000\nfirst-lba: 2048\n");
    for (content.parts, 0..) |p, i| try script.print(arena, "start={d}, size={d}, uuid=7A654C34-0022-4000-8000-00000000000{d}, type={s}, name=\"{s}\"\n", .{
        p.first, p.count, i + 1, if (i == 0) "C12A7328-F81F-11D2-BA4B-00A0C93EC93B" else "0FC63DAF-8483-4772-8E79-3D69D8477DE4", p.name,
    });
    const script_path = try std.mem.concat(arena, u8, &.{ args[1], ".sfdisk" });
    try cwd.writeFile(io, .{ .sub_path = script_path, .data = script.items });
    defer cwd.deleteFile(io, script_path) catch {};
    try run(arena, io, &.{ "sh", "-c", "PATH=$PATH:/usr/sbin:/sbin; LC_ALL=C.UTF-8 sfdisk --quiet --no-reread --no-tell-kernel \"$1\" < \"$2\"", "sh", args[1], script_path });

    const root = try tree(arena);
    for ([_]bool{ true, false }, [_]usize{ 0, 2 }) |wide, number| {
        const p = content.parts[number];
        const path = try std.fmt.allocPrint(arena, "{s}.{d}", .{ args[1], number });
        defer cwd.deleteFile(io, path) catch {};
        cwd.deleteFile(io, path) catch {};
        try run(arena, io, &.{
            "mkfs.fat",                                           "--invariant",          "-C", "-F",         if (wide) "32" else "16",
            "-s",                                                 if (wide) "1" else "4", "-n", "ZEL4 FILES", path,
            try std.fmt.allocPrint(arena, "{d}", .{p.count / 2}),
        });
        const image = try cwd.readFileAlloc(io, path, arena, .unlimited);
        const fs: Fs = .open(arena, image, wide);
        _ = try fs.folder(root, if (wide) 2 else 0, null);
        if (wide) {
            // How many are free is written down too.
            var free: u32 = 0;
            for (2..fs.last + 1) |c| free += @intFromBool(fs.get(@intCast(c)) == 0);
            std.mem.writeInt(u32, image[sector * @as(usize, int(u16, image, 48)) + 488 ..][0..4], free, .little);
        }
        try cwd.writeFile(io, .{ .sub_path = path, .data = image });
        try run(arena, io, &.{ "fsck.fat", "-n", path });
        try out.writePositionalAll(io, image, p.first * sector);
    }
    // No zeros in the one that is not FAT.
    try out.writePositionalAll(io, try dataOf(arena, "", content.parts[1].count * sector), content.parts[1].first * sector);
}

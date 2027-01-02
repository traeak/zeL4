// SPDX-License-Identifier: BSD-2-Clause
//
// Reads the disk that tools/diskimg/files.zig writes with user/gpt and user/fat (M22):
// each file has to be what was put there. Then it damages the disk, in ways that are
// told to lead to one error or another, and at random: nothing may panic, go on for
// ever, or ask for a sector outside the partition. What is asked for is looked at here,
// where the sectors come from, and not where user/gpt/sectors.zig looks.
//
// Usage: fat-check <image> [rounds [seed]]
//        fat-check list <image> [first count]
// The second lists the partitions, or the files of the one that begins there, each with
// its size and the checksum of its content: for images that other systems have written.

const std = @import("std");
const gpt = @import("gpt");
const fat = @import("fat");
const sectors = @import("sectors");
const content = @import("content");
const sector = sectors.size;

const Disk = struct {
    image: []u8,
    /// What may be read, in sectors.
    first: u64,
    count: u64,
    /// So many requests, and then it is for ever.
    left: usize = 0,
    wrong: ?[]const u8 = null,
    /// Can't be read.
    unreadable: ?u64 = null,
    seen: ?[]bool = null,

    fn view(d: *Disk) sectors.Sectors {
        const all: sectors.Sectors = .{ .context = d, .readFn = read, .count = d.image.len / sector };
        return all.part(d.first, d.count) catch unreachable;
    }

    fn read(context: *anyopaque, first: u64, into: []u8) error{ReadFailed}!void {
        const d: *Disk = @ptrCast(@alignCast(context));
        const n = into.len / sector;
        if (into.len % sector != 0 or n == 0 or sectors.most < n) return d.no("a request of that length");
        if (first < d.first or d.first + d.count < first + n) return d.no("a sector outside");
        if (d.left == 0) return d.no("no end");
        d.left -= 1;
        for (first..first + n) |s| {
            if (d.unreadable == s) return error.ReadFailed;
            if (d.seen) |seen| seen[s] = true;
        }
        @memcpy(into, d.image[@intCast(first * sector)..][0..into.len]);
    }

    fn no(d: *Disk, what: []const u8) error{ReadFailed} {
        if (d.wrong == null) d.wrong = what;
        return error.ReadFailed;
    }

    /// Before each call to what is tested.
    fn allow(d: *Disk, requests: usize) void {
        d.left = requests;
    }
};

var failures: usize = 0;

fn fail(comptime fmt: []const u8, args: anytype) void {
    std.debug.print("fat-check: " ++ fmt ++ "\n", args);
    failures += 1;
}

const Visit = struct { path: []const u8, entry: fat.Entry };
const Tree = struct {
    list: std.ArrayList(Visit) = .empty,
    /// The first error there was.
    err: ?anyerror = null,
};

/// What `next` may cost at most: a folder as long as any, and its chain.
const for_next = 70000;

fn allowance(v: *const fat.Volume) usize {
    return 4 * @as(usize, v.last) + for_next;
}

/// All there is, folder by folder, without `check` before: folders in themselves end
/// this by the number there may be.
fn walk(arena: std.mem.Allocator, d: *Disk, v: *fat.Volume, most: usize) !Tree {
    var t: Tree = .{};
    var todo: std.ArrayList(struct { path: []const u8, folder: fat.Folder }) = .empty;
    try todo.append(arena, .{ .path = "", .folder = v.rootFolder() });
    var i: usize = 0;
    while (i < todo.items.len) : (i += 1) {
        var f = todo.items[i].folder;
        while (true) {
            d.allow(for_next);
            const e = v.next(&f) catch |err| {
                t.err = t.err orelse err;
                break;
            } orelse break;
            if (t.list.items.len == most) return t;
            const path = if (i == 0) try arena.dupe(u8, e.name.text()) else try std.mem.concat(arena, u8, &.{ todo.items[i].path, "/", e.name.text() });
            try t.list.append(arena, .{ .path = path, .entry = e });
            if (!e.is_folder) continue;
            const folder = e.folder() catch |err| {
                t.err = t.err orelse err;
                continue;
            };
            try todo.append(arena, .{ .path = path, .folder = folder });
        }
    }
    return t;
}

// ---- what was put there ----

fn holds(d: *Disk, v: *fat.Volume, path: []const u8, seed: u64, size: u32, buf: []u8) !void {
    d.allow(for_next * 8);
    const e = v.find(path) catch |err| return fail("{s}: {t}", .{ path, err });
    if (e.is_folder or e.size != size) return fail("{s}: size {d}, not {d}", .{ path, e.size, size });
    // From the start to the end by pieces of several lengths, and here and there.
    for ([_]usize{ buf.len, 16 * sector, 5000, 511 }) |piece| {
        if (piece < 5000 and 100_000 < size) continue;
        var f = e.file();
        var at: u64 = 0;
        while (true) {
            d.allow(allowance(v));
            const n = v.read(&f, at, buf[0..piece]) catch |err| return fail("{s} at {d}: {t}", .{ path, at, err });
            if (n != @min(piece, size - at)) return fail("{s} at {d}: {d} bytes", .{ path, at, n });
            if (!equal(seed, at, buf[0..n])) return fail("{s} at {d}: other bytes", .{ path, at });
            if (n == 0) break;
            at += n;
        }
    }
    if (size == 0) return;
    var f = e.file();
    var random: std.Random.DefaultPrng = .init(size);
    for (0..20) |_| {
        const at = random.random().uintLessThan(u32, size);
        const n = @min(random.random().uintLessThan(usize, 3000), size - at);
        d.allow(allowance(v));
        const got = v.read(&f, at, buf[0..n]) catch |err| return fail("{s} at {d}: {t}", .{ path, at, err });
        if (got != n or !equal(seed, at, buf[0..n])) return fail("{s} at {d}: other bytes", .{ path, at });
    }
}

fn equal(seed: u64, at: u64, bytes: []const u8) bool {
    for (bytes, at..) |x, i| if (x != content.byteAt(seed, i)) return false;
    return true;
}

fn allThere(arena: std.mem.Allocator, d: *Disk, buf: []u8, marks: []u8) !void {
    d.allow(10);
    var v = fat.Volume.open(d.view()) catch |e| return fail("open: {t}", .{e});
    if (v.wide != (d.first == content.parts[0].first)) fail("the other kind of FAT", .{});
    if (!v.clean) fail("not clean", .{});
    d.allow(allowance(&v));
    v.check(marks) catch |e| fail("check: {t}", .{e});
    if (v.check(marks[0 .. v.bitsNeeded() - 1])) |_| fail("check: too few bits are enough", .{}) else |e| if (e != error.NoRoom) fail("check: {t}", .{e});

    // Nothing else, and nothing twice; `holds` looks for each by its name.
    const t = try walk(arena, d, &v, 10000);
    if (t.err) |e| fail("walk: {t}", .{e});
    var folders: usize = 0;
    for (t.list.items, 0..) |a, i| {
        folders += @intFromBool(a.entry.is_folder);
        // The first day of 2027, at noon.
        if (a.entry.day != 47 << 9 | 1 << 5 | 1 or a.entry.time != 12 << 11) fail("{s}: its time", .{a.path});
        for (t.list.items[0..i]) |b| if (std.mem.eql(u8, a.path, b.path)) fail("{s}: twice", .{a.path});
    }
    if (t.list.items.len - folders != content.files.len + content.many) fail("{d} files", .{t.list.items.len - folders});
    for (content.files) |f| {
        for (t.list.items) |a| {
            if (std.mem.eql(u8, a.path, f.path)) break;
        } else fail("{s}: not in its folder", .{f.path});
        try holds(d, &v, f.path, content.seedOf(f.path), f.size, buf);
    }
    for (0..content.many) |i| {
        const name = try std.fmt.allocPrint(arena, "file {d}", .{i});
        try holds(d, &v, try std.fmt.allocPrint(arena, "/{s}//{s}/", .{ content.many_folder, name }), content.seedOf(name), @intCast(i), buf);
    }
    try holds(d, &v, "ZEL4/A Program.ELF", content.seedOf("zel4/a program.elf"), 200_000, buf);

    for ([_]struct { path: []const u8, err: anyerror }{
        .{ .path = "", .err = error.NotFound },
        .{ .path = "/", .err = error.NotFound },
        .{ .path = "no such", .err = error.NotFound },
        .{ .path = "zel4/..", .err = error.NotFound },
        .{ .path = "zel4/.", .err = error.NotFound },
        .{ .path = "ZEL4 FILES", .err = error.NotFound },
        .{ .path = "\xe5one.txt", .err = error.NotFound },
        .{ .path = "one.txt", .err = error.NotFound },
        .{ .path = content.empty_folder ++ "/x", .err = error.NotFound },
        .{ .path = "hello.txt/x", .err = error.NotAFolder },
    }) |c| {
        d.allow(for_next * 8);
        if (v.find(c.path)) |_| fail("\"{s}\" is found", .{c.path}) else |e| if (e != c.err) fail("\"{s}\": {t}", .{ c.path, e });
    }
    // Asked again at its end, a folder is still at its end.
    d.allow(for_next * 8);
    var f = try (try v.find(content.many_folder)).folder();
    var n: usize = 0;
    while (try v.next(&f)) |_| n += 1;
    if (n != content.many or try v.next(&f) != null or try v.next(&f) != null) fail("the end of a folder", .{});

    // What can't be read once is asked for again, and not taken from the buffer.
    const big = try v.find("big.bin");
    for ([_]u64{ d.first + v.table + big.first / @as(u32, if (v.wide) 128 else 256), d.first + v.data + (big.first - 2) * @as(u64, v.per_cluster) }) |bad| {
        v.table_buf.number = null;
        d.unreadable = bad;
        var file = big.file();
        d.allow(allowance(&v));
        if (v.read(&file, 0, buf[0..300_000])) |_| fail("reads what can't be read", .{}) else |e| if (e != error.ReadFailed) fail("can't be read: {t}", .{e});
        d.unreadable = null;
        file = big.file();
        if (try v.read(&file, 0, buf[0..300_000]) != 300_000 or !equal(content.seedOf("big.bin"), 0, buf[0..300_000])) fail("after an error: other bytes", .{});
    }
}

// ---- damage ----

/// Changes, and the bytes that were there.
const Damage = struct {
    image: []u8,
    old: std.ArrayList(struct { at: usize, byte: u8 }) = .empty,
    arena: std.mem.Allocator,

    fn put(x: *Damage, at: usize, bytes: []const u8) !void {
        for (bytes, at..) |byte, i| {
            try x.old.append(x.arena, .{ .at = i, .byte = x.image[i] });
            x.image[i] = byte;
        }
    }

    fn int(x: *Damage, comptime T: type, at: usize, value: T) !void {
        var bytes: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &bytes, value, .little);
        try x.put(at, &bytes);
    }

    fn undo(x: *Damage) void {
        while (x.old.pop()) |o| x.image[o.at] = o.byte;
    }
};

const Which = enum {
    round,
    onto_another,
    begins_in_another,
    same_beginning,
    to_a_free_one,
    to_one,
    to_a_bad_one,
    behind_the_last,
    ends_behind_the_last,
    ends_early,
    shorter_file,
    longer_file,
    longest_file,
    empty_with_clusters,
    without_clusters,
    begins_behind_the_last,
    folder_around_itself,
    folder_goes_round,
    folder_without_clusters,
    folder_ends_in_nothing,
};

fn knownDamage(d: *Disk, x: *Damage, buf: []u8, marks: []u8) !void {
    d.allow(for_next * 8);
    const sound = try fat.Volume.open(d.view());
    const start: usize = @intCast(d.first * sector);
    const Case = struct {
        which: Which,
        check: anyerror,
        /// Reading the file damaged, all of it, or the folder; null if that is well.
        use: ?anyerror,
        path: []const u8 = "big.bin",
    };
    for ([_]Case{
        // Without the whole table nobody sees this, unless the other file is shorter.
        .{ .which = .round, .check = error.Crossed, .use = null },
        .{ .which = .onto_another, .check = error.Crossed, .use = error.BadChain },
        .{ .which = .begins_in_another, .check = error.Crossed, .use = error.BadChain },
        .{ .which = .same_beginning, .check = error.Crossed, .use = null },
        .{ .which = .to_a_free_one, .check = error.BadChain, .use = error.BadChain },
        .{ .which = .to_one, .check = error.BadChain, .use = error.BadChain },
        .{ .which = .to_a_bad_one, .check = error.BadChain, .use = error.BadChain },
        .{ .which = .behind_the_last, .check = error.BadChain, .use = error.BadChain },
        .{ .which = .ends_behind_the_last, .check = error.BadChain, .use = error.BadChain },
        .{ .which = .ends_early, .check = error.BadChain, .use = error.BadChain },
        .{ .which = .shorter_file, .check = error.BadChain, .use = null },
        .{ .which = .longer_file, .check = error.BadChain, .use = error.BadChain },
        .{ .which = .longest_file, .check = error.BadSize, .use = error.BadSize },
        .{ .which = .empty_with_clusters, .check = error.BadSize, .use = null },
        .{ .which = .without_clusters, .check = error.BadSize, .use = error.BadSize },
        .{ .which = .begins_behind_the_last, .check = error.BadChain, .use = error.BadChain },
        .{ .which = .folder_around_itself, .check = error.Crossed, .use = null, .path = "zel4/deep/er" },
        .{ .which = .folder_goes_round, .check = error.Crossed, .use = error.BadFolder, .path = "many" },
        .{ .which = .folder_without_clusters, .check = error.BadFolder, .use = error.BadFolder, .path = "zel4/deep/er" },
        .{ .which = .folder_ends_in_nothing, .check = error.BadChain, .use = error.BadChain, .path = "many" },
    }) |c| {
        defer x.undo();
        var v = sound;
        d.allow(for_next * 8);
        const e = try v.find(c.path);
        const other = try v.find("in pieces.bin");
        // Where its folder says what it is: nothing else has these eleven letters and
        // this cluster.
        const at = for (0..@intCast(d.count * sector / 32)) |i| {
            const raw = d.image[start + 32 * i ..][0..32];
            const first = @as(u32, if (v.wide) std.mem.readInt(u16, raw[20..22], .little) else 0) << 16 | std.mem.readInt(u16, raw[26..28], .little);
            if (first == e.first and std.mem.readInt(u32, raw[28..32], .little) == e.size and (raw[11] == 0x20 or raw[11] == 0x10) and raw[0] != '.' and raw[22] == 0 and raw[23] == 0x60) break start + 32 * i;
        } else return error.NoEntry;
        // A cluster in the middle of each.
        const mid = if (e.is_folder) e.first else entryAt(d, &v, entryAt(d, &v, e.first));
        const other_mid = entryAt(d, &v, entryAt(d, &v, other.first));
        switch (c.which) {
            .round => try setEntry(x, d, &v, mid, e.first),
            .onto_another => try setEntry(x, d, &v, mid, other_mid),
            .begins_in_another => try setFirst(x, &v, at, other_mid),
            .same_beginning => {
                try setFirst(x, &v, at, other.first);
                try x.int(u32, at + 28, other.size);
            },
            .to_a_free_one => try setEntry(x, d, &v, mid, 0),
            .to_one => try setEntry(x, d, &v, mid, 1),
            .to_a_bad_one => try setEntry(x, d, &v, mid, if (v.wide) 0x0fff_fff7 else 0xfff7),
            .behind_the_last => try setEntry(x, d, &v, mid, v.last + 1),
            .ends_behind_the_last => {
                // As long as the file, and with an end: only that cluster is wrong.
                try setEntry(x, d, &v, mid, v.last + 1);
                try setEntry(x, d, &v, v.last + 1, 0x0fff_ffff);
                try x.int(u32, at + 28, 4 * v.per_cluster * sector);
            },
            .ends_early => try setEntry(x, d, &v, mid, 0x0fff_ffff),
            .shorter_file => try x.int(u32, at + 28, e.size - v.per_cluster * sector),
            .longer_file => try x.int(u32, at + 28, e.size + v.per_cluster * sector),
            .longest_file => try x.int(u32, at + 28, 0xffff_ffff),
            .empty_with_clusters => try x.int(u32, at + 28, 0),
            .without_clusters, .folder_without_clusters => try setFirst(x, &v, at, 0),
            .begins_behind_the_last => try setFirst(x, &v, at, v.last + 1),
            .folder_around_itself => try setFirst(x, &v, at, (try v.find("zel4")).first),
            .folder_goes_round => try setEntry(x, d, &v, e.first, e.first),
            .folder_ends_in_nothing => try setEntry(x, d, &v, e.first, 0),
        }
        v = fat.Volume.open(d.view()) catch |err| {
            fail("{t}: open: {t}", .{ c.which, err });
            continue;
        };
        d.allow(allowance(&v));
        if (v.check(marks)) |_| fail("{t}: nothing is noticed", .{c.which}) else |err| if (err != c.check) fail("{t}: {t}, not {t}", .{ c.which, err, c.check });
        const got: anyerror!void = blk: {
            d.allow(allowance(&v));
            const now = v.find(c.path) catch |err| break :blk err;
            if (now.is_folder) {
                var folder = now.folder() catch |err| break :blk err;
                var n: usize = 0;
                while (v.next(&folder) catch |err| break :blk err) |_| : (n += 1) {
                    if (for_next < n) return fail("{t}: a folder without an end", .{c.which});
                }
            } else {
                var f = now.file();
                _ = v.read(&f, 0, buf[0..@min(buf.len, now.size)]) catch |err| break :blk err;
                // The last byte too, in the longest as well.
                if (now.size != 0) _ = v.read(&f, now.size - 1, buf[0..1]) catch |err| break :blk err;
            }
        };
        if (got) |_| {
            if (c.use) |err| fail("{t}: no {t}", .{ c.which, err });
        } else |err| if (c.use == null or c.use.? != err) fail("{t}: {t} while reading", .{ c.which, err });
        if (d.wrong) |w| return fail("{t}: {s}", .{ c.which, w });
    }

    // The first sector.
    const wide = sound.wide;
    {
        // A partition that is shorter than the file system in it.
        var less = d.*;
        less.count -= 1;
        less.allow(10);
        if (fat.Volume.open(less.view())) |_| fail("longer than its partition: it opens", .{}) else |err| if (err != error.BadVolume) fail("longer than its partition: {t}", .{err});
    }
    const B = struct { at: usize, bytes: []const u8, err: anyerror };
    for ([_]B{
        .{ .at = 510, .bytes = "\x00", .err = error.NotFat },
        .{ .at = 0, .bytes = "\x00", .err = error.NotFat },
        .{ .at = 11, .bytes = "\x00\x00", .err = error.NotFat },
        .{ .at = 11, .bytes = "\x01\x02", .err = error.NotFat },
        .{ .at = 11, .bytes = "\x00\x10", .err = error.Unsupported },
        .{ .at = 13, .bytes = "\x00", .err = error.BadVolume },
        .{ .at = 13, .bytes = "\x03", .err = error.BadVolume },
        .{ .at = 13, .bytes = "\x80", .err = error.Unsupported },
        .{ .at = 14, .bytes = "\x00\x00", .err = error.BadVolume },
        .{ .at = 16, .bytes = "\x00", .err = error.BadVolume },
        .{ .at = 16, .bytes = "\xff", .err = error.BadVolume },
        // Tables too short for the clusters, or as long as the disk, or longer.
        .{ .at = if (wide) 36 else 22, .bytes = "\x07\x00", .err = error.BadVolume },
        .{ .at = if (wide) 36 else 22, .bytes = "\xff\xff", .err = error.BadVolume },
        .{ .at = if (wide) 38 else 22, .bytes = "\xff\xff", .err = error.BadVolume },
        // More sectors than the partition, or hardly any.
        .{ .at = 19, .bytes = "\x01\x00", .err = error.BadVolume },
        .{ .at = 34, .bytes = "\xff\xff", .err = error.BadVolume },
    }) |c| {
        defer x.undo();
        // FAT16 has its size in the short field if it is short enough.
        if (c.at == 34 and !wide and std.mem.readInt(u16, d.image[start + 19 ..][0..2], .little) != 0) continue;
        try x.put(start + c.at, c.bytes);
        d.allow(10);
        if (fat.Volume.open(d.view())) |_| fail("byte {d} of the first sector: it opens", .{c.at}) else |err| if (err != c.err) fail("byte {d} of the first sector: {t}, not {t}", .{ c.at, err, c.err });
    }
    if (wide) {
        for ([_]B{
            .{ .at = 44, .bytes = "\x00\x00\x00\x00", .err = error.BadVolume },
            .{ .at = 44, .bytes = "\xff\xff\xff\xff", .err = error.BadVolume },
            .{ .at = 42, .bytes = "\x01", .err = error.Unsupported },
            .{ .at = 40, .bytes = "\x82", .err = error.BadVolume },
        }) |c| {
            defer x.undo();
            try x.put(start + c.at, c.bytes);
            d.allow(10);
            if (fat.Volume.open(d.view())) |_| fail("byte {d} of the first sector: it opens", .{c.at}) else |err| if (err != c.err) fail("byte {d} of the first sector: {t}, not {t}", .{ c.at, err, c.err });
        }
        // The second table alone is in use, and the first one is rubbish.
        defer x.undo();
        try x.put(start + 40, "\x81");
        const len = std.mem.readInt(u32, d.image[start + 36 ..][0..4], .little);
        for (0..64) |i| try x.int(u32, start + @as(usize, @intCast(sound.table + i)) * sector, 0x1234_5678);
        d.allow(10);
        var v = try fat.Volume.open(d.view());
        if (v.table != sound.table + len) fail("not the second table", .{});
        d.allow(allowance(&v));
        v.check(marks) catch |e| fail("the second table: {t}", .{e});
    }
    // In use when the machine was switched off: by Linux, and by the others.
    for ([_]usize{ if (wide) 65 else 37, @as(usize, @intCast(sound.table)) * sector + @as(usize, if (wide) 7 else 3) }, [_]u8{ 1, 0x07 }) |at, byte| {
        defer x.undo();
        try x.put(start + at, &.{byte});
        d.allow(10);
        if ((try fat.Volume.open(d.view())).clean) fail("byte {d}: clean", .{at});
    }
    // A long name's parts change places: the short name is left.
    {
        defer x.undo();
        const at = start + (std.mem.find(u8, d.image[start..][0..@intCast(d.count * sector)], "ALONG~1    ") orelse
            std.mem.find(u8, d.image[start..][0..@intCast(d.count * sector)], "ANAMEA~1   ") orelse return error.NoEntry);
        const a = d.image[at - 32 ..][0..32].*;
        const b = d.image[at - 64 ..][0..32].*;
        try x.put(at - 32, &b);
        try x.put(at - 64, &a);
        d.allow(for_next * 8);
        var v = try fat.Volume.open(d.view());
        try v.check(marks);
        const e = v.find("ANAMEA~1") catch |err| return fail("a long name's parts in another order: {t}", .{err});
        if (e.size != 255) fail("a long name's parts in another order: another file", .{});
    }
}

fn entryAt(d: *const Disk, v: *const fat.Volume, cluster: u32) u32 {
    const at: usize = @intCast((d.first + v.table) * sector);
    return if (v.wide) std.mem.readInt(u32, d.image[at + 4 * cluster ..][0..4], .little) else std.mem.readInt(u16, d.image[at + 2 * cluster ..][0..2], .little);
}

fn setEntry(x: *Damage, d: *const Disk, v: *const fat.Volume, cluster: u32, to: u32) !void {
    const at: usize = @intCast((d.first + v.table) * sector);
    if (v.wide) try x.int(u32, at + 4 * cluster, to) else try x.int(u16, at + 2 * cluster, @truncate(to));
}

fn setFirst(x: *Damage, v: *const fat.Volume, at: usize, to: u32) !void {
    try x.int(u16, at + 26, @truncate(to));
    if (v.wide) try x.int(u16, at + 20, @truncate(to >> 16));
}

// ---- the partitions ----

/// Put both tables' checksums right again.
fn sums(x: *Damage) !void {
    const disk = x.image.len / sector;
    for ([_]usize{ 1, disk - 1 }) |at| {
        const h = at * sector;
        const entries = std.mem.readInt(u64, x.image[h + 72 ..][0..8], .little);
        const len = @as(u64, std.mem.readInt(u32, x.image[h + 80 ..][0..4], .little)) * std.mem.readInt(u32, x.image[h + 84 ..][0..4], .little);
        if (entries < disk and len <= (disk - entries) * sector) {
            try x.int(u32, h + 88, std.hash.Crc32.hash(x.image[@intCast(entries * sector)..][0..@intCast(len)]));
        }
        try x.int(u32, h + 16, 0);
        const header_len = std.mem.readInt(u32, x.image[h + 12 ..][0..4], .little);
        if (header_len <= sector) try x.int(u32, h + 16, std.hash.Crc32.hash(x.image[h..][0..header_len]));
    }
}

fn partitions(d: *Disk, x: *Damage) !void {
    var room: [128]gpt.Partition = undefined;
    // Of each table the header and 32 sectors of entries, and the first sector.
    const requests = 2 * (1 + 256) + 1;
    d.allow(requests);
    const t = gpt.read(d.view(), &room) catch |e| return fail("partitions: {t}", .{e});
    if (t.from_end or t.partitions.len != content.parts.len) return fail("partitions: {d}", .{t.partitions.len});
    for (t.partitions, content.parts, 1..) |p, want, i| {
        var name: [36 * 3]u8 = undefined;
        const len = try std.unicode.utf16LeToUtf8(&name, p.name[0..p.nameLen()]);
        if (p.first != want.first or p.count != want.count or p.number != i or !std.mem.eql(u8, name[0..len], want.name)) fail("partition {d}: {d}, {d}, \"{s}\"", .{ i, p.first, p.count, name[0..len] });
        if (!std.mem.eql(u8, &p.kind, if (i == 1) &gpt.efi_system else &gpt.linux)) fail("partition {d}: {s}", .{ i, &gpt.guid(p.kind) });
        if (!std.mem.startsWith(u8, &gpt.guid(p.id), "7A654C34-0022-4000-8000-00000000000") or p.id[15] != i) fail("partition {d}: {s}", .{ i, &gpt.guid(p.id) });
    }

    const end = x.image.len - sector;
    const Case = struct {
        /// In the table's header, or behind it in its entries.
        at: []const usize,
        bytes: []const u8,
        sums: bool,
        err: ?anyerror,
    };
    for ([_]Case{
        .{ .at = &.{sector + 3}, .bytes = "x", .sums = false, .err = null },
        .{ .at = &.{sector + 40}, .bytes = "x", .sums = false, .err = null },
        .{ .at = &.{2 * sector + 33}, .bytes = "x", .sums = false, .err = null },
        .{ .at = &.{2 * sector + 128 * 127}, .bytes = "x", .sums = false, .err = null },
        .{ .at = &.{ sector + 3, end + 3 }, .bytes = "x", .sums = false, .err = error.NoTable },
        .{ .at = &.{ sector + 12, end + 12 }, .bytes = "\xff\xff\xff\xff", .sums = false, .err = error.NoTable },
        .{ .at = &.{ sector + 12, end + 12 }, .bytes = "\x00\x00", .sums = true, .err = error.NoTable },
        .{ .at = &.{510}, .bytes = "x", .sums = false, .err = error.NoTable },
        .{ .at = &.{446 + 4}, .bytes = "\x83", .sums = false, .err = error.NoTable },
        // Wrong, and with the right checksums.
        .{ .at = &.{ sector + 8, end + 8 }, .bytes = "\x01", .sums = true, .err = error.BadTable },
        .{ .at = &.{ sector + 24, end + 24 }, .bytes = "\x05", .sums = true, .err = error.NoTable },
        .{ .at = &.{ sector + 50, end + 50 }, .bytes = "\x80", .sums = true, .err = error.BadTable },
        .{ .at = &.{ sector + 84, end + 84 }, .bytes = "\x00", .sums = true, .err = error.BadTable },
        .{ .at = &.{ sector + 84, end + 84 }, .bytes = "\x40", .sums = true, .err = error.BadTable },
        .{ .at = &.{ sector + 82, end + 82 }, .bytes = "\xff\xff", .sums = true, .err = error.BadTable },
        .{ .at = &.{ sector + 72, end + 72 }, .bytes = "\xff\xff\xff\xff\xff\xff\xff\xff", .sums = true, .err = error.BadTable },
        // The first one's end is in the second, and before its beginning; it begins in the table.
        .{ .at = &.{2 * sector + 40}, .bytes = "\x00\x08\x02", .sums = true, .err = error.BadTable },
        .{ .at = &.{2 * sector + 40}, .bytes = "\x00\x01\x00", .sums = true, .err = error.BadTable },
        .{ .at = &.{2 * sector + 32}, .bytes = "\x02\x00\x00", .sums = true, .err = error.BadTable },
        // From 0 to the largest number: so many that it is 0 again.
        .{ .at = &.{2 * sector + 32}, .bytes = "\x00\x00\x00\x00\x00\x00\x00\x00\xff\xff\xff\xff\xff\xff\xff\xff", .sums = true, .err = error.BadTable },
        .{ .at = &.{2 * sector + 128 * 2 + 42}, .bytes = "\x7f", .sums = true, .err = error.BadTable },
    }, 0..) |c, i| {
        defer x.undo();
        for (c.at) |at| try x.put(at, c.bytes);
        if (c.sums) try sums(x);
        d.allow(requests);
        if (gpt.read(d.view(), &room)) |got| {
            if (c.err) |e| fail("table {d}: no {t}", .{ i, e }) else if (!got.from_end or got.partitions.len != 3) fail("table {d}: not the one at the end", .{i});
        } else |e| if (c.err == null or c.err.? != e) fail("table {d}: {t}", .{ i, e });
    }
    d.allow(requests);
    if (gpt.read(d.view(), room[0..2])) |_| fail("no room, and it is not told", .{}) else |e| if (e != error.TooMany) fail("no room: {t}", .{e});
    d.unreadable = 1;
    d.allow(requests);
    if (!(try gpt.read(d.view(), &room)).from_end) fail("read the table that can't be read", .{});
    d.unreadable = null;
    for (0..4) |n| {
        var small: Disk = .{ .image = x.image[0 .. n * sector], .first = 0, .count = n };
        small.allow(requests);
        if (gpt.read(small.view(), &room)) |_| fail("a disk of {d} sectors has partitions", .{n}) else |_| {}
        if (small.wrong) |w| fail("a disk of {d} sectors: {s}", .{ n, w });
    }
}

// ---- at random ----

/// Values that are just right, or just wrong, for something.
fn someValue(random: std.Random, last: u32) u32 {
    return switch (random.uintLessThan(u8, 8)) {
        0 => 0,
        1 => random.uintLessThan(u32, 4),
        2 => last - 1 + random.uintLessThan(u32, 4),
        3 => 0x0fff_fff0 + random.uintLessThan(u32, 16),
        4 => 0xffff_ffff - random.uintLessThan(u32, 16),
        5 => @as(u32, 1) << random.int(u5),
        6 => random.int(u32),
        else => random.uintLessThan(u32, 5000),
    };
}

fn change(random: std.Random, x: *Damage, at: usize, last: u32) !void {
    const value = someValue(random, last);
    switch (random.uintLessThan(u8, 4)) {
        0 => try x.int(u8, at, random.int(u8)),
        1 => try x.int(u8, at, x.image[at] ^ @as(u8, 1) << random.int(u3)),
        2 => try x.int(u16, at & ~@as(usize, 1), @truncate(value)),
        else => try x.int(u32, at & ~@as(usize, 3), value),
    }
}

const Counts = struct { opened: usize = 0, checked: usize = 0, whole: usize = 0 };

fn randomDamage(arena: std.mem.Allocator, d: *Disk, x: *Damage, rounds: usize, seed: u64, buf: []u8, marks: []u8) !Counts {
    // Where it says what is where: what `check` and looking at all folders read.
    const seen = try arena.alloc(bool, d.image.len / sector);
    @memset(seen, false);
    d.allow(for_next);
    var sound = try fat.Volume.open(d.view());
    d.seen = seen;
    _ = try walk(arena, d, &sound, 10000);
    d.seen = null;
    var folders: std.ArrayList(usize) = .empty;
    for (seen, 0..) |s, i| if (s and d.first + sound.root <= i) try folders.append(arena, i * sector);
    // The sectors of the table that are in use.
    const start: usize = @intCast(d.first * sector);
    const table = start + @as(usize, @intCast(sound.table)) * sector;
    var used: std.ArrayList(usize) = .empty;
    for (0..@intCast((sound.root - sound.table) / 2)) |i| {
        if (!std.mem.allEqual(u8, d.image[table + i * sector ..][0..sector], 0)) try used.append(arena, table + i * sector);
    }

    var prng: std.Random.DefaultPrng = .init(seed);
    const random = prng.random();
    var counts: Counts = .{};
    var round_arena: std.heap.ArenaAllocator = .init(arena);
    defer round_arena.deinit();
    for (0..rounds) |round| {
        defer x.undo();
        _ = round_arena.reset(.retain_capacity);
        for (0..1 + random.uintLessThan(usize, 6)) |_| {
            switch (random.uintLessThan(u8, 8)) {
                0 => try change(random, x, start + random.uintLessThan(usize, 90), sound.last),
                1, 2, 3 => try change(random, x, used.items[random.uintLessThan(usize, used.items.len)] + random.uintLessThan(usize, sector), sound.last),
                else => try change(random, x, folders.items[random.uintLessThan(usize, folders.items.len)] + random.uintLessThan(usize, sector), sound.last),
            }
        }
        const ok = try useAll(round_arena.allocator(), d, random, buf, marks, &counts);
        if (!ok) {
            fail("round {d} of seed {d}: {s}", .{ round, seed, d.wrong orelse "two files have a cluster in common" });
            return counts;
        }
    }
    return counts;
}

/// As a client would: whatever can be opened is looked at and read.
fn useAll(arena: std.mem.Allocator, d: *Disk, random: std.Random, buf: []u8, marks: []u8, counts: *Counts) !bool {
    d.allow(10);
    var v = fat.Volume.open(d.view()) catch return d.wrong == null;
    counts.opened += 1;
    d.allow(allowance(&v));
    const sound = if (v.check(marks[0..v.bitsNeeded()])) true else |_| false;
    counts.checked += @intFromBool(sound);
    const t = try walk(arena, d, &v, 2000);
    if (sound and t.err != null) return d.no("walk fails after check") != error.ReadFailed;
    // What `check` says has to be so: marks each cluster of each file again.
    if (sound) @memset(marks, 0);
    for (t.list.items) |a| {
        if (sound and a.entry.first != 0) {
            var c = a.entry.first;
            while (2 <= c and c <= v.last) : (c = entryAt(d, &v, c) & 0x0fff_ffff) {
                const bit = @as(u8, 1) << @intCast(c % 8);
                if (marks[c / 8] & bit != 0) return false;
                marks[c / 8] |= bit;
            }
        }
        if (a.entry.is_folder) continue;
        var f = a.entry.file();
        const size = a.entry.size;
        for ([_]u64{ 0, size -| 1, random.uintAtMost(u32, size), 0xffff_ffff }) |at| {
            d.allow(allowance(&v));
            const n = @min(buf.len, 1 + random.uintLessThan(usize, 20000));
            const got = v.read(&f, at, buf[0..n]) catch |e| {
                if (sound) {
                    std.debug.print("fat-check: {s} at {d}: {t}\n", .{ a.path, at, e });
                    return d.no("reading fails after check") != error.ReadFailed;
                }
                continue;
            };
            if (got != @min(n, size -| at)) return d.no("another length") != error.ReadFailed;
        }
        d.allow(for_next * 130);
        if (random.uintLessThan(u8, 20) == 0) _ = v.find(a.path) catch {};
    }
    counts.whole += @intFromBool(sound);
    return d.wrong == null;
}

fn randomTables(d: *Disk, x: *Damage, rounds: usize, seed: u64) !usize {
    var prng: std.Random.DefaultPrng = .init(seed);
    const random = prng.random();
    var room: [128]gpt.Partition = undefined;
    var read: usize = 0;
    const end = x.image.len - sector;
    for (0..rounds) |round| {
        defer x.undo();
        for (0..1 + random.uintLessThan(usize, 4)) |_| {
            const at = switch (random.uintLessThan(u8, 4)) {
                0 => random.uintLessThan(usize, sector),
                1 => 2 * sector + random.uintLessThan(usize, 4 * 128),
                else => random.uintLessThan(usize, 92) + if (random.boolean()) end else sector,
            };
            try change(random, x, at, @intCast(x.image.len / sector));
        }
        if (random.uintLessThan(u8, 4) != 0) try sums(x);
        d.allow(2 * (1 + 1024) + 1);
        const t = gpt.read(d.view(), &room) catch {
            if (d.wrong) |w| {
                fail("table of round {d}, seed {d}: {s}", .{ round, seed, w });
                return read;
            }
            continue;
        };
        read += 1;
        for (t.partitions, 0..) |p, i| {
            const inside = p.count != 0 and p.first < d.count and p.count <= d.count - p.first;
            for (t.partitions[0..i]) |q| {
                if (!inside or (p.first < q.first + q.count and q.first < p.first + p.count)) {
                    fail("table of round {d}, seed {d}: partitions that can't be", .{ round, seed });
                    return read;
                }
            }
        }
    }
    return read;
}

// ---- images of others ----

fn list(arena: std.mem.Allocator, io: std.Io, image: []u8, args: []const []const u8) !void {
    var d: Disk = .{ .image = image, .first = 0, .count = image.len / sector };
    var out: std.ArrayList(u8) = .empty;
    if (args.len == 0) {
        d.allow(5000);
        var room: [128]gpt.Partition = undefined;
        for ((try gpt.read(d.view(), &room)).partitions) |p| try out.print(arena, "{d} {d} {d} {s} {s}\n", .{ p.number, p.first, p.count, &gpt.guid(p.kind), &gpt.guid(p.id) });
    } else {
        d.first = try std.fmt.parseInt(u64, args[0], 10);
        d.count = try std.fmt.parseInt(u64, args[1], 10);
        d.allow(10);
        var v = try fat.Volume.open(d.view());
        d.allow(allowance(&v));
        try v.check(try arena.alloc(u8, v.bitsNeeded()));
        const t = try walk(arena, &d, &v, std.math.maxInt(usize));
        if (t.err) |e| return e;
        const buf = try arena.alloc(u8, 1 << 20);
        for (t.list.items) |a| {
            if (a.entry.is_folder) {
                try out.print(arena, "folder {s}\n", .{a.path});
                continue;
            }
            var f = a.entry.file();
            var at: u64 = 0;
            var crc: std.hash.Crc32 = .init();
            while (true) {
                d.allow(allowance(&v));
                const n = try v.read(&f, at, buf);
                if (n == 0) break;
                crc.update(buf[0..n]);
                at += n;
            }
            try out.print(arena, "{x:0>8} {d} {s}\n", .{ crc.final(), a.entry.size, a.path });
        }
    }
    try std.Io.File.stdout().writeStreamingAll(io, out.items);
}

fn say(arena: std.mem.Allocator, io: std.Io, comptime fmt: []const u8, args: anytype) !void {
    try std.Io.File.stdout().writeStreamingAll(io, try std.fmt.allocPrint(arena, fmt, args));
}

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    const listing = 2 < args.len and std.mem.eql(u8, args[1], "list");
    if (args.len < 2 or (listing and args.len != 3 and args.len != 5) or (!listing and 4 < args.len)) {
        std.debug.print("usage: fat-check <image> [rounds [seed]] | list <image> [first count]\n", .{});
        return 2;
    }
    const image = try std.Io.Dir.cwd().readFileAlloc(io, args[if (listing) 2 else 1], arena, .unlimited);
    if (listing) {
        try list(arena, io, image, args[3..]);
        return 0;
    }
    const rounds = if (2 < args.len) try std.fmt.parseInt(usize, args[2], 10) else 1000;
    const seed = if (3 < args.len) try std.fmt.parseInt(u64, args[3], 10) else 22;

    const sum = std.hash.Crc32.hash(image);
    const buf = try arena.alloc(u8, 2_000_000);
    const marks = try arena.alloc(u8, 1 << 20);
    var x: Damage = .{ .image = image, .arena = arena };
    var all: Disk = .{ .image = image, .first = 0, .count = image.len / sector };
    try partitions(&all, &x);
    const tables = try randomTables(&all, &x, 10 * rounds, seed);
    try say(arena, io, "partition tables: {d} of {d} that were damaged at random are read\n", .{ tables, 10 * rounds });
    if (all.wrong) |w| fail("partitions: {s}", .{w});
    for (content.parts, 0..) |p, i| {
        var d: Disk = .{ .image = image, .first = p.first, .count = p.count };
        if (i == 1) {
            d.allow(10);
            if (fat.Volume.open(d.view())) |_| fail("opens what is not FAT", .{}) else |e| if (e != error.NotFat) fail("not FAT: {t}", .{e});
            continue;
        }
        try allThere(arena, &d, buf, marks);
        if (d.wrong) |w| fail("partition {d}: {s}", .{ i + 1, w });
        d.wrong = null;
        try knownDamage(&d, &x, buf, marks);
        if (d.wrong) |w| fail("partition {d}: {s}", .{ i + 1, w });
        d.wrong = null;
        const c = try randomDamage(arena, &d, &x, rounds, seed +% i, buf, marks);
        try say(arena, io, "partition {d}: of {d} that were damaged at random {d} open, and {d} have no crossed or broken chains\n", .{ i + 1, rounds, c.opened, c.whole });
        // Otherwise the damage was none, or too much to come to anything.
        if (100 <= rounds and (c.whole == 0 or c.whole == rounds or c.opened < rounds / 2)) fail("that is not damage at random", .{});
    }
    if (std.hash.Crc32.hash(image) != sum) fail("the image is not as it was", .{});
    if (failures != 0) return 1;
    try say(arena, io, "fat-check: all as it was written\n", .{});
    return 0;
}

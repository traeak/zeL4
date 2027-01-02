// SPDX-License-Identifier: BSD-2-Clause
//
// FAT16 and FAT32 file systems (M22), written from Microsoft's specification of them
// (fatgen103). Reading only. All that the disk says is checked before it is used: what
// is damaged leads to an error, and not to a sector outside the partition (sectors.zig
// sees to that), nor to work without an end.
//
// A chain of clusters is not known to be another file's too, or to go round, until all
// have been looked at: `check` does that, once, and needs a bit for each cluster.
//
// A Volume has a sector of the table and one of a folder or file at hand, and is not for
// two threads. Files and Folders are small, and remain good as long as nobody writes.

const std = @import("std");
const sectors = @import("sectors");
const names = @import("name.zig");
const Sectors = sectors.Sectors;
const sector = sectors.size;

pub const Name = names.Name;
pub const same = names.same;

pub const Error = sectors.Error || error{
    /// The first sector is not that of such a file system.
    NotFat,
    /// One that this doesn't read: FAT12, or sectors that are not 512 bytes.
    Unsupported,
    /// What the first sector says can't be.
    BadVolume,
    /// A chain of clusters that leads where it can't, or ends too early or too late.
    BadChain,
    /// A file longer than the volume, or one without clusters that is not empty.
    BadSize,
    /// A folder that is too long, or has one without clusters in it.
    BadFolder,
};

pub const CheckError = Error || error{
    /// A cluster is in two chains, or twice in one.
    Crossed,
    /// Folders in one another, more than there is room for here.
    TooDeep,
    /// Fewer bits than `bitsNeeded`.
    NoRoom,
};

pub const FindError = Error || error{
    NotFound,
    /// Something within a file.
    NotAFolder,
};

pub const Entry = struct {
    name: Name,
    is_folder: bool,
    size: u32,
    /// When it was written, as the disk has it: the day, and the time in two seconds.
    day: u16,
    time: u16,
    first: u32,

    pub fn file(e: *const Entry) File {
        return .{ .first = e.first, .size = e.size, .cluster = e.first };
    }

    /// Without clusters it is none: it would look like FAT16's at the root.
    pub fn folder(e: *const Entry) error{BadFolder}!Folder {
        if (e.first == 0) return error.BadFolder;
        return .{ .first = e.first, .cluster = e.first };
    }
};

pub const File = struct {
    first: u32,
    size: u32,
    /// Where reading got to: this cluster is that one of its chain.
    cluster: u32,
    index: u32 = 0,
};

/// And how far it has been read.
pub const Folder = struct {
    /// 0 is FAT16's folder at the root, which is not in clusters.
    first: u32,
    cluster: u32,
    /// Of its entries, 32 bytes each.
    at: u32 = 0,
};

pub const Volume = struct {
    disk: Sectors,
    wide: bool,
    /// Sectors in each cluster.
    per_cluster: u32,
    /// The last cluster's number; the first one's is 2.
    last: u32,
    table: u64,
    /// FAT16's folder at the root, and its entries; or where FAT32's begins.
    root: u64,
    root_entries: u32,
    root_cluster: u32,
    data: u64,
    /// It was taken out of use in order, and the disk had no errors: a hint. Linux says
    /// it in the first sector, others in the table.
    clean: bool,
    table_buf: Buffer = .{},
    buf: Buffer = .{},

    const Buffer = struct {
        bytes: [sector]u8 = undefined,
        number: ?u64 = null,

        fn read(b: *Buffer, disk: Sectors, number: u64) sectors.Error!*const [sector]u8 {
            if (b.number != number) {
                b.number = null;
                try disk.read(number, &b.bytes);
                b.number = number;
            }
            return &b.bytes;
        }
    };

    /// What it is given is the partition, all of it and nothing else.
    pub fn open(disk: Sectors) Error!Volume {
        var b: [sector]u8 = undefined;
        try disk.read(0, &b);
        if (b[510] != 0x55 or b[511] != 0xaa) return error.NotFat;
        if (b[0] != 0xeb and b[0] != 0xe9) return error.NotFat;
        const sector_len = int(u16, &b, 11);
        if (@popCount(sector_len) != 1 or sector_len < 512 or 4096 < sector_len) return error.NotFat;
        if (sector_len != sector) return error.Unsupported;
        const per_cluster: u32 = b[13];
        const reserved: u32 = int(u16, &b, 14);
        const tables: u32 = b[16];
        const root_entries: u32 = int(u16, &b, 17);
        const short_table: u32 = int(u16, &b, 22);
        const short_total: u32 = int(u16, &b, 19);
        const total: u64 = if (short_total != 0) short_total else int(u32, &b, 32);
        const table_len: u64 = if (short_table != 0) short_table else int(u32, &b, 36);
        if (@popCount(per_cluster) != 1 or 128 < per_cluster) return error.BadVolume;
        if (reserved == 0 or tables == 0 or 2 < tables or table_len == 0) return error.BadVolume;
        if (disk.count < total) return error.BadVolume;
        const root = reserved + tables * table_len;
        const data = root + (root_entries * 32 + sector - 1) / sector;
        if (total <= data) return error.BadVolume;
        const clusters = (total - data) / per_cluster;
        // Their number alone says which kind it is.
        if (clusters < 4085) return error.Unsupported;
        const wide = 65525 <= clusters;
        if (0x0fff_fff5 < clusters) return error.BadVolume;
        const last: u32 = @intCast(clusters + 1);
        if (table_len * sector / @as(u32, if (wide) 4 else 2) <= last) return error.BadVolume;
        var v: Volume = .{
            .disk = disk,
            .wide = wide,
            .per_cluster = per_cluster,
            .last = last,
            .table = reserved,
            .root = root,
            .root_entries = root_entries,
            .root_cluster = 0,
            .data = data,
            .clean = undefined,
        };
        if (wide) {
            if (short_table != 0 or root_entries != 0) return error.BadVolume;
            if (int(u16, &b, 42) != 0) return error.Unsupported;
            // Only one of the tables may be in use.
            const flags = int(u16, &b, 40);
            if (flags & 0x80 != 0) {
                if (tables <= flags & 15) return error.BadVolume;
                v.table += table_len * (flags & 15);
            }
            v.root_cluster = int(u32, &b, 44);
            if (!v.within(v.root_cluster)) return error.BadVolume;
        } else if (short_table == 0 or root_entries == 0) return error.BadVolume;
        const state = try v.entryOf(1);
        const fine: u32 = if (wide) 0x0c00_0000 else 0xc000;
        v.clean = state & fine == fine and b[if (wide) 65 else 37] & 1 == 0;
        return v;
    }

    pub fn rootFolder(v: *const Volume) Folder {
        return .{ .first = v.root_cluster, .cluster = v.root_cluster };
    }

    fn within(v: *const Volume, cluster: u32) bool {
        return 2 <= cluster and cluster <= v.last;
    }

    fn entryOf(v: *Volume, cluster: u32) Error!u32 {
        const each: u32 = if (v.wide) 4 else 2;
        const b = try v.table_buf.read(v.disk, v.table + cluster / (sector / each));
        const at = cluster % (sector / each) * each;
        return if (v.wide) int(u32, b, at) & 0x0fff_ffff else int(u16, b, at);
    }

    /// The cluster after that one in its chain, or none, if it is the last.
    fn after(v: *Volume, cluster: u32) Error!?u32 {
        const entry = try v.entryOf(cluster);
        if (v.within(entry)) return entry;
        if (v.isEnd(entry)) return null;
        return error.BadChain;
    }

    fn isEnd(v: *const Volume, entry: u32) bool {
        return @as(u32, if (v.wide) 0x0fff_fff8 else 0xfff8) <= entry;
    }

    fn sectorOf(v: *const Volume, cluster: u32) u64 {
        return v.data + @as(u64, cluster - 2) * v.per_cluster;
    }

    // ---- folders ----

    /// No folder is longer than this.
    const most_entries = 65536;

    /// The next file or folder in it, or none. It leaves out the folder itself and the
    /// one around it, which each but the first has.
    pub fn next(v: *Volume, f: *Folder) Error!?Entry {
        var long: names.Long = .{};
        while (try v.nextRaw(f)) |e| {
            if (e[0] == 0xe5) {
                long.forget();
                continue;
            }
            const kind = e[11] & 0x3f;
            if (kind == 0x0f) {
                long.add(&e);
                continue;
            }
            // The volume's name.
            if (kind & 0x08 != 0) {
                long.forget();
                continue;
            }
            const letters = e[0..11];
            if (std.mem.eql(u8, letters, ".          ") or std.mem.eql(u8, letters, "..         ")) {
                long.forget();
                continue;
            }
            const low: u32 = int(u16, &e, 26);
            const high: u32 = if (v.wide) int(u16, &e, 20) else 0;
            return .{
                .name = long.take(letters) orelse Name.short(letters, e[12]),
                .is_folder = kind & 0x10 != 0,
                .size = int(u32, &e, 28),
                .time = int(u16, &e, 22),
                .day = int(u16, &e, 24),
                .first = high << 16 | low,
            };
        }
        return null;
    }

    fn nextRaw(v: *Volume, f: *Folder) Error!?[32]u8 {
        const per_sector = sector / 32;
        const number = if (f.first == 0) blk: {
            if (v.wide) return error.BadFolder;
            if (v.root_entries <= f.at) return null;
            break :blk v.root + f.at / per_sector;
        } else blk: {
            if (!v.within(f.cluster)) return error.BadChain;
            const per_cluster = v.per_cluster * per_sector;
            if (f.at != 0 and f.at % per_cluster == 0) {
                const cluster = try v.after(f.cluster) orelse return null;
                if (most_entries <= f.at) return error.BadFolder;
                // Only with an entry from there is the step taken: it is taken again if
                // this fails, or finds nothing and is asked once more.
                const e = took(f, try v.buf.read(v.disk, v.sectorOf(cluster))) orelse return null;
                f.cluster = cluster;
                return e;
            }
            break :blk v.sectorOf(f.cluster) + f.at % per_cluster / per_sector;
        };
        return took(f, try v.buf.read(v.disk, number));
    }

    fn took(f: *Folder, b: *const [sector]u8) ?[32]u8 {
        const e = b[f.at % (sector / 32) * 32 ..][0..32].*;
        // Nothing is behind this one.
        if (e[0] == 0) return null;
        f.at += 1;
        return e;
    }

    /// By its path from the root: names with slashes between, before or after them, in
    /// capitals or not. "" is not found, being the root.
    pub fn find(v: *Volume, path: []const u8) FindError!Entry {
        var words = std.mem.tokenizeScalar(u8, path, '/');
        var folder = v.rootFolder();
        var found: ?Entry = null;
        while (words.next()) |word| {
            if (found) |*e| {
                if (!e.is_folder) return error.NotAFolder;
                folder = try e.folder();
            }
            while (try v.next(&folder)) |e| {
                if (names.same(e.name.text(), word)) {
                    found = e;
                    break;
                }
            } else return error.NotFound;
        }
        return found orelse error.NotFound;
    }

    // ---- files ----

    /// From that byte on, as much as there is room for, and less at the file's end: how
    /// much it was. Whole sectors go where they are wanted at once.
    pub fn read(v: *Volume, f: *File, offset: u64, into: []u8) Error!usize {
        if (f.size <= offset) return 0;
        try v.fits(f.size);
        const want: usize = @intCast(@min(into.len, f.size - offset));
        const cluster_len = @as(u64, v.per_cluster) * sector;
        var done: usize = 0;
        while (done < want) {
            const at = offset + done;
            try v.seek(f, @intCast(at / cluster_len));
            const number = v.sectorOf(f.cluster) + at % cluster_len / sector;
            const inside: usize = @intCast(at % sector);
            if (inside != 0 or want - done < sector) {
                const n = @min(sector - inside, want - done);
                @memcpy(into[done..][0..n], (try v.buf.read(v.disk, number))[inside..][0..n]);
                done += n;
                continue;
            }
            // As many as are beside each other on the disk.
            const whole = (want - done) / sector;
            var n: u64 = v.per_cluster - at % cluster_len / sector;
            while (n < whole and n < sectors.most) : (n += v.per_cluster) {
                const following = try v.after(f.cluster) orelse return error.BadChain;
                if (following != f.cluster + 1) break;
                f.cluster = following;
                f.index += 1;
            }
            const len = @min(n, whole) * sector;
            try v.disk.read(number, into[done..][0..@intCast(len)]);
            done += @intCast(len);
        }
        return want;
    }

    fn clustersFor(v: *const Volume, size: u32) u32 {
        return std.math.divCeil(u32, size, v.per_cluster * sector) catch unreachable;
    }

    fn fits(v: *const Volume, size: u32) Error!void {
        if (v.last - 1 < v.clustersFor(size)) return error.BadSize;
    }

    /// To that cluster of its chain, counted from 0.
    fn seek(v: *Volume, f: *File, index: u32) Error!void {
        if (index < f.index) {
            f.index = 0;
            f.cluster = f.first;
        }
        if (!v.within(f.cluster)) return if (f.first == 0) error.BadSize else error.BadChain;
        while (f.index < index) {
            f.cluster = try v.after(f.cluster) orelse return error.BadChain;
            f.index += 1;
        }
    }

    // ---- all of it ----

    /// So many folders in one another; a path of 260 letters has no more.
    const deepest = 130;

    /// The bytes that `check` has to be given.
    pub fn bitsNeeded(v: *const Volume) usize {
        return v.last / 8 + 1;
    }

    /// Look at the whole table and every folder. After this, no two of the files and
    /// folders have a cluster in common, no chain goes round, and each is as long as its
    /// file. Clusters that no file has are left alone.
    ///
    /// First each cluster that another leads to is marked, and then each at which a file
    /// or folder begins. If none was marked before, no two chains meet; and one that goes
    /// round has a cluster to which two lead, or is no file's.
    pub fn check(v: *Volume, marks: []u8) CheckError!void {
        if (marks.len < v.bitsNeeded()) return error.NoRoom;
        @memset(marks, 0);
        var cluster: u32 = 2;
        while (cluster <= v.last) : (cluster += 1) {
            const entry = try v.entryOf(cluster);
            if (v.within(entry)) try mark(marks, entry);
        }

        var folders: [deepest]Folder = undefined;
        folders[0] = v.rootFolder();
        var depth: usize = 1;
        if (v.wide) {
            try mark(marks, v.root_cluster);
            _ = try v.chainLen(v.root_cluster);
        }
        while (depth != 0) {
            const e = try v.next(&folders[depth - 1]) orelse {
                depth -= 1;
                continue;
            };
            if (e.is_folder) {
                const folder = try e.folder();
                if (!v.within(e.first)) return error.BadChain;
                try mark(marks, e.first);
                _ = try v.chainLen(e.first);
                if (depth == deepest) return error.TooDeep;
                folders[depth] = folder;
                depth += 1;
                continue;
            }
            try v.fits(e.size);
            if (e.first == 0) {
                if (e.size != 0) return error.BadSize;
                continue;
            }
            if (e.size == 0) return error.BadSize;
            if (!v.within(e.first)) return error.BadChain;
            try mark(marks, e.first);
            if (try v.chainLen(e.first) != v.clustersFor(e.size)) return error.BadChain;
        }
    }

    fn mark(marks: []u8, cluster: u32) error{Crossed}!void {
        const bit = @as(u8, 1) << @intCast(cluster % 8);
        if (marks[cluster / 8] & bit != 0) return error.Crossed;
        marks[cluster / 8] |= bit;
    }

    /// For chains that are known to end, unless the disk says something else now.
    fn chainLen(v: *Volume, first: u32) Error!u32 {
        var n: u32 = 1;
        var at = first;
        while (try v.after(at)) |following| : (n += 1) {
            if (v.last <= n) return error.BadChain;
            at = following;
        }
        return n;
    }
};

fn int(comptime T: type, buf: []const u8, at: usize) T {
    return std.mem.readInt(T, buf[at..][0..@sizeOf(T)], .little);
}

test {
    _ = names;
}

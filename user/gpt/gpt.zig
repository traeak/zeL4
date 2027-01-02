// SPDX-License-Identifier: BSD-2-Clause
//
// The table of a disk's partitions, a GPT (M22), written from the UEFI specification
// (chapter 5). Reading only. All that the disk says is checked before it is used. If the
// table at its start is damaged, the one at its end is read.

const std = @import("std");
const sectors = @import("sectors");
const Sectors = sectors.Sectors;
const sector = sectors.size;

pub const Error = sectors.Error || error{
    /// Neither table is there, or there is no sign in the first sector that one is.
    NoTable,
    /// Its checksums are right, but not what it says: partitions outside the disk or
    /// on one another, or a layout this doesn't read.
    BadTable,
    /// More partitions than there is room for.
    TooMany,
};

pub const Partition = struct {
    /// As on the disk; `guid` writes them.
    kind: [16]u8,
    id: [16]u8,
    first: u64,
    /// Sectors.
    count: u64,
    /// UTF-16, up to a zero.
    name: [36]u16,
    /// In the table, from 1: what Linux calls it by.
    number: u32,

    pub fn nameLen(p: *const Partition) usize {
        return std.mem.findScalar(u16, &p.name, 0) orelse p.name.len;
    }
};

pub const Table = struct {
    partitions: []Partition,
    /// The table at the disk's end was read, as the first is damaged.
    from_end: bool,
};

pub const efi_system = kindOf("C12A7328-F81F-11D2-BA4B-00A0C93EC93B");
pub const linux = kindOf("0FC63DAF-8483-4772-8E79-3D69D8477DE4");

/// The partitions, in the table's order, in `room`.
pub fn read(disk: Sectors, room: []Partition) Error!Table {
    var buf: [sector]u8 = undefined;
    if (disk.count < 3) return error.NoTable;
    // What tells programs that know no GPT to leave the disk alone. Without it the
    // tables may be left over from an earlier use.
    try disk.read(0, &buf);
    if (!protected(&buf)) return error.NoTable;
    for ([_]u64{ 1, disk.count - 1 }, 0..) |at, i| {
        const partitions = readAt(disk, at, room) catch |e| switch (e) {
            // Of either kind, the other may be well.
            error.NoTable, error.ReadFailed => if (i == 0) continue else return e,
            else => return e,
        };
        return .{ .partitions = partitions, .from_end = i == 1 };
    }
    unreachable;
}

fn protected(buf: *const [sector]u8) bool {
    if (buf[510] != 0x55 or buf[511] != 0xaa) return false;
    for (0..4) |i| if (buf[446 + 16 * i + 4] == 0xee) return true;
    return false;
}

fn int(comptime T: type, buf: []const u8, at: usize) T {
    return std.mem.readInt(T, buf[at..][0..@sizeOf(T)], .little);
}

fn readAt(disk: Sectors, at: u64, room: []Partition) Error![]Partition {
    var buf: [sector]u8 = undefined;
    try disk.read(at, &buf);
    if (!std.mem.eql(u8, buf[0..8], "EFI PART")) return error.NoTable;
    const header_len = int(u32, &buf, 12);
    if (header_len < 92 or sector < header_len) return error.NoTable;
    const sum = int(u32, &buf, 16);
    @memset(buf[16..20], 0);
    if (std.hash.Crc32.hash(buf[0..header_len]) != sum) return error.NoTable;
    if (int(u64, &buf, 24) != at) return error.NoTable;

    // From here on it is a table somebody wrote like this.
    if (int(u32, &buf, 8) != 0x0001_0000) return error.BadTable;
    const first_usable = int(u64, &buf, 40);
    const last_usable = int(u64, &buf, 48);
    const entries = int(u64, &buf, 72);
    const count = int(u32, &buf, 80);
    const each = int(u32, &buf, 84);
    const entries_sum = int(u32, &buf, 88);
    if (last_usable < first_usable or disk.count <= last_usable) return error.BadTable;
    // 128 bytes, or that times a power of two; no more than a sector here.
    if (each != 128 and each != 256 and each != 512) return error.BadTable;
    if (1024 < count) return error.BadTable;

    const per_sector = sector / each;
    var crc: std.hash.Crc32 = .init();
    var n: usize = 0;
    var too_many = false;
    for (0..count) |i| {
        if (i % per_sector == 0) {
            const number = std.math.add(u64, entries, i / per_sector) catch return error.BadTable;
            disk.read(number, &buf) catch |e| return if (e == error.Outside) error.BadTable else e;
            crc.update(buf[0 .. @min(per_sector, count - i) * each]);
        }
        const e = buf[i % per_sector * each ..][0..128];
        if (std.mem.allEqual(u8, e[0..16], 0)) continue;
        if (n == room.len) {
            too_many = true;
            continue;
        }
        const first = int(u64, e, 32);
        const last = int(u64, e, 40);
        room[n] = .{
            .kind = e[0..16].*,
            .id = e[16..32].*,
            .first = first,
            // Checked below.
            .count = last -% first +% 1,
            .name = undefined,
            .number = @intCast(i + 1),
        };
        for (&room[n].name, 0..) |*unit, k| unit.* = int(u16, e, 56 + 2 * k);
        n += 1;
    }
    if (crc.final() != entries_sum) return error.NoTable;
    if (too_many) return error.TooMany;
    for (room[0..n], 0..) |p, i| {
        const last = p.first +% p.count -% 1;
        if (p.first < first_usable or last < p.first or last_usable < last) return error.BadTable;
        for (room[0..i]) |q| if (p.first < q.first + q.count and q.first <= last) return error.BadTable;
    }
    return room[0..n];
}

/// Where the bytes of a GUID are in its text, two digits each.
const places = [16]u8{ 6, 4, 2, 0, 11, 9, 16, 14, 19, 21, 24, 26, 28, 30, 32, 34 };

/// As it is written, in capitals.
pub fn guid(id: [16]u8) [36]u8 {
    const digits = "0123456789ABCDEF";
    var text: [36]u8 = @splat('-');
    for (id, places) |x, at| text[at..][0..2].* = .{ digits[x >> 4], digits[x & 15] };
    return text;
}

fn kindOf(comptime text: *const [36]u8) [16]u8 {
    comptime {
        var id: [16]u8 = undefined;
        for (&id, places) |*x, at| x.* = std.fmt.parseInt(u8, text[at..][0..2], 16) catch unreachable;
        return id;
    }
}

test "a GUID's bytes and its text" {
    try std.testing.expectEqualStrings("C12A7328-F81F-11D2-BA4B-00A0C93EC93B", &guid(efi_system));
    try std.testing.expectEqual(@as(u8, 0x28), efi_system[0]);
    try std.testing.expectEqual(@as(u8, 0xba), efi_system[8]);
}

test {
    _ = sectors;
}

// SPDX-License-Identifier: BSD-2-Clause AND MIT
//
// M18 step 1: the table in which an AMD card describes itself: its parts, their
// versions, and where the registers of each are.
//
// The layout and the checks follow Linux's amdgpu driver, v7.3
// (drivers/gpu/drm/amd/include/discovery.h and amdgpu/amdgpu_discovery.c), which has
// this licence (MIT):
//
// Copyright 2018 Advanced Micro Devices, Inc.
// Copyright 2018-2024 Advanced Micro Devices, Inc. All rights reserved.
//
// Permission is hereby granted, free of charge, to any person obtaining a
// copy of this software and associated documentation files (the "Software"),
// to deal in the Software without restriction, including without limitation
// the rights to use, copy, modify, merge, publish, distribute, sublicense,
// and/or sell copies of the Software, and to permit persons to whom the
// Software is furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in
// all copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT.  IN NO EVENT SHALL
// THE COPYRIGHT HOLDER(S) OR AUTHOR(S) BE LIABLE FOR ANY CLAIM, DAMAGES OR
// OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE,
// ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR
// OTHER DEALINGS IN THE SOFTWARE.
//
// What the table says is the card's: every place in it is checked. Has host tests.

const std = @import("std");

/// How much of the card's memory Linux reads for it, and where, from the end.
pub const max_len = 10 << 10;
pub const from_end = 64 << 10;

pub const signature: u32 = 0x28211407;
const parts_signature: u32 = 0x53445049; // "IPDS"
/// Linux skips a part with a number from these on.
const max_id = 300;
const max_instance = 48;

pub const Error = error{
    /// No such table here.
    BadSignature,
    /// Something is outside of the table, or of what was read of it.
    BadLength,
    BadChecksum,
    /// Of a version that RDNA2 cards don't have.
    UnknownVersion,
    /// The dies are not numbered from 0.
    BadDie,
    TooManyParts,
};

pub const Part = struct {
    id: u16,
    instance: u8,
    version: [3]u8,
    /// Marked in the table as not there. Not in the line or the digest: what Linux shows
    /// under this name it finds out in other ways.
    harvested: bool,
    /// Addresses of registers, in words, little-endian.
    bases: []const u8,

    pub fn count(p: Part) usize {
        return p.bases.len / 4;
    }

    pub fn base(p: Part, i: usize) u32 {
        return std.mem.readInt(u32, p.bases[4 * i ..][0..4], .little);
    }

    fn before(_: void, a: Part, b: Part) bool {
        return if (a.id == b.id) a.instance < b.instance else a.id < b.id;
    }

    /// One line, as tools/amd-parts writes it from what Linux says.
    pub fn write(p: Part, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (name(p.id)) |n| try w.writeAll(n) else try w.print("part {d}", .{p.id});
        try w.print(" {d}, {d}.{d}.{d}, at", .{ p.instance, p.version[0], p.version[1], p.version[2] });
        for (0..p.count()) |i| try w.print(" {x}", .{p.base(i)});
        try w.writeAll("\n");
    }
};

/// Read the parts, sorted by number and instance. They point into `bytes`.
pub fn parse(bytes: []const u8, room: []Part) Error![]Part {
    const head = try at(bytes, 0, 12);
    if (word(head, 0) != signature) return error.BadSignature;
    const major = half(head, 4);
    const len = half(head, 10);
    if (len < 12) return error.BadLength;
    const all = try at(bytes, 0, len);
    if (sum(all[10..]) != half(head, 8)) return error.BadChecksum;

    // The list of tables; the parts are in the first one.
    const first: usize = switch (major) {
        0, 1 => 12,
        2 => 16,
        else => return error.UnknownVersion,
    };
    if (major == 2 and half(try at(all, 12, 4), 0) == 0) return error.BadLength;
    const info = try at(all, first, 8);
    const start = half(info, 0);
    const table = try at(all, start, 80);
    if (word(table, 0) != parts_signature) return error.BadSignature;
    if (sum(try at(all, start, half(table, 6))) != half(info, 2)) return error.BadChecksum;
    // Version 4 has a bit for addresses of 64 bits.
    if (3 < half(table, 4)) return error.UnknownVersion;
    const dies = half(table, 12);
    if (16 < dies) return error.BadDie;

    var n: usize = 0;
    for (0..dies) |d| {
        var pos: usize = half(table, 14 + 4 * d + 2);
        const die = try at(all, pos, 4);
        if (half(die, 0) != d) return error.BadDie;
        pos += 4;
        for (0..half(die, 2)) |_| {
            const h = try at(all, pos, 8);
            const bases = try at(all, pos + 8, 4 * @as(usize, h[3]));
            pos += 8 + bases.len;
            const id = half(h, 0);
            if (max_id <= id or max_instance <= h[2]) continue;
            if (n == room.len) return error.TooManyParts;
            room[n] = .{
                .id = id,
                .instance = h[2],
                // The upper two bits of the video engine's say what it can't do.
                .version = .{ h[4], h[5], if (id == 12) h[6] & 0x3f else h[6] },
                .harvested = h[7] & 0xf != 0 and half(table, 4) < 3,
                .bases = bases,
            };
            n += 1;
        }
    }
    std.mem.sort(Part, room[0..n], {}, Part.before);
    return room[0..n];
}

/// A number for a whole list, to compare two of them by.
pub fn digest(parts: []const Part) u32 {
    var crc: std.hash.Crc32 = .init();
    for (parts) |p| {
        var room: [4096]u8 = undefined;
        var w: std.Io.Writer = .fixed(&room);
        // 255 addresses of nine characters at most, and a name.
        p.write(&w) catch unreachable;
        crc.update(w.buffered());
    }
    return crc.final();
}

/// The first part with this number.
pub fn find(parts: []const Part, id: u16) ?Part {
    return for (parts) |p| {
        if (p.id == id) break p;
    } else null;
}

pub const gc = 11;

/// Linux's names, of the parts that RDNA2 cards have.
pub fn name(id: u16) ?[]const u8 {
    return switch (id) {
        1 => "MP1",
        3 => "THM",
        4 => "SMUIO",
        5 => "FUSE",
        6 => "CLKA",
        gc => "GC",
        12 => "UVD",
        34 => "MMHUB",
        35 => "ATHUB",
        36 => "DBGU_NBIO",
        37 => "DFX",
        40 => "OSSSYS",
        41 => "HDP",
        42 => "SDMA0",
        43 => "SDMA1",
        45 => "DBGU_IO",
        46 => "DF",
        47 => "CLKB",
        49 => "DFX_DAP",
        68 => "SDMA2",
        69 => "SDMA3",
        70 => "PCIE",
        80 => "PCS",
        108 => "NBIF",
        128 => "SYSTEMHUB",
        150 => "UMC",
        255 => "MP0",
        271 => "DMU",
        272 => "DIO",
        274 => "DAZ",
        else => null,
    };
}

fn at(bytes: []const u8, pos: usize, len: usize) Error![]const u8 {
    if (bytes.len < pos or bytes.len - pos < len) return error.BadLength;
    return bytes[pos..][0..len];
}

fn half(b: []const u8, pos: usize) u16 {
    return std.mem.readInt(u16, b[pos..][0..2], .little);
}

fn word(b: []const u8, pos: usize) u32 {
    return std.mem.readInt(u32, b[pos..][0..4], .little);
}

fn sum(b: []const u8) u16 {
    var s: u16 = 0;
    for (b) |x| s +%= x;
    return s;
}

// ---- Host tests ----

const testing = std.testing;

/// What Linux lists for the Radeon RX 6500 XT of `weak-agent` (number, instance,
/// version, addresses).
pub const navi24 = [_]struct { u16, u8, [3]u8, []const u32 }{
    .{ 1, 0, .{ 11, 0, 13 }, &.{ 0x16000, 0xdc0000, 0xe00000, 0xe40000, 0x243fc00 } },
    .{ 3, 0, .{ 11, 0, 8 }, &.{ 0x16600, 0x2400c00 } },
    .{ 4, 0, .{ 11, 0, 11 }, &.{ 0x16800, 0x16a00, 0x440000, 0x2401000 } },
    .{ 5, 0, .{ 11, 0, 5 }, &.{ 0x17400, 0x2401400 } },
    .{ 6, 0, .{ 11, 0, 6 }, &.{ 0x16c00, 0x2401800 } },
    .{ 6, 1, .{ 11, 0, 6 }, &.{ 0x16e00, 0x2401c00 } },
    .{ 6, 2, .{ 11, 0, 6 }, &.{ 0x17000, 0x2402000 } },
    .{ 6, 3, .{ 11, 0, 6 }, &.{ 0x17200, 0x2402400 } },
    .{ 6, 4, .{ 11, 0, 6 }, &.{ 0x1b000, 0x242d800 } },
    .{ 6, 5, .{ 11, 0, 6 }, &.{ 0x1b200, 0x242dc00 } },
    .{ 11, 0, .{ 10, 3, 5 }, &.{ 0x1260, 0xa000, 0x1c000, 0x2402c00 } },
    .{ 12, 0, .{ 3, 0, 33 }, &.{ 0x7800, 0x7e00, 0x2403000 } },
    .{ 34, 0, .{ 2, 1, 2 }, &.{ 0x1a000, 0x2408800 } },
    .{ 35, 0, .{ 2, 1, 2 }, &.{ 0xc00, 0x2408c00 } },
    .{ 36, 0, .{ 3, 3, 3 }, &.{ 0x1c0, 0x2409000 } },
    .{ 37, 0, .{ 5, 0, 0 }, &.{ 0x580, 0x2409400 } },
    .{ 40, 0, .{ 5, 0, 3 }, &.{ 0x10a0, 0x240a000 } },
    .{ 41, 0, .{ 5, 0, 3 }, &.{ 0xf20, 0x240a400 } },
    .{ 42, 0, .{ 5, 2, 5 }, &.{ 0x1260, 0xa000, 0x1c000, 0x2402c00 } },
    .{ 45, 0, .{ 3, 0, 0 }, &.{ 0x1e0, 0x240b400 } },
    .{ 45, 1, .{ 3, 0, 0 }, &.{ 0x260, 0x2413c00 } },
    .{ 46, 0, .{ 3, 7, 5 }, &.{ 0x7000, 0x240b800 } },
    .{ 47, 0, .{ 11, 0, 6 }, &.{ 0x17e00, 0x240bc00 } },
    .{ 49, 0, .{ 2, 0, 0 }, &.{ 0x5a0, 0xb80000, 0x240c400 } },
    .{ 70, 0, .{ 6, 5, 0 }, &.{ 0x0, 0x14, 0xd20, 0x10400, 0x241b000, 0x4040000 } },
    .{ 80, 0, .{ 4, 8, 0 }, &.{ 0x2415000, 0x4780000 } },
    .{ 108, 0, .{ 3, 3, 3 }, &.{ 0x0, 0x14, 0xd20, 0x10400, 0x241b000, 0x4040000 } },
    .{ 128, 0, .{ 2, 3, 0 }, &.{ 0xea0, 0x500000, 0x2420000 } },
    .{ 150, 0, .{ 8, 8, 0 }, &.{ 0x14000, 0x2425800 } },
    .{ 150, 1, .{ 8, 8, 0 }, &.{ 0x54000, 0x2425c00 } },
    .{ 255, 0, .{ 11, 0, 13 }, &.{ 0x16000, 0xdc0000, 0xe00000, 0xe40000, 0x243fc00 } },
    .{ 271, 0, .{ 3, 0, 3 }, &.{ 0x12, 0xc0, 0x34c0, 0x9000, 0x2403c00 } },
    .{ 272, 0, .{ 127, 127, 63 }, &.{0x2404000} },
    .{ 274, 0, .{ 127, 127, 63 }, &.{ 0x4c0000, 0x2404800 } },
};

/// A table with these parts, in the order given.
pub const Made = struct {
    bytes: [max_len]u8 = @splat(0),
    len: usize = 0,

    const list = 12 + 8 * 6;
    pub const die = list + 80;

    fn put(m: *Made, comptime T: type, pos: usize, v: T) void {
        std.mem.writeInt(T, m.bytes[pos..][0..@sizeOf(T)], v, .little);
    }

    pub fn init(parts: anytype) Made {
        var m: Made = .{};
        m.put(u32, 0, signature);
        m.put(u16, 4, 1);
        m.put(u16, 12, list);
        m.put(u32, list, parts_signature);
        m.put(u16, list + 4, 1);
        m.put(u16, list + 12, 1);
        m.put(u16, list + 16, die);
        m.put(u16, die + 2, parts.len);
        var pos: usize = die + 4;
        for (parts) |p| {
            m.put(u16, pos, p[0]);
            m.put(u8, pos + 2, p[1]);
            m.put(u8, pos + 3, @intCast(p[3].len));
            for (p[2], 4..) |v, i| m.put(u8, pos + i, v);
            pos += 8;
            for (p[3]) |b| {
                m.put(u32, pos, b);
                pos += 4;
            }
        }
        m.put(u16, list + 6, @intCast(pos - list));
        m.len = pos;
        m.put(u16, 10, @intCast(pos));
        m.seal();
        return m;
    }

    /// Make the sums right again.
    pub fn seal(m: *Made) void {
        const n = half(&m.bytes, list + 6);
        if (n <= max_len - list) m.put(u16, 14, sum(m.bytes[list..][0..n]));
        const all = half(&m.bytes, 10);
        if (10 <= all and all <= max_len) m.put(u16, 8, sum(m.bytes[10..all]));
    }
};

test "the parts of a card" {
    var backwards = navi24;
    std.mem.reverse(@TypeOf(backwards[0]), &backwards);
    const m: Made = .init(&backwards);
    var room: [64]Part = undefined;
    const parts = try parse(&m.bytes, &room);
    try testing.expectEqual(navi24.len, parts.len);
    for (navi24, parts) |want, got| {
        try testing.expectEqual(want[0], got.id);
        try testing.expectEqual(want[1], got.instance);
        try testing.expectEqual(want[2], got.version);
        try testing.expectEqual(want[3].len, got.count());
        for (want[3], 0..) |b, i| try testing.expectEqual(b, got.base(i));
        try testing.expect(!got.harvested);
        try testing.expect(name(got.id) != null);
    }
    try testing.expectEqual([3]u8{ 10, 3, 5 }, find(parts, gc).?.version);
    try testing.expectEqual(@as(?Part, null), find(parts, 43));

    var buf: [200]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try find(parts, gc).?.write(&w);
    try testing.expectEqualStrings("GC 0, 10.3.5, at 1260 a000 1c000 2402c00\n", w.buffered());

    // The number is that of the text, in the order of the list.
    const before = digest(parts);
    const ordered: Made = .init(&navi24);
    var room_2: [64]Part = undefined;
    try testing.expectEqual(before, digest(try parse(&ordered.bytes, &room_2)));
    parts[3].version[2] +%= 1;
    try testing.expect(before != digest(parts));
}

test "what is skipped or marked" {
    const none = [_]u32{};
    var m: Made = .init(&[_]struct { u16, u8, [3]u8, []const u32 }{
        .{ 300, 0, .{ 1, 2, 3 }, &.{ 1, 2 } },
        .{ 299, 47, .{ 1, 2, 3 }, &none },
        .{ 11, 48, .{ 1, 2, 3 }, &.{7} },
        .{ 12, 0, .{ 3, 0, 0xc0 | 33 }, &.{9} },
    });
    var room: [2]Part = undefined;
    const parts = try parse(&m.bytes, &room);
    try testing.expectEqual(@as(usize, 2), parts.len);
    try testing.expectEqual([3]u8{ 3, 0, 33 }, parts[0].version);
    try testing.expectEqual(@as(u32, 9), parts[0].base(0));
    try testing.expectEqual(@as(u16, 299), parts[1].id);
    var buf: [200]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try parts[1].write(&w);
    try testing.expectEqualStrings("part 299 47, 1.2.3, at\n", w.buffered());

    try testing.expectError(error.TooManyParts, parse(&m.bytes, room[0..1]));
    // The byte after the version.
    m.bytes[Made.die + 4 + 7 + 16] = 0x11;
    m.seal();
    const marked = try parse(&m.bytes, &room);
    try testing.expect(marked[1].harvested and !marked[0].harvested);
    // It has another meaning from version 3 on.
    m.bytes[Made.list + 4] = 3;
    m.seal();
    for (try parse(&m.bytes, &room)) |p| try testing.expect(!p.harvested);
}

test "tables that are not right" {
    const good: Made = .init(&navi24);
    var room: [64]Part = undefined;
    const Case = struct { usize, u16, Error };
    // With the sums made right afterwards.
    for ([_]Case{
        .{ 0, 0, error.BadSignature },
        .{ 4, 3, error.UnknownVersion },
        .{ 10, 11, error.BadLength },
        .{ 10, max_len + 1, error.BadLength },
        .{ 10, Made.list + 79, error.BadLength },
        .{ 12, 0xffff, error.BadLength },
        .{ Made.list, 0, error.BadSignature },
        .{ Made.list + 4, 4, error.UnknownVersion },
        .{ Made.list + 6, 0xffff, error.BadLength },
        .{ Made.list + 12, 2, error.BadDie },
        .{ Made.list + 12, 17, error.BadDie },
        .{ Made.list + 16, 0xfffe, error.BadLength },
        .{ Made.die, 1, error.BadDie },
        .{ Made.die + 2, navi24.len + 1, error.BadLength },
        .{ Made.die + 6, 0xff00, error.BadLength },
    }, 0..) |c, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        var m = good;
        m.put(u16, c[0], c[1]);
        m.seal();
        try testing.expectError(c[2], parse(&m.bytes, &room));
    }
    // Any byte that is not what the sums say.
    for (10..good.len) |i| {
        var m = good;
        m.bytes[i] ^= 0x10;
        if (parse(&m.bytes, &room)) |_| return error.TestUnexpectedResult else |_| {}
    }
    // The inner sum alone.
    var m = good;
    m.put(u16, 14, half(&m.bytes, 14) +% 1);
    m.put(u16, 8, sum(m.bytes[10..m.len]));
    try testing.expectError(error.BadChecksum, parse(&m.bytes, &room));
    // Less of it than it says.
    for (0..good.len) |n| try testing.expectError(error.BadLength, parse(good.bytes[0..n], &room));
    _ = try parse(good.bytes[0..good.len], &room);
}

test "a table of the second version" {
    // Four more bytes before the list: here, a list of one in the room of six.
    const first: Made = .init(&navi24);
    var m = first;
    m.put(u16, 4, 2);
    m.put(u16, 12, 1);
    m.put(u16, 14, 0);
    @memcpy(m.bytes[16..24], first.bytes[12..20]);
    m.put(u16, 8, sum(m.bytes[10..m.len]));
    var room: [64]Part = undefined;
    try testing.expectEqual(navi24.len, (try parse(&m.bytes, &room)).len);
    m.put(u16, 12, 0);
    m.put(u16, 8, sum(m.bytes[10..m.len]));
    try testing.expectError(error.BadLength, parse(&m.bytes, &room));
}

test "whatever it holds" {
    // The sums are made right, so that more than those is looked at.
    var prng: std.Random.DefaultPrng = .init(18);
    const r = prng.random();
    var room: [64]Part = undefined;
    for (0..20_000) |_| {
        var m: Made = .init(&navi24);
        for (0..r.intRangeAtMost(usize, 1, 6)) |_| m.bytes[r.uintLessThan(usize, m.len)] = r.int(u8);
        m.seal();
        if (parse(&m.bytes, &room)) |parts| _ = digest(parts) else |_| {}
    }
}

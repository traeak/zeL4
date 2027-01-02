// SPDX-License-Identifier: BSD-2-Clause
//
// Names in a FAT file system's folders (M22), as UTF-8: short ones, of eight and three
// letters, and long ones, which are in entries of their own before the short one's.
//
// What no name may have in it (a slash, say, or a control character) becomes U+FFFD, as
// does half of a surrogate pair: what is printed is harmless, and such a file can still
// be seen, and opened by that name.

const std = @import("std");

/// A long name has up to 255 units of UTF-16, each of them three bytes at most.
pub const most = 3 * 255;
const replacement = 0xfffd;

/// The code page that Linux takes for short names if not told otherwise, and that of
/// the first PCs: 437, from 0x80 on.
const code_page = [128]u16{
    0x00c7, 0x00fc, 0x00e9, 0x00e2, 0x00e4, 0x00e0, 0x00e5, 0x00e7,
    0x00ea, 0x00eb, 0x00e8, 0x00ef, 0x00ee, 0x00ec, 0x00c4, 0x00c5,
    0x00c9, 0x00e6, 0x00c6, 0x00f4, 0x00f6, 0x00f2, 0x00fb, 0x00f9,
    0x00ff, 0x00d6, 0x00dc, 0x00a2, 0x00a3, 0x00a5, 0x20a7, 0x0192,
    0x00e1, 0x00ed, 0x00f3, 0x00fa, 0x00f1, 0x00d1, 0x00aa, 0x00ba,
    0x00bf, 0x2310, 0x00ac, 0x00bd, 0x00bc, 0x00a1, 0x00ab, 0x00bb,
    0x2591, 0x2592, 0x2593, 0x2502, 0x2524, 0x2561, 0x2562, 0x2556,
    0x2555, 0x2563, 0x2551, 0x2557, 0x255d, 0x255c, 0x255b, 0x2510,
    0x2514, 0x2534, 0x252c, 0x251c, 0x2500, 0x253c, 0x255e, 0x255f,
    0x255a, 0x2554, 0x2569, 0x2566, 0x2560, 0x2550, 0x256c, 0x2567,
    0x2568, 0x2564, 0x2565, 0x2559, 0x2558, 0x2552, 0x2553, 0x256b,
    0x256a, 0x2518, 0x250c, 0x2588, 0x2584, 0x258c, 0x2590, 0x2580,
    0x03b1, 0x00df, 0x0393, 0x03c0, 0x03a3, 0x03c3, 0x00b5, 0x03c4,
    0x03a6, 0x0398, 0x03a9, 0x03b4, 0x221e, 0x03c6, 0x03b5, 0x2229,
    0x2261, 0x00b1, 0x2265, 0x2264, 0x2320, 0x2321, 0x00f7, 0x2248,
    0x00b0, 0x2219, 0x00b7, 0x221a, 0x207f, 0x00b2, 0x25a0, 0x00a0,
};

/// One that can't be in a name becomes the replacement.
fn harmless(c: u21) u21 {
    if (c < 0x20 or (0x7f <= c and c < 0xa0)) return replacement;
    return switch (c) {
        '"', '*', '/', ':', '<', '>', '?', '\\', '|' => replacement,
        else => c,
    };
}

pub const Name = struct {
    bytes: [most]u8 = undefined,
    len: usize = 0,

    pub fn text(n: *const Name) []const u8 {
        return n.bytes[0..n.len];
    }

    fn add(n: *Name, c: u21) void {
        // There is room for every name's, and none is half of a pair.
        n.len += std.unicode.utf8Encode(harmless(c), n.bytes[n.len..]) catch unreachable;
    }

    /// From the eleven letters and the byte that says which of them are small.
    pub fn short(letters: *const [11]u8, small: u8) Name {
        var n: Name = .{};
        for ([_][]const u8{ letters[0..8], letters[8..11] }, [_]u8{ 0x08, 0x10 }, 0..) |part, bit, i| {
            const used = std.mem.trimEnd(u8, part, " ");
            if (i == 1 and used.len != 0) n.add('.');
            for (used, 0..) |byte, k| {
                // The first one would mean that the entry is free.
                const x = if (i == 0 and k == 0 and byte == 0x05) 0xe5 else byte;
                n.add(if (0x80 <= x) code_page[x - 0x80] else if (x == '.') replacement else if (small & bit != 0) std.ascii.toLower(x) else x);
            }
        }
        return n;
    }
};

/// The checksum of a short name that the entries of its long one have.
pub fn sumOf(letters: *const [11]u8) u8 {
    var sum: u8 = 0;
    for (letters) |x| sum = std.math.rotr(u8, sum, 1) +% x;
    return sum;
}

/// A long name's parts, which come last one first. Those that don't belong together,
/// or to the short name after them, are no name, as in other systems.
pub const Long = struct {
    units: [20 * per_part]u16 = undefined,
    /// The number of the next, or 0 when all are there.
    left: u8 = 0,
    parts: u8 = 0,
    sum: u8 = 0,

    const per_part = 13;

    pub fn forget(l: *Long) void {
        l.parts = 0;
    }

    pub fn add(l: *Long, entry: *const [32]u8) void {
        const number = entry[0] & 0x3f;
        if (entry[0] & 0x40 != 0) {
            if (number == 0 or 20 < number) return l.forget();
            l.* = .{ .left = number, .parts = number, .sum = entry[13] };
        }
        if (l.parts == 0 or l.left == 0 or number != l.left or entry[13] != l.sum) return l.forget();
        l.left -= 1;
        const places = [per_part]u8{ 1, 3, 5, 7, 9, 14, 16, 18, 20, 22, 24, 28, 30 };
        for (places, 0..) |at, i| {
            l.units[@as(usize, l.left) * per_part + i] = std.mem.readInt(u16, entry[at..][0..2], .little);
        }
    }

    /// The name of the file whose short one that is, if it is a proper name.
    pub fn take(l: *Long, letters: *const [11]u8) ?Name {
        defer l.forget();
        if (l.parts == 0 or l.left != 0 or l.sum != sumOf(letters)) return null;
        const all = l.units[0 .. @as(usize, l.parts) * per_part];
        const units = all[0 .. std.mem.findScalar(u16, all, 0) orelse all.len];
        // It ends in its last part.
        if (units.len <= all.len - per_part or 255 < units.len) return null;
        var n: Name = .{};
        var i: usize = 0;
        while (i < units.len) : (i += 1) {
            const u = units[i];
            if (u & 0xf800 != 0xd800) {
                n.add(u);
            } else if (u & 0xfc00 == 0xd800 and i + 1 < units.len and units[i + 1] & 0xfc00 == 0xdc00) {
                n.add(0x1_0000 + (@as(u21, u & 0x3ff) << 10) + (units[i + 1] & 0x3ff));
                i += 1;
            } else n.add(replacement);
        }
        // Those two are the folder itself and the one around it.
        if (std.mem.eql(u8, n.text(), ".") or std.mem.eql(u8, n.text(), "..")) return null;
        return n;
    }
};

/// The parts of a long name as they are on a disk, for who writes one: the last first.
pub fn partOf(units: []const u16, number: u8, sum: u8) [32]u8 {
    const last = (units.len + Long.per_part - 1) / Long.per_part;
    var e: [32]u8 = @splat(0);
    e[0] = number | @as(u8, if (number == last) 0x40 else 0);
    e[11] = 0x0f;
    e[13] = sum;
    for ([_]u8{ 1, 3, 5, 7, 9, 14, 16, 18, 20, 22, 24, 28, 30 }, 0..) |at, i| {
        const k = (@as(usize, number) - 1) * Long.per_part + i;
        const unit: u16 = if (k < units.len) units[k] else if (k == units.len) 0 else 0xffff;
        std.mem.writeInt(u16, e[at..][0..2], unit, .little);
    }
    return e;
}

/// Whether both are the same but for the case of the letters a to z.
pub fn same(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

const expect = std.testing.expect;
const expectText = std.testing.expectEqualStrings;

test "short names" {
    try expectText("README.TXT", Name.short("README  TXT", 0).text());
    try expectText("readme.TXT", Name.short("README  TXT", 0x08).text());
    try expectText("README.txt", Name.short("README  TXT", 0x10).text());
    try expectText("KERNEL", Name.short("KERNEL     ", 0).text());
    try expectText("A B.C", Name.short("A B     C  ", 0).text());
    try expectText("ÜBER", Name.short("\x9aBER       ", 0).text());
    // 0x05 stands for 0xe5.
    try expectText("σ", Name.short("\x05          ", 0).text());
    try expectText("A\u{fffd}B", Name.short("A/B        ", 0).text());
    try expectText("\u{fffd}\u{fffd}", Name.short("..         ", 0).text());
    try expectText("A\u{fffd}", Name.short("A\x1b         ", 0).text());
}

fn longFrom(units: []const u16, letters: *const [11]u8) ?Name {
    var l: Long = .{};
    const parts: u8 = @intCast((units.len + 12) / 13);
    for (0..parts) |i| l.add(&partOf(units, @intCast(parts - i), sumOf(letters)));
    return l.take(letters);
}

test "long names of every length" {
    const letters = "LONGNA~1TXT";
    var units: [260]u16 = undefined;
    for (&units, 0..) |*u, i| u.* = @intCast('a' + i % 26);
    for (1..261) |n| {
        const got = longFrom(units[0..n], letters);
        if (255 < n) {
            try expect(got == null);
            continue;
        }
        try std.testing.expectEqual(n, got.?.len);
        for (got.?.text(), units[0..n]) |x, u| try std.testing.expectEqual(u, x);
    }
    const wide: [255]u16 = @splat(0xffee);
    try std.testing.expectEqual(@as(usize, most), longFrom(&wide, letters).?.len);
}

test "what is in a long name" {
    const letters = "X          ";
    const utf16 = std.unicode.utf8ToUtf16LeStringLiteral;
    try expectText("Grüße 😀.txt", longFrom(utf16("Grüße 😀.txt"), letters).?.text());
    try expectText("a\u{fffd}b", longFrom(&.{ 'a', 0xd83d, 'b' }, letters).?.text());
    try expectText("a\u{fffd}", longFrom(&.{ 'a', 0xd83d }, letters).?.text());
    try expectText("\u{fffd}a", longFrom(&.{ 0xde00, 'a' }, letters).?.text());
    try expectText("a\u{fffd}b", longFrom(utf16("a/b"), letters).?.text());
    try expect(longFrom(utf16(".."), letters) == null);
    try expect(longFrom(utf16("."), letters) == null);
    try expectText("...", longFrom(utf16("..."), letters).?.text());
}

test "a long name's parts that don't belong together" {
    const letters = "LONGNA~1TXT";
    const sum = sumOf(letters);
    var units: [30]u16 = @splat('x');
    const p = [3][32]u8{ partOf(&units, 1, sum), partOf(&units, 2, sum), partOf(&units, 3, sum) };
    const Case = struct { order: []const u8, name: bool };
    for ([_]Case{
        .{ .order = &.{ 3, 2, 1 }, .name = true },
        .{ .order = &.{ 3, 1, 2 }, .name = false },
        .{ .order = &.{ 2, 1 }, .name = false },
        .{ .order = &.{ 3, 2 }, .name = false },
        .{ .order = &.{ 3, 1 }, .name = false },
        .{ .order = &.{ 3, 2, 1, 1 }, .name = false },
        .{ .order = &.{ 3, 2, 2, 1 }, .name = false },
        // One begun anew.
        .{ .order = &.{ 3, 2, 3, 2, 1 }, .name = true },
    }) |c| {
        var l: Long = .{};
        for (c.order) |i| l.add(&p[i - 1]);
        try std.testing.expectEqual(c.name, l.take(letters) != null);
        // It is for one file only.
        try expect(l.take(letters) == null);
    }
    var l: Long = .{};
    for ([_]u8{ 3, 2, 1 }) |i| l.add(&p[i - 1]);
    try expect(l.take("ANOTHER BIN") == null);
}

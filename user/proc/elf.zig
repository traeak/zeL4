// SPDX-License-Identifier: BSD-2-Clause
//
// ELF64 executables for x86_64, read for loading (M10 step 3): the entry
// point and the loadable segments, checked against the image's size and
// the user address space. Written from the ELF specification (System V
// ABI, and its x86_64 supplement). The image is untrusted: every field is
// checked before use, with arithmetic that reports overflow as an error,
// and headers are read byte by byte (an embedded image need not be
// aligned).
//
// Accepted: ET_EXEC images (no relocation), PT_LOAD segments in address
// order, none sharing a page with another, none in page 0, none above
// user space, the entry in an executable segment. Other program headers
// (PT_TLS, PT_GNU_STACK, ...) are ignored: a PT_TLS segment lies inside a
// PT_LOAD one, and the program sets up its own thread-local storage.

const std = @import("std");

pub const Error = error{
    /// Shorter than its headers say.
    Truncated,
    /// No ELF magic.
    NotElf,
    /// Not a 64-bit little-endian x86_64 executable of ELF version 1.
    Unsupported,
    /// A loadable segment that cannot be loaded as it is.
    BadSegment,
    /// No loadable segment, or more than max_segments.
    BadSegmentCount,
    /// The entry point is not in an executable segment.
    BadEntry,
};

pub const PF_X: u32 = 1;
pub const PF_W: u32 = 2;
pub const PF_R: u32 = 4;

const PT_LOAD: u32 = 1;
const ET_EXEC: u16 = 2;
const EM_X86_64: u16 = 62;
const ehdr_size = 64;
const phdr_size = 56;

pub const page_size: u64 = 4096;
/// The end of user space on x86_64 (the lower half of the 48-bit address
/// space).
pub const user_top: u64 = 1 << 47;
pub const max_segments = 16;

pub const Segment = struct {
    vaddr: u64,
    memsz: u64,
    offset: u64,
    filesz: u64,
    /// PF_R, PF_W, PF_X.
    flags: u32,

    /// The bytes the image holds for the segment (the rest of memsz is
    /// zero).
    pub fn data(s: Segment, image: []const u8) []const u8 {
        return image[s.offset..][0..s.filesz];
    }
};

pub const Image = struct {
    entry: u64,
    segs: [max_segments]Segment,
    count: usize,

    pub fn segments(self: *const Image) []const Segment {
        return self.segs[0..self.count];
    }

    /// The first page boundary past the last segment.
    pub fn end(self: *const Image) u64 {
        const last = self.segs[self.count - 1];
        return pageUp(last.vaddr + last.memsz);
    }
};

fn pageUp(x: u64) u64 {
    return std.mem.alignForward(u64, x, page_size);
}

fn pageDown(x: u64) u64 {
    return std.mem.alignBackward(u64, x, page_size);
}

fn read(comptime T: type, bytes: []const u8, at: usize) T {
    return std.mem.readInt(T, bytes[at..][0..@sizeOf(T)], .little);
}

fn add(a: u64, b: u64, err: Error) Error!u64 {
    return std.math.add(u64, a, b) catch err;
}

pub fn parse(bytes: []const u8) Error!Image {
    if (bytes.len < 4 or !std.mem.eql(u8, bytes[0..4], "\x7fELF")) return error.NotElf;
    if (bytes.len < ehdr_size) return error.Truncated;
    // EI_CLASS 64-bit, EI_DATA little-endian, EI_VERSION 1.
    if (bytes[4] != 2 or bytes[5] != 1 or bytes[6] != 1) return error.Unsupported;
    if (read(u16, bytes, 16) != ET_EXEC or read(u16, bytes, 18) != EM_X86_64 or read(u32, bytes, 20) != 1)
        return error.Unsupported;
    const entry = read(u64, bytes, 24);
    const phoff = read(u64, bytes, 32);
    const phentsize = read(u16, bytes, 54);
    const phnum = read(u16, bytes, 56);
    if (phnum != 0 and phentsize != phdr_size) return error.Unsupported;
    const ph_end = try add(phoff, @as(u64, phnum) * phdr_size, error.Truncated);
    if (bytes.len < ph_end) return error.Truncated;

    var img: Image = .{ .entry = entry, .segs = undefined, .count = 0 };
    // The first address the next segment may use.
    var free_from: u64 = page_size;
    for (0..phnum) |i| {
        const ph = phoff + i * phdr_size;
        if (read(u32, bytes, ph) != PT_LOAD) continue;
        const s: Segment = .{
            .flags = read(u32, bytes, ph + 4),
            .offset = read(u64, bytes, ph + 8),
            .vaddr = read(u64, bytes, ph + 16),
            .filesz = read(u64, bytes, ph + 32),
            .memsz = read(u64, bytes, ph + 40),
        };
        if (s.memsz == 0) continue;
        if (s.memsz < s.filesz) return error.BadSegment;
        const file_end = try add(s.offset, s.filesz, error.BadSegment);
        if (bytes.len < file_end) return error.Truncated;
        const mem_end = try add(s.vaddr, s.memsz, error.BadSegment);
        if (user_top < mem_end) return error.BadSegment;
        // In address order, and no page shared with the segment before
        // (nor page 0).
        if (pageDown(s.vaddr) < free_from) return error.BadSegment;
        free_from = pageUp(mem_end);
        if (img.count == max_segments) return error.BadSegmentCount;
        img.segs[img.count] = s;
        img.count += 1;
    }
    if (img.count == 0) return error.BadSegmentCount;
    for (img.segments()) |s| {
        if (s.flags & PF_X != 0 and s.vaddr <= entry and entry < s.vaddr + s.memsz) return img;
    }
    return error.BadEntry;
}

// ---- tests ----

const testing = std.testing;

const TestSeg = struct { vaddr: u64, filesz: u64, memsz: u64, flags: u32, offset: ?u64 = null, ptype: u32 = PT_LOAD };

/// An executable with the given program headers; each segment's file
/// bytes follow the headers (or sit at its offset), filled with a pattern.
fn build(buf: []u8, entry: u64, segs: []const TestSeg) []u8 {
    @memset(buf, 0);
    @memcpy(buf[0..4], "\x7fELF");
    buf[4] = 2;
    buf[5] = 1;
    buf[6] = 1;
    std.mem.writeInt(u16, buf[16..18], ET_EXEC, .little);
    std.mem.writeInt(u16, buf[18..20], EM_X86_64, .little);
    std.mem.writeInt(u32, buf[20..24], 1, .little);
    std.mem.writeInt(u64, buf[24..32], entry, .little);
    std.mem.writeInt(u64, buf[32..40], ehdr_size, .little);
    std.mem.writeInt(u16, buf[52..54], ehdr_size, .little);
    std.mem.writeInt(u16, buf[54..56], phdr_size, .little);
    std.mem.writeInt(u16, buf[56..58], @truncate(segs.len), .little);
    var data_at: u64 = ehdr_size + segs.len * phdr_size;
    var len: u64 = data_at;
    for (segs, 0..) |s, i| {
        const ph = ehdr_size + i * phdr_size;
        const off = s.offset orelse data_at;
        std.mem.writeInt(u32, buf[ph..][0..4], s.ptype, .little);
        std.mem.writeInt(u32, buf[ph + 4 ..][0..4], s.flags, .little);
        std.mem.writeInt(u64, buf[ph + 8 ..][0..8], off, .little);
        std.mem.writeInt(u64, buf[ph + 16 ..][0..8], s.vaddr, .little);
        std.mem.writeInt(u64, buf[ph + 24 ..][0..8], s.vaddr, .little);
        std.mem.writeInt(u64, buf[ph + 32 ..][0..8], s.filesz, .little);
        std.mem.writeInt(u64, buf[ph + 40 ..][0..8], s.memsz, .little);
        if (s.offset == null) {
            for (buf[data_at..][0..s.filesz], 0..) |*b, k| b.* = @truncate(i * 16 + k);
            data_at += s.filesz;
        }
        len = @max(len, data_at);
    }
    return buf[0..len];
}

const text_seg: TestSeg = .{ .vaddr = 0x400000, .filesz = 100, .memsz = 100, .flags = PF_R | PF_X };
const data_seg: TestSeg = .{ .vaddr = 0x401000, .filesz = 10, .memsz = 0x3000, .flags = PF_R | PF_W };

test "a text and a data segment" {
    var buf: [4096]u8 = undefined;
    const bytes = build(&buf, 0x400010, &.{ text_seg, .{ .vaddr = 0, .filesz = 0, .memsz = 0, .flags = 0, .ptype = 7 }, data_seg });
    const img = try parse(bytes);
    try testing.expectEqual(@as(u64, 0x400010), img.entry);
    try testing.expectEqual(@as(usize, 2), img.count);
    try testing.expectEqual(@as(u64, 0x401000), img.segments()[1].vaddr);
    try testing.expectEqual(@as(u64, 0x3000), img.segments()[1].memsz);
    try testing.expectEqual(@as(u64, 0x404000), img.end());
    const d = img.segments()[1].data(bytes);
    try testing.expectEqual(@as(usize, 10), d.len);
    // The third program header's bytes (build's pattern: 16 * index).
    try testing.expectEqual(@as(u8, 32), d[0]);
    try testing.expectEqual(@as(u8, 1), img.segments()[0].data(bytes)[1]);
}

test "not ELF, truncated, or not for x86_64" {
    var buf: [4096]u8 = undefined;
    try testing.expectError(error.NotElf, parse("hello"));
    try testing.expectError(error.NotElf, parse(""));
    const good = build(&buf, 0x400010, &.{text_seg});
    try testing.expectError(error.Truncated, parse(good[0..40]));
    try testing.expectError(error.Truncated, parse(good[0 .. ehdr_size + 10]));
    try testing.expectError(error.Truncated, parse(good[0 .. good.len - 1]));
    inline for (.{ .{ 4, 1 }, .{ 5, 2 }, .{ 6, 0 }, .{ 16, 3 }, .{ 18, 3 }, .{ 20, 2 }, .{ 54, 40 } }) |f| {
        _ = build(&buf, 0x400010, &.{text_seg});
        buf[f[0]] = f[1];
        try testing.expectError(error.Unsupported, parse(good));
    }
}

test "the program headers past the end" {
    var buf: [4096]u8 = undefined;
    const bytes = build(&buf, 0x400010, &.{text_seg});
    std.mem.writeInt(u64, buf[32..40], std.math.maxInt(u64) - 8, .little);
    try testing.expectError(error.Truncated, parse(bytes));
    std.mem.writeInt(u64, buf[32..40], 4000, .little);
    try testing.expectError(error.Truncated, parse(bytes));
}

test "segments that cannot be loaded" {
    var buf: [4096]u8 = undefined;
    const bad = [_]struct { seg: TestSeg, err: Error }{
        // More in the file than in memory.
        .{ .seg = .{ .vaddr = 0x401000, .filesz = 20, .memsz = 10, .flags = PF_R }, .err = error.BadSegment },
        // File bytes past the end of the image.
        .{ .seg = .{ .vaddr = 0x401000, .filesz = 20, .memsz = 20, .flags = PF_R, .offset = 4090 }, .err = error.Truncated },
        // An offset that wraps.
        .{ .seg = .{ .vaddr = 0x401000, .filesz = 20, .memsz = 20, .flags = PF_R, .offset = std.math.maxInt(u64) - 4 }, .err = error.BadSegment },
        // An address that wraps, or reaches past user space.
        .{ .seg = .{ .vaddr = std.math.maxInt(u64) - 0xfff, .filesz = 0, .memsz = 0x2000, .flags = PF_R }, .err = error.BadSegment },
        .{ .seg = .{ .vaddr = user_top - 0x1000, .filesz = 0, .memsz = 0x1001, .flags = PF_R }, .err = error.BadSegment },
        // Sharing the text segment's page, or before it.
        .{ .seg = .{ .vaddr = 0x400800, .filesz = 0, .memsz = 8, .flags = PF_R }, .err = error.BadSegment },
        .{ .seg = .{ .vaddr = 0x300000, .filesz = 0, .memsz = 8, .flags = PF_R }, .err = error.BadSegment },
    };
    for (bad) |b| {
        try testing.expectError(b.err, parse(build(&buf, 0x400010, &.{ text_seg, b.seg })));
    }
    // Ending exactly at the top of user space is allowed.
    _ = try parse(build(&buf, 0x400010, &.{ text_seg, .{ .vaddr = user_top - 0x1000, .filesz = 0, .memsz = 0x1000, .flags = PF_R } }));
    // Page 0.
    try testing.expectError(error.BadSegment, parse(build(&buf, 0x10, &.{.{ .vaddr = 0, .filesz = 0, .memsz = 0x100, .flags = PF_R | PF_X }})));
}

test "the entry point, and the number of segments" {
    var buf: [4096]u8 = undefined;
    // In a data segment, past the text, or before it.
    try testing.expectError(error.BadEntry, parse(build(&buf, 0x401000, &.{ text_seg, data_seg })));
    try testing.expectError(error.BadEntry, parse(build(&buf, 0x400064, &.{ text_seg, data_seg })));
    try testing.expectError(error.BadEntry, parse(build(&buf, 0x3fffff, &.{ text_seg, data_seg })));
    try testing.expectError(error.BadSegmentCount, parse(build(&buf, 0x400010, &.{})));
    try testing.expectError(error.BadSegmentCount, parse(build(&buf, 0x400010, &.{.{ .vaddr = 0x400000, .filesz = 0, .memsz = 0, .flags = PF_X }})));
    var many: [max_segments + 1]TestSeg = undefined;
    for (&many, 0..) |*s, i| s.* = .{ .vaddr = 0x400000 + i * 0x1000, .filesz = 0, .memsz = 8, .flags = PF_R | PF_X };
    try testing.expectError(error.BadSegmentCount, parse(build(&buf, 0x400000, &many)));
    _ = try parse(build(&buf, 0x400000, many[0..max_segments]));
}

// SPDX-License-Identifier: BSD-2-Clause AND MIT
//
// M18 step 2: AMD's firmware files for a card, taken apart into what is handed to the
// card, each piece by itself. The files are AMD's and not in this repository
// (tools/ref/amd-firmware.sh); only the headers in front are read.
//
// The headers and what Linux takes from them follow its amdgpu driver, v7.3
// (drivers/gpu/drm/amd/amdgpu/amdgpu_ucode.h, amdgpu_ucode.c, amdgpu_psp.c and
// amdgpu_rlc.c), which has this licence (MIT):
//
// Copyright 2012 Advanced Micro Devices, Inc.
// Copyright 2014 Advanced Micro Devices, Inc.
// Copyright 2016 Advanced Micro Devices, Inc.
// Copyright 2008 Red Hat Inc.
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

/// The files, by the ends of their names.
pub const Kind = enum { sos, ta, smc, rlc, pfp, me, ce, mec, mec2, sdma, dmcub, vcn };

/// What a piece is.
pub const Name = enum {
    // sos: the security processor's own. The boot loader on the card takes these,
    // but for `toc`, which its system gets.
    sys,
    sos,
    toc,
    kdb,
    spl,
    rl,
    // ta: programs for the security processor's system.
    asd,
    xgmi,
    ras,
    hdcp,
    dtm,
    rap,
    securedisplay,
    xgmi_aux,
    // The power controller.
    smc,
    // rlc: what starts the engines, and its lists and memories.
    rlc,
    rlc_list_cntl,
    rlc_list_gpm,
    rlc_list_srm,
    rlc_iram,
    rlc_dram,
    rlc_p,
    rlc_v,
    tap_delays,
    tap_delays_se0,
    tap_delays_se1,
    tap_delays_se2,
    tap_delays_se3,
    // The graphics and compute engines; the latter's with a table by itself.
    pfp,
    me,
    ce,
    mec,
    mec_table,
    mec2,
    mec2_table,
    // The copy engine, the display's processor, and video.
    sdma,
    dmcub,
    vcn,
};

pub const Piece = struct { name: Name, bytes: []const u8 };

pub const File = struct {
    /// As Linux reports it in fw_version. For `ta` that is the version of `asd`.
    version: u32,
    pieces: []const Piece,

    pub fn find(f: File, name: Name) ?[]const u8 {
        for (f.pieces) |p| if (p.name == name) return p.bytes;
        return null;
    }
};

/// Enough for the pieces of any file.
pub const max_pieces = 16;

pub const Error = error{
    /// Not as long as it says; Linux looks at that too, but for `rlc`.
    WrongLength,
    /// A form of the header that is not known here.
    UnknownForm,
    /// A piece, or a word of the header, is not where it can be.
    BadPlace,
    /// A piece that has to be there is empty.
    Missing,
    TooMany,
};

// Words of the header that all files have.
const header_size = 0;
const form_major_minor = 2;
const version_word = 4;
const payload_size = 5;
const payload_offset = 6;
const common_words = 8;

/// A piece whose place is in two words of the header.
const Place = struct { name: Name, offset: usize, size: usize, first: u16 = 0, last: u16 = 0xffff };

/// Offsets from the payload's start. `sys` is what is before `sos`.
const sos_places = [_]Place{
    .{ .name = .sos, .offset = 9, .size = 10 },
    .{ .name = .toc, .offset = 12, .size = 13 },
    .{ .name = .kdb, .offset = 15, .size = 16 },
    .{ .name = .spl, .offset = 18, .size = 19 },
    .{ .name = .rl, .offset = 21, .size = 22 },
};

/// Offsets from the file's start. The minor number of the form says which there are.
const rlc_places = [_]Place{
    .{ .name = .rlc_list_cntl, .offset = 30, .size = 29, .first = 1 },
    .{ .name = .rlc_list_gpm, .offset = 34, .size = 33, .first = 1 },
    .{ .name = .rlc_list_srm, .offset = 38, .size = 37, .first = 1 },
    .{ .name = .rlc_iram, .offset = 40, .size = 39, .first = 2 },
    .{ .name = .rlc_dram, .offset = 42, .size = 41, .first = 2 },
    .{ .name = .rlc_p, .offset = 46, .size = 45, .first = 3, .last = 3 },
    .{ .name = .rlc_v, .offset = 50, .size = 49, .first = 3, .last = 3 },
    .{ .name = .tap_delays, .offset = 52, .size = 51, .first = 4 },
    .{ .name = .tap_delays_se0, .offset = 54, .size = 53, .first = 4 },
    .{ .name = .tap_delays_se1, .offset = 56, .size = 55, .first = 4 },
    .{ .name = .tap_delays_se2, .offset = 58, .size = 57, .first = 4 },
    .{ .name = .tap_delays_se3, .offset = 60, .size = 59, .first = 4 },
};

/// Of the types in `ta`, from 1 on.
const ta_names = [_]Name{ .asd, .xgmi, .ras, .hdcp, .dtm, .rap, .securedisplay, .xgmi_aux };

const Reader = struct {
    file: []const u8,
    /// Where the payload starts: the header is before, all pieces are after.
    payload: usize,
    room: *[max_pieces]Piece,
    len: usize = 0,

    fn word(r: *const Reader, i: usize) Error!u32 {
        if (r.payload / 4 <= i) return error.BadPlace;
        return std.mem.readInt(u32, r.file[4 * i ..][0..4], .little);
    }

    /// Nothing, if it is empty.
    fn add(r: *Reader, name: Name, at: u64, size: u64) Error!void {
        if (size == 0) return;
        if (at < r.payload or r.file.len < at or r.file.len - at < size) return error.BadPlace;
        if (r.len == max_pieces) return error.TooMany;
        r.room[r.len] = .{ .name = name, .bytes = r.file[@intCast(at)..][0..@intCast(size)] };
        r.len += 1;
    }

    fn need(r: *Reader, name: Name, at: u64, size: u64) Error!void {
        if (size == 0) return error.Missing;
        return r.add(name, at, size);
    }
};

/// The pieces of a file, in `room`; their bytes stay in `file`. Empty ones are left out.
pub fn parse(kind: Kind, file: []const u8, room: *[max_pieces]Piece) Error!File {
    if (file.len < 4 * common_words) return error.WrongLength;
    const common = struct {
        fn word(bytes: []const u8, i: usize) u32 {
            return std.mem.readInt(u32, bytes[4 * i ..][0..4], .little);
        }
    };
    if (common.word(file, header_size) != file.len) return error.WrongLength;
    const payload = common.word(file, payload_offset);
    const size = common.word(file, payload_size);
    if (payload < 4 * common_words or file.len < payload) return error.BadPlace;
    const form = common.word(file, form_major_minor);
    const major: u16 = @truncate(form);
    const minor: u16 = @truncate(form >> 16);
    var version = common.word(file, version_word);
    var r: Reader = .{ .file = file, .payload = payload, .room = room };
    switch (kind) {
        .sos => {
            if (major != 1 or minor != 3) return error.UnknownForm;
            try r.need(.sys, payload, try r.word(sos_places[0].offset));
            for (sos_places, 0..) |p, i| {
                const at = @as(u64, payload) + try r.word(p.offset);
                if (i == 0) try r.need(p.name, at, try r.word(p.size)) else try r.add(p.name, at, try r.word(p.size));
            }
        },
        .ta => {
            if (major != 2 or minor != 0) return error.UnknownForm;
            const count = try r.word(8);
            if (max_pieces < count) return error.TooMany;
            // Four words each: type, version, offset, size.
            for (0..count) |i| {
                const d = 9 + 4 * i;
                const what = try r.word(d);
                if (what == 0 or ta_names.len < what) return error.UnknownForm;
                if (ta_names[what - 1] == .asd) version = try r.word(d + 1);
                try r.need(ta_names[what - 1], @as(u64, payload) + try r.word(d + 2), try r.word(d + 3));
            }
        },
        // Behind the payload there are tables of clocks and voltages, for boards whose
        // own firmware has none.
        .smc => {
            if (major != 1 and major != 2) return error.UnknownForm;
            try r.need(.smc, payload, size);
        },
        .rlc => {
            if (major != 2 or 4 < minor) return error.UnknownForm;
            for (rlc_places) |p| {
                if (minor < p.first or p.last < minor) continue;
                try r.add(p.name, try r.word(p.offset), try r.word(p.size));
            }
            try r.need(.rlc, payload, size);
        },
        .pfp, .me, .ce, .sdma, .vcn => {
            if (major != 1) return error.UnknownForm;
            try r.need(switch (kind) {
                .pfp => .pfp,
                .me => .me,
                .ce => .ce,
                .sdma => .sdma,
                else => .vcn,
            }, payload, size);
        },
        .mec, .mec2 => {
            if (major != 1) return error.UnknownForm;
            const first = kind == .mec;
            // In words. Linux takes the table to be the payload's end without looking.
            const table_at = 4 * @as(u64, try r.word(9));
            const table_size = 4 * @as(u64, try r.word(10));
            if (table_at + table_size != size) return error.BadPlace;
            try r.need(if (first) .mec else .mec2, payload, table_at);
            try r.need(if (first) .mec_table else .mec2_table, payload + table_at, table_size);
        },
        // What is behind it is for the driver to put in the processor's memory.
        .dmcub => {
            if (major != 1) return error.UnknownForm;
            const code = try r.word(8);
            if (size < code) return error.BadPlace;
            try r.need(.dmcub, payload, code);
        },
    }
    return .{ .version = version, .pieces = room[0..r.len] };
}

/// A file as AMD's are made, with no byte of theirs: each piece is full of a number of its own.
const Made = struct {
    kind: Kind,
    /// Words after the common ones, by their number.
    words: []const [2]u32,
    form: u32,
    len: u32,
    payload: u32 = 0x100,
    size: u32,
    /// Where the pieces are: from the file's start, in the order they are to come out.
    want: []const struct { Name, u32, u32 },

    fn fill(m: Made, buf: []u8) []u8 {
        const f = buf[0..m.len];
        @memset(f, 0);
        for ([_][2]u32{ .{ 0, m.len }, .{ 1, 0x20 }, .{ 2, m.form }, .{ 4, 0x12345678 }, .{ 5, m.size }, .{ 6, m.payload } }) |w| set(f, w[0], w[1]);
        for (m.words) |w| set(f, w[0], w[1]);
        for (m.want, 1..) |w, i| @memset(f[w[1]..][0..w[2]], @intCast(i));
        return f;
    }

    fn set(f: []u8, i: u32, value: u32) void {
        std.mem.writeInt(u32, f[4 * i ..][0..4], value, .little);
    }
};

const made = [_]Made{
    .{
        .kind = .sos,
        .form = 0x3_0001,
        .len = 0x500,
        .size = 0x400,
        .words = &.{
            .{ 9, 0x80 }, .{ 10, 0x70 }, // sos
            .{ 12, 0xf0 }, .{ 13, 0x11 }, // toc
            .{ 15, 0x110 }, .{ 16, 0x20 }, // kdb
            .{ 18, 0x200 }, .{ 19, 0x30 }, // spl
            .{ 21, 0x3f0 }, .{ 22, 0x10 }, // rl
            .{ 23, 7 }, .{ 24, 0xffff_ffff }, .{ 25, 0xffff_ffff }, // for another chip
        },
        .want = &.{ .{ .sys, 0x100, 0x80 }, .{ .sos, 0x180, 0x70 }, .{ .toc, 0x1f0, 0x11 }, .{ .kdb, 0x210, 0x20 }, .{ .spl, 0x300, 0x30 }, .{ .rl, 0x4f0, 0x10 } },
    },
    // An empty piece is none.
    .{ .kind = .sos, .form = 0x3_0001, .len = 0x500, .size = 0x400, .words = &.{
        .{ 9, 0x80 }, .{ 10, 0x70 }, .{ 12, 0xf0 }, .{ 13, 0x11 }, .{ 15, 0x110 }, .{ 16, 0x20 }, .{ 18, 0x200 }, .{ 19, 0x30 },
    }, .want = &.{ .{ .sys, 0x100, 0x80 }, .{ .sos, 0x180, 0x70 }, .{ .toc, 0x1f0, 0x11 }, .{ .kdb, 0x210, 0x20 }, .{ .spl, 0x300, 0x30 } } },
    .{ .kind = .ta, .form = 0x0_0002, .len = 0x300, .size = 0x200, .words = &.{
        .{ 4, 0 },
        .{ 8, 8 },
        .{ 10, 0x12345678 },
        .{ 14, 1 },
        .{ 9, 1 },
        .{ 11, 0 },
        .{ 12, 0x20 },
        .{ 13, 8 },
        .{ 15, 0x20 },
        .{ 16, 0x20 },
        .{ 17, 3 },
        .{ 19, 0x40 },
        .{ 20, 0x20 },
        .{ 21, 4 },
        .{ 23, 0x60 },
        .{ 24, 0x20 },
        .{ 25, 5 },
        .{ 27, 0x80 },
        .{ 28, 0x20 },
        .{ 29, 6 },
        .{ 31, 0xa0 },
        .{ 32, 0x20 },
        .{ 33, 7 },
        .{ 35, 0xc0 },
        .{ 36, 0x20 },
        .{ 37, 2 },
        .{ 39, 0x1f0 },
        .{ 40, 0x10 },
    }, .want = &.{ .{ .asd, 0x100, 0x20 }, .{ .xgmi_aux, 0x120, 0x20 }, .{ .ras, 0x140, 0x20 }, .{ .hdcp, 0x160, 0x20 }, .{ .dtm, 0x180, 0x20 }, .{ .rap, 0x1a0, 0x20 }, .{ .securedisplay, 0x1c0, 0x20 }, .{ .xgmi, 0x2f0, 0x10 } } },
    // Tables behind the payload, and a length that is no multiple of four.
    .{ .kind = .smc, .form = 0x0_0002, .len = 0x2c6, .size = 0x100, .words = &.{ .{ 9, 0x200 }, .{ 10, 0xc6 } }, .want = &.{.{ .smc, 0x100, 0x100 }} },
    .{ .kind = .rlc, .form = 0x4_0002, .len = 0x400, .size = 0x40, .words = &rlc_words, .want = &(rlc_first ++ .{
        .{ Name.tap_delays, 0x320, 0x10 },     .{ Name.tap_delays_se0, 0x330, 0x10 }, .{ Name.tap_delays_se1, 0x340, 0x10 },
        .{ Name.tap_delays_se2, 0x350, 0x10 }, .{ Name.tap_delays_se3, 0x3f0, 0x10 }, .{ Name.rlc, 0x100, 0x40 },
    }) },
    // The same words mean something else, or nothing, in other forms.
    .{ .kind = .rlc, .form = 0x3_0002, .len = 0x400, .size = 0x40, .words = &rlc_words, .want = &(rlc_first ++ .{ .{ Name.rlc_p, 0x300, 0x10 }, .{ Name.rlc_v, 0x310, 0x10 }, .{ Name.rlc, 0x100, 0x40 } }) },
    .{ .kind = .rlc, .form = 0x2_0002, .len = 0x400, .size = 0x40, .words = &rlc_words, .want = &(rlc_first ++ .{.{ Name.rlc, 0x100, 0x40 }}) },
    .{ .kind = .rlc, .form = 0x1_0002, .len = 0x400, .size = 0x40, .words = &rlc_words, .want = &(rlc_first[0..3].* ++ .{.{ Name.rlc, 0x100, 0x40 }}) },
    .{ .kind = .rlc, .form = 0x0_0002, .len = 0x400, .size = 0x40, .words = &rlc_words, .want = &.{.{ .rlc, 0x100, 0x40 }} },
    .{ .kind = .pfp, .form = 0x0_0001, .len = 0x180, .size = 0x80, .words = &.{}, .want = &.{.{ .pfp, 0x100, 0x80 }} },
    .{ .kind = .me, .form = 0x0_0001, .len = 0x180, .size = 0x80, .words = &.{}, .want = &.{.{ .me, 0x100, 0x80 }} },
    .{ .kind = .ce, .form = 0x0_0001, .len = 0x180, .size = 0x80, .words = &.{}, .want = &.{.{ .ce, 0x100, 0x80 }} },
    .{ .kind = .mec, .form = 0x0_0001, .len = 0x180, .size = 0x80, .words = &.{ .{ 9, 0x18 }, .{ 10, 8 } }, .want = &.{ .{ .mec, 0x100, 0x60 }, .{ .mec_table, 0x160, 0x20 } } },
    .{ .kind = .mec2, .form = 0x0_0001, .len = 0x180, .size = 0x80, .words = &.{ .{ 9, 0x18 }, .{ 10, 8 } }, .want = &.{ .{ .mec2, 0x100, 0x60 }, .{ .mec2_table, 0x160, 0x20 } } },
    // Its payload elsewhere.
    .{ .kind = .sdma, .form = 0x1_0001, .len = 0x180, .payload = 0x40, .size = 0x140, .words = &.{}, .want = &.{.{ .sdma, 0x40, 0x140 }} },
    .{ .kind = .dmcub, .form = 0x0_0001, .len = 0x180, .size = 0x80, .words = &.{ .{ 8, 0x70 }, .{ 9, 0x10 } }, .want = &.{.{ .dmcub, 0x100, 0x70 }} },
    .{ .kind = .vcn, .form = 0x0_0001, .len = 0x180, .size = 0x80, .words = &.{}, .want = &.{.{ .vcn, 0x100, 0x80 }} },
};

const rlc_words = [_][2]u32{
    .{ 29, 0x10 }, .{ 30, 0x200 }, .{ 33, 0x20 }, .{ 34, 0x210 }, .{ 37, 0x30 }, .{ 38, 0x230 }, .{ 39, 0x40 }, .{ 40, 0x260 },
    .{ 41, 0x50 }, .{ 42, 0x2a0 }, .{ 45, 0x10 }, .{ 46, 0x300 }, .{ 49, 0x10 }, .{ 50, 0x310 }, .{ 51, 0x10 }, .{ 52, 0x320 },
    .{ 53, 0x10 }, .{ 54, 0x330 }, .{ 55, 0x10 }, .{ 56, 0x340 }, .{ 57, 0x10 }, .{ 58, 0x350 }, .{ 59, 0x10 }, .{ 60, 0x3f0 },
};
const rlc_first = [_]struct { Name, u32, u32 }{ .{ .rlc_list_cntl, 0x200, 0x10 }, .{ .rlc_list_gpm, 0x210, 0x20 }, .{ .rlc_list_srm, 0x230, 0x30 }, .{ .rlc_iram, 0x260, 0x40 }, .{ .rlc_dram, 0x2a0, 0x50 } };

const testing = std.testing;

test "the pieces of a file" {
    var buf: [0x500]u8 = undefined;
    var room: [max_pieces]Piece = undefined;
    for (made) |m| {
        const file = m.fill(&buf);
        const got = try parse(m.kind, file, &room);
        try testing.expectEqual(@as(u32, 0x12345678), got.version);
        try testing.expectEqual(m.want.len, got.pieces.len);
        for (m.want, got.pieces, 1..) |w, p, i| {
            try testing.expectEqual(w[0], p.name);
            try testing.expectEqual(w[1], @intFromPtr(p.bytes.ptr) - @intFromPtr(file.ptr));
            try testing.expectEqual(w[2], p.bytes.len);
            for (p.bytes) |b| try testing.expectEqual(i, b);
            try testing.expectEqual(p.bytes, got.find(w[0]).?);
        }
        try testing.expectEqual(null, got.find(if (m.kind == .vcn) .sos else .vcn));
    }
}

test "a file that is not whole" {
    var buf: [0x500]u8 = undefined;
    var room: [max_pieces]Piece = undefined;
    for (made) |m| {
        const file = m.fill(&buf);
        for (0..file.len) |len| try testing.expectError(error.WrongLength, parse(m.kind, file[0..len], &room));
    }
}

// Any word of the header with any of these in it: refused, or all pieces are after the
// header and in the file.
test "a header with a wrong word" {
    var buf: [0x500]u8 = undefined;
    var room: [max_pieces]Piece = undefined;
    for (made) |m| {
        for (0..64) |i| {
            for ([_]u32{ 0, 1, 2, 3, 8, 9, 16, 17, 0x1f, 0x20, 0x24, 0xfc, 0xff, 0x101, 0x180, 0x400, 0x4ff, 0x500, 0x501, 0x3fff_ffff, 0x4000_0000, 0x7fff_ffff, 0x8000_0000, 0xffff_ff00, 0xffff_ffff }) |value| {
                const file = m.fill(&buf);
                if (m.payload <= 4 * i) continue;
                Made.set(file, @intCast(i), value);
                const got = parse(m.kind, file, &room) catch continue;
                const payload = std.mem.readInt(u32, file[24..28], .little);
                for (got.pieces) |p| {
                    const at = @intFromPtr(p.bytes.ptr) - @intFromPtr(file.ptr);
                    try testing.expect(p.bytes.len != 0 and payload <= at and at + p.bytes.len <= file.len);
                }
            }
        }
    }
}

test "a file that ends before its payload" {
    var room: [max_pieces]Piece = undefined;
    for (std.enums.values(Kind)) |kind| {
        var file: [4 * common_words]u8 = @splat(0);
        for ([_][2]u32{ .{ 0, file.len }, .{ 2, if (kind == .sos) 0x3_0001 else if (kind == .ta or kind == .rlc) 2 else 1 }, .{ 5, 0x80 }, .{ 6, 0x100 } }) |w| Made.set(&file, w[0], w[1]);
        try testing.expectError(error.BadPlace, parse(kind, &file, &room));
    }
}

test "what is refused" {
    var buf: [0x500]u8 = undefined;
    var room: [max_pieces]Piece = undefined;
    const Case = struct { Kind, u32, u32, Error };
    for ([_]Case{
        .{ .sos, 2, 0x2_0001, error.UnknownForm },
        .{ .sos, 2, 0x0_0002, error.UnknownForm },
        .{ .sos, 9, 0, error.Missing }, // sys
        .{ .sos, 10, 0, error.Missing }, // sos
        .{ .sos, 10, 0x381, error.BadPlace },
        .{ .sos, 12, 0xffff_ff10, error.BadPlace }, // would wrap round to the file
        .{ .sos, 6, 0x40, error.BadPlace }, // the header reaches into the payload
        .{ .sos, 6, 0x1c, error.BadPlace },
        .{ .sos, 6, 0x501, error.BadPlace },
        .{ .ta, 2, 0x0_0001, error.UnknownForm },
        .{ .ta, 2, 0x1_0002, error.UnknownForm },
        .{ .ta, 8, 17, error.TooMany },
        .{ .ta, 8, 14, error.UnknownForm }, // an entry of type 0
        .{ .ta, 9, 0, error.UnknownForm },
        .{ .ta, 9, 9, error.UnknownForm },
        .{ .ta, 12, 0, error.Missing },
        .{ .smc, 2, 3, error.UnknownForm },
        .{ .smc, 5, 0, error.Missing },
        .{ .rlc, 2, 0x5_0002, error.UnknownForm },
        .{ .rlc, 2, 0x4_0001, error.UnknownForm },
        .{ .rlc, 30, 0xff, error.BadPlace }, // in the header
        .{ .rlc, 5, 0, error.Missing },
        .{ .pfp, 2, 2, error.UnknownForm },
        .{ .mec, 2, 2, error.UnknownForm },
        .{ .mec, 10, 7, error.BadPlace }, // the table is not the end
        .{ .mec, 9, 0x4000_0018, error.BadPlace }, // would wrap round to the right place
        .{ .dmcub, 2, 2, error.UnknownForm },
        .{ .dmcub, 5, 0x6f, error.BadPlace }, // more code than payload
        .{ .dmcub, 8, 0, error.Missing },
    }) |c| {
        const m = for (made) |m| {
            if (m.kind == c[0]) break m;
        } else unreachable;
        const file = m.fill(&buf);
        Made.set(file, c[1], c[2]);
        testing.expectError(c[3], parse(c[0], file, &room)) catch |e| {
            std.debug.print("{t}, word {d}: 0x{x}\n", .{ c[0], c[1], c[2] });
            return e;
        };
    }
}

// SPDX-License-Identifier: BSD-2-Clause AND MIT
//
// M18 step 4: what the card's own firmware (its BIOS) says that a driver has to know before
// it starts the security processor: whether the card's memory is to be trained again, and how
// much of the memory's end belongs to the firmware.
//
// The machine's firmware hands the card's BIOS over in an ACPI table, VFCT. Where things are in
// both is from Linux's amdgpu driver, v7.3 (drivers/gpu/drm/amd/amdgpu/amdgpu_bios.c,
// amdgpu_atomfirmware.c, and drivers/gpu/drm/amd/include/atomfirmware.h), which has this
// licence (MIT):
//
// Copyright 2008 Advanced Micro Devices, Inc.
// Copyright 2008 Red Hat Inc.
// Copyright 2009 Jerome Glisse.
// Copyright 2016 Advanced Micro Devices, Inc.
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
// Only tables of data are read, no code. Every place in them is checked. Has host tests.

const std = @import("std");

pub const Card = struct { bus: u8, dev: u8, func: u8, vendor: u16, device: u16 };

pub const Needs = struct {
    /// The memory was trained in a first stage only; the driver has the second one done.
    training: bool,
    /// How much of the memory's end is the firmware's, in bytes.
    reserved: u64,
};

pub const Error = error{
    /// The table has no BIOS for this card.
    NoBios,
    /// A place in the table or the BIOS is outside of it.
    BadPlace,
    /// The BIOS, or its table for this, is of a form not known here.
    UnknownForm,
};

// In VFCT: where the first image's header is. Its words: the card's place, three of them;
// vendor and device; two for the board; a revision; the image's length.
const first_image = 52;
const image_header = 28;

fn half(b: []const u8, at: usize) Error!u16 {
    if (b.len < 2 or b.len - 2 < at) return error.BadPlace;
    return std.mem.readInt(u16, b[at..][0..2], .little);
}

fn word(b: []const u8, at: usize) Error!u32 {
    if (b.len < 4 or b.len - 4 < at) return error.BadPlace;
    return std.mem.readInt(u32, b[at..][0..4], .little);
}

/// The card's BIOS in `vfct`, a checked table.
pub fn find(vfct: []const u8, card: Card) Error![]const u8 {
    var at: usize = try word(vfct, first_image);
    while (at < vfct.len and image_header <= vfct.len - at) {
        const len = try word(vfct, at + 24);
        if (len == 0) break;
        const start = at + image_header;
        if (vfct.len - start < len) return error.BadPlace;
        if (try word(vfct, at) == card.bus and try word(vfct, at + 4) == card.dev and try word(vfct, at + 8) == card.func and
            try half(vfct, at + 12) == card.vendor and try half(vfct, at + 14) == card.device) return vfct[start..][0..len];
        at = start + len;
    }
    return error.NoBios;
}

/// What `bios` says about the memory.
pub fn needs(bios: []const u8) Error!Needs {
    if (try half(bios, 0) != 0xaa55) return error.UnknownForm;
    const header = try half(bios, 0x48);
    if (try word(bios, @as(usize, header) + 4) != std.mem.readInt(u32, "ATOM", .little)) return error.UnknownForm;
    const tables = try half(bios, @as(usize, header) + 32);
    // The fifth of the tables of data: firmwareinfo.
    const info: usize = try half(bios, @as(usize, tables) + 4 + 2 * 4);
    if (info == 0) return error.UnknownForm;
    const len = try half(bios, info);
    const form = try half(bios, info + 2);
    // 3.4; its length covers what is read.
    if (form != 0x0403 or len < 88) return error.UnknownForm;
    return .{
        .training = try word(bios, info + 16) & 0x400 != 0,
        .reserved = @as(u64, try word(bios, info + 84)) << 10,
    };
}

/// Whether the card's own notes, 1 MiB before the memory's end, say that no second stage is
/// wanted. Without them it is, if the BIOS says so.
pub fn forbidsTraining(notes: []const u8) Error!bool {
    if (try half(notes, 0) != 0x0ed5) return false;
    const count = try half(notes, 4);
    // Linux takes that for no notes.
    if (0x40 <= count) return false;
    for (0..count) |i| {
        const entry = 8 + 8 * i;
        if (try word(notes, entry) != 5) continue;
        if (try half(notes, entry + 6) < 4) return false;
        return try word(notes, try half(notes, entry + 4)) & 2 == 0;
    }
    return false;
}

/// How much of the notes `forbidsTraining` may look at.
pub const notes_len = 0x10000 + 4;
pub const notes_from_end = 1 << 20;

// ---- Host tests ----

const testing = std.testing;

/// A table with two BIOSes, of no card: made up.
fn example(room: *[1024]u8) []u8 {
    @memset(room, 0);
    const w = struct {
        fn half(b: []u8, at: usize, v: u16) void {
            std.mem.writeInt(u16, b[at..][0..2], v, .little);
        }
        fn word(b: []u8, at: usize, v: u32) void {
            std.mem.writeInt(u32, b[at..][0..4], v, .little);
        }
    };
    w.word(room, first_image, 76);
    for ([_]usize{ 76, 76 + image_header + 0x180 }, [_]u32{ 3, 8 }, [_]u16{ 0x73df, 0x743f }) |at, bus, device| {
        w.word(room, at, bus);
        w.half(room, at + 12, 0x1002);
        w.half(room, at + 14, device);
        w.word(room, at + 24, 0x180);
        const b = room[at + image_header ..][0..0x180];
        w.half(b, 0, 0xaa55);
        w.half(b, 0x48, 0x60);
        @memcpy(b[0x64..0x68], "ATOM");
        w.half(b, 0x60 + 32, 0x90);
        w.half(b, 0x90 + 12, 0x100);
        w.half(b, 0x100, 108);
        b[0x102] = 3;
        b[0x103] = 4;
        w.word(b, 0x110, if (bus == 8) 0x45401 else 0x45001);
        w.word(b, 0x154, if (bus == 8) 0xc00 else 0x400);
    }
    return room[0 .. 76 + 2 * (image_header + 0x180)];
}

const eight: Card = .{ .bus = 8, .dev = 0, .func = 0, .vendor = 0x1002, .device = 0x743f };

test "what the BIOS says" {
    var room: [1024]u8 = undefined;
    const table = example(&room);
    const bios = try find(table, eight);
    try testing.expectEqual(Needs{ .training = true, .reserved = 3 << 20 }, try needs(bios));
    const other: Card = .{ .bus = 3, .dev = 0, .func = 0, .vendor = 0x1002, .device = 0x73df };
    try testing.expectEqual(Needs{ .training = false, .reserved = 1 << 20 }, try needs(try find(table, other)));
    // Any difference in the card is another card.
    inline for (.{ "bus", "dev", "func", "vendor", "device" }) |f| {
        var c = eight;
        @field(c, f) += 1;
        try testing.expectError(error.NoBios, find(table, c));
    }
    // Cut off anywhere, it is refused, not read past its end.
    for (0..table.len) |n| {
        const b = find(table[0..n], eight) catch continue;
        _ = b;
        return error.TestUnexpectedResult;
    }
    for (0..0x158) |n| _ = needs(bios[0..n]) catch continue;
    try testing.expectError(error.BadPlace, needs(bios[0..0x157]));
    _ = try needs(bios[0..0x158]);
}

test "a BIOS that is not as expected" {
    for ([_]struct { usize, u8, Error }{
        .{ 0, 0, error.UnknownForm }, // no signature
        .{ 0x64, 'B', error.UnknownForm }, // not ATOM
        .{ 0x9d, 0, error.UnknownForm }, // no such table
        .{ 0x100, 87, error.UnknownForm }, // too short
        .{ 0x102, 4, error.UnknownForm },
        .{ 0x103, 5, error.UnknownForm },
        .{ 0x49, 0xff, error.BadPlace },
        .{ 0x81, 0xff, error.BadPlace },
        .{ 0x9d, 0xff, error.BadPlace },
    }) |c| {
        var room: [1024]u8 = undefined;
        const bios = @constCast(try find(example(&room), eight));
        bios[c[0]] = c[1];
        try testing.expectError(c[2], needs(bios));
    }
}

test "the card's notes" {
    var notes = [_]u8{ 0xd5, 0x0e, 0, 1, 2, 0, 0, 0 } ++ [_]u8{ 6, 0, 0, 0, 0x30, 0, 4, 0 } ++ [_]u8{ 5, 0, 0, 0, 0x20, 0, 4, 0 } ++
        [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0 } ++ [_]u8{ 1, 0, 0, 0 };
    try testing.expect(try forbidsTraining(&notes));
    notes[0x20] = 3;
    try testing.expect(!try forbidsTraining(&notes));
    notes[0x20] = 1;
    // None: no mark, too many, none of this kind, or one too short.
    for ([_]struct { usize, u8 }{ .{ 0, 0 }, .{ 4, 0x40 }, .{ 4, 1 }, .{ 0x10, 4 }, .{ 0x16, 3 } }) |c| {
        const was = notes[c[0]];
        notes[c[0]] = c[1];
        try testing.expect(!try forbidsTraining(&notes));
        notes[c[0]] = was;
    }
    try testing.expectError(error.BadPlace, forbidsTraining(notes[0..0x23]));
}

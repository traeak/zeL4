// SPDX-License-Identifier: BSD-2-Clause AND MIT
//
// M18 step 3: what state the card is in before a driver does anything to it: whether its
// security processor waits for firmware, where the card's memory is in the card's own
// addresses, and which part of it the screen shows. Only reads.
//
// The registers and what they mean are from Linux's amdgpu driver, v7.3
// (drivers/gpu/drm/amd/amdgpu/psp_v11_0.c, gfxhub_v2_1.c and gmc_v10_0.c, and
// drivers/gpu/drm/amd/include/asic_reg: mp_11_0, gc_10_3_0, mmhub_2_0_0 and dcn_3_0_3),
// which has this licence (MIT):
//
// Copyright 2018 Advanced Micro Devices, Inc.
// Copyright 2019 Advanced Micro Devices, Inc.
// Copyright (C) 2021 Advanced Micro Devices, Inc.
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
//
// Has host tests.

const std = @import("std");
const card = @import("card.zig");
const discovery = @import("discovery.zig");

/// A register, as Linux's headers have it: the part it belongs to, which of the part's bases
/// it counts from, and its number from there.
pub const Register = struct { part: u16, base: u8, number: u32 };

pub const mp0 = 255;
pub const mmhub = 34;
const dmu = 271;

/// What is read, in this order.
pub const Name = enum {
    /// Bit 31: the security processor's boot loader takes a command; the low half is what
    /// came of the last one (C2PMSG_35).
    psp_boot,
    /// Not 0: the security processor's system runs (C2PMSG_81).
    psp_alive,
    /// The card's memory in the card's addresses, first and last piece of 16 MiB, as the
    /// graphics engine, the others, and the display have it.
    gc_base,
    gc_top,
    mm_base,
    mm_top,
    dc_base,
    dc_top,
    /// Bit 0: the screen shows text as a VGA card's.
    vga,
    /// Bit 0: a picture is sent, for each of the two outputs.
    out0,
    out1,
    /// For each of the two that fetch a picture: bits 0 and 2 are blank and off; width and
    /// height; length of a line; address, lower and upper half.
    fetch0,
    size0,
    pitch0,
    low0,
    high0,
    fetch1,
    size1,
    pitch1,
    low1,
    high1,
};

const registers = std.EnumArray(Name, Register).init(.{
    .psp_boot = .{ .part = mp0, .base = 0, .number = 0x63 },
    .psp_alive = .{ .part = mp0, .base = 0, .number = 0x91 },
    .gc_base = .{ .part = discovery.gc, .base = 0, .number = 0x16fc },
    .gc_top = .{ .part = discovery.gc, .base = 0, .number = 0x16fd },
    .mm_base = .{ .part = mmhub, .base = 0, .number = 0x86c },
    .mm_top = .{ .part = mmhub, .base = 0, .number = 0x86d },
    .dc_base = .{ .part = dmu, .base = 2, .number = 0x493 },
    .dc_top = .{ .part = dmu, .base = 2, .number = 0x494 },
    .vga = .{ .part = dmu, .base = 1, .number = 0xc },
    .out0 = .{ .part = dmu, .base = 2, .number = 0x1b41 },
    .out1 = .{ .part = dmu, .base = 2, .number = 0x1bc1 },
    .fetch0 = .{ .part = dmu, .base = 2, .number = 0x5f3 },
    .size0 = .{ .part = dmu, .base = 2, .number = 0x5ea },
    .pitch0 = .{ .part = dmu, .base = 2, .number = 0x607 },
    .low0 = .{ .part = dmu, .base = 2, .number = 0x60a },
    .high0 = .{ .part = dmu, .base = 2, .number = 0x60b },
    .fetch1 = .{ .part = dmu, .base = 2, .number = 0x6cf },
    .size1 = .{ .part = dmu, .base = 2, .number = 0x6c6 },
    .pitch1 = .{ .part = dmu, .base = 2, .number = 0x6e3 },
    .low1 = .{ .part = dmu, .base = 2, .number = 0x6e6 },
    .high1 = .{ .part = dmu, .base = 2, .number = 0x6e7 },
});

pub const Error = error{
    /// The card's table has no such part, or fewer bases for it.
    NoPart,
    /// The part's registers are not among those that are mapped.
    OutOfReach,
};

/// Its number among the card's registers.
pub fn number(parts: []const discovery.Part, name: Name) Error!u32 {
    return numberOf(parts, registers.get(name));
}

pub fn numberOf(parts: []const discovery.Part, r: Register) Error!u32 {
    const part = discovery.find(parts, r.part) orelse return error.NoPart;
    if (part.bases.len / 4 <= r.base) return error.NoPart;
    const base = std.mem.readInt(u32, part.bases[4 * @as(usize, r.base) ..][0..4], .little);
    const n = @as(u64, base) + r.number;
    if (card.register.len / 4 <= n) return error.OutOfReach;
    return @intCast(n);
}

pub const Psp = enum {
    /// Its boot loader waits for a command: as after power-on.
    waits,
    /// Its system runs already: a driver was here since the card was last reset.
    runs,
    /// Neither, for two seconds.
    silent,
};

pub const Memory = struct { base: u64, end: u64 };

pub const Screen = struct {
    /// Which of the two fetches it.
    from: u1,
    /// In the card's memory, from its start.
    at: u64,
    width: u32,
    height: u32,
};

pub const State = struct {
    values: std.EnumArray(Name, u32),
    /// For the boot loader, in milliseconds.
    waited: u32,

    /// Waits at most two seconds for the boot loader, as Linux does, if the system does not run.
    pub fn read(io: anytype, parts: []const discovery.Part) Error!State {
        // All of them first: if one is not to be found, none is read.
        var numbers: std.EnumArray(Name, u32) = .initUndefined();
        for (std.enums.values(Name)) |n| numbers.set(n, try number(parts, n));
        var s: State = .{ .values = .initUndefined(), .waited = 0 };
        for (std.enums.values(Name)) |n| s.values.set(n, io.read(numbers.get(n)));
        while (s.psp() == .silent and s.waited < 2000) : (s.waited += 1) {
            io.wait();
            for ([_]Name{ .psp_boot, .psp_alive }) |n| s.values.set(n, io.read(numbers.get(n)));
        }
        return s;
    }

    pub fn psp(s: State) Psp {
        if (s.values.get(.psp_alive) != 0) return .runs;
        // Ready, and the last command, if there was one, went well.
        return if (s.values.get(.psp_boot) & 0x8000_ffff == 0x8000_0000) .waits else .silent;
    }

    /// Where the card's memory is in its own addresses. `size` is the memory's, in bytes.
    pub fn memory(s: State, size: u64) error{ PartsDisagree, TooSmall }!Memory {
        const mask = 0xff_ffff;
        const base = s.values.get(.gc_base) & mask;
        const top = s.values.get(.gc_top) & mask;
        if (s.values.get(.mm_base) & mask != base or s.values.get(.mm_top) & mask != top) return error.PartsDisagree;
        const m: Memory = .{ .base = @as(u64, base) << 24, .end = (@as(u64, top) + 1) << 24 };
        if (m.end < m.base or m.end - m.base < size) return error.TooSmall;
        return m;
    }

    /// What the screen shows; null if there is no picture, or a VGA card's. `size` is the
    /// memory's, in bytes.
    pub fn screen(s: State, m: Memory, size: u64) error{NotInMemory}!?Screen {
        if (s.values.get(.vga) & 1 != 0) return null;
        if ((s.values.get(.out0) | s.values.get(.out1)) & 1 == 0) return null;
        const names = [2][4]Name{ .{ .fetch0, .size0, .low0, .high0 }, .{ .fetch1, .size1, .low1, .high1 } };
        for (names, 0..) |n, i| {
            if (s.values.get(n[0]) & 0b101 != 0) continue;
            const width = s.values.get(n[1]) & 0x3fff;
            const height = s.values.get(n[1]) >> 16 & 0x3fff;
            if (width == 0 or height == 0) continue;
            const address = @as(u64, s.values.get(n[3]) & 0xffff) << 32 | s.values.get(n[2]);
            if (address < m.base or size <= address - m.base) return error.NotInMemory;
            return .{ .from = @intCast(i), .at = address - m.base, .width = width, .height = height };
        }
        return null;
    }
};

/// The screen that the boot loader handed over: the start of the bootinfo's block for it,
/// Multiboot 2's words.
pub const Handed = struct {
    address: u64,
    pitch: u32,
    width: u32,
    height: u32,

    pub fn of(block: []const u8) ?Handed {
        if (block.len < 20) return null;
        return .{
            .address = std.mem.readInt(u64, block[0..8], .little),
            .pitch = std.mem.readInt(u32, block[8..12], .little),
            .width = std.mem.readInt(u32, block[12..16], .little),
            .height = std.mem.readInt(u32, block[16..20], .little),
        };
    }

    /// Where it is in the card's memory, which starts at `bar`; null if it is not this card's.
    pub fn in(h: Handed, bar: u64, len: u64) ?u64 {
        return if (h.address < bar or len <= h.address - bar) null else h.address - bar;
    }
};

/// Whether the screen shows what is at `at` in the card's memory.
pub fn shows(screen: ?Screen, at: u64) error{ NoPicture, AnotherPicture }!void {
    const x = screen orelse return error.NoPicture;
    if (x.at != at) return error.AnotherPicture;
}

/// What the stand-in for a card (pretend.zig) and the tests have in the registers: a card just
/// started, with `mib` of memory and a picture 1 MiB from its start.
pub fn example(name: Name, mib: u32) u32 {
    return switch (name) {
        .psp_boot => 1 << 31,
        .gc_base, .mm_base, .dc_base => 0x8000,
        .gc_top, .mm_top, .dc_top => 0x8000 + (mib - 1) / 16,
        .out0 => 0x1_0001,
        .size0 => 768 << 16 | 1024,
        .pitch0 => 1023,
        .low0 => 0x10_0000,
        .high0 => 0x80,
        .fetch1 => 0b101,
        .psp_alive, .vga, .out1, .fetch0, .size1, .pitch1, .low1, .high1 => 0,
    };
}

// ---- Host tests ----

const testing = std.testing;

const Model = struct {
    values: std.EnumArray(Name, u32),
    numbers: std.EnumArray(Name, u32),
    /// How often it is asked before the boot loader is ready.
    busy: u32 = 0,
    /// Then its system runs, instead.
    runs: bool = false,
    waits: u32 = 0,
    reads: u32 = 0,

    fn init(parts: []const discovery.Part) !Model {
        var m: Model = .{ .values = .initUndefined(), .numbers = .initUndefined() };
        for (std.enums.values(Name)) |n| {
            m.values.set(n, example(n, 4080));
            m.numbers.set(n, try number(parts, n));
        }
        return m;
    }

    pub fn read(m: *Model, r: u32) u32 {
        m.reads += 1;
        for (std.enums.values(Name)) |n| {
            if (m.numbers.get(n) != r) continue;
            if (n == .psp_boot and m.waits < m.busy) return 0x1234;
            if (n == .psp_alive and m.runs and m.busy <= m.waits) return 7;
            return m.values.get(n);
        }
        unreachable;
    }

    pub fn wait(m: *Model) void {
        m.waits += 1;
    }
};

fn navi24(made: *discovery.Made, room: []discovery.Part) ![]discovery.Part {
    made.* = .init(&discovery.navi24);
    return discovery.parse(&made.bytes, room);
}

const size_4080 = 4080 << 20;

test "where the registers are" {
    var made: discovery.Made = undefined;
    var room: [64]discovery.Part = undefined;
    const parts = try navi24(&made, &room);
    // By hand, from the bases in the list of the card of `weak-agent`.
    const want = [_]struct { Name, u32 }{
        .{ .psp_boot, 0x16063 }, .{ .psp_alive, 0x16091 }, .{ .gc_base, 0x295c }, .{ .gc_top, 0x295d },
        .{ .mm_base, 0x1a86c },  .{ .mm_top, 0x1a86d },    .{ .dc_base, 0x3953 }, .{ .dc_top, 0x3954 },
        .{ .vga, 0xcc },         .{ .out0, 0x5001 },       .{ .out1, 0x5081 },    .{ .fetch0, 0x3ab3 },
        .{ .size0, 0x3aaa },     .{ .pitch0, 0x3ac7 },     .{ .low0, 0x3aca },    .{ .high0, 0x3acb },
        .{ .fetch1, 0x3b8f },    .{ .size1, 0x3b86 },      .{ .pitch1, 0x3ba3 },  .{ .low1, 0x3ba6 },
        .{ .high1, 0x3ba7 },
    };
    try testing.expectEqual(std.enums.values(Name).len, want.len);
    for (want) |w| try testing.expectEqual(w[1], try number(parts, w[0]));

    try testing.expectError(error.NoPart, number(parts[0..5], .psp_boot));
    var changed = [1]discovery.Part{discovery.find(parts, dmu).?};
    changed[0].bases = changed[0].bases[0..8];
    try testing.expectEqual(@as(u32, 0xcc), try number(&changed, .vga));
    try testing.expectError(error.NoPart, number(&changed, .out0));
    changed[0].bases = &.{ 0, 0, 0, 0, 0, 0, 0, 0, 0xbf, 0xe4, 1, 0 };
    try testing.expectError(error.OutOfReach, number(&changed, .out0));
    changed[0].bases = &.{ 0, 0, 0, 0, 0, 0, 0, 0, 0xbe, 0xe4, 1, 0 };
    try testing.expectEqual(@as(u32, 0x1ffff), try number(&changed, .out0));
    var m: Model = try .init(parts);
    try testing.expectError(error.NoPart, State.read(&m, parts[0..31])); // up to MP0; without the display
    try testing.expectEqual(0, m.reads);
}

test "the security processor" {
    var made: discovery.Made = undefined;
    var room: [64]discovery.Part = undefined;
    const parts = try navi24(&made, &room);
    for ([_]struct { u32, bool, Psp, u32 }{
        .{ 0, false, .waits, 0 },
        .{ 5, false, .waits, 5 },
        .{ 2000, false, .waits, 2000 },
        .{ 2001, false, .silent, 2000 },
        .{ 0, true, .runs, 0 },
        .{ 5, true, .runs, 5 },
    }) |c| {
        var m: Model = try .init(parts);
        m.busy = c[0];
        m.runs = c[1];
        const s: State = try .read(&m, parts);
        try testing.expectEqual(c[2], s.psp());
        try testing.expectEqual(c[3], s.waited);
        try testing.expectEqual(c[3], m.waits);
    }
    // Ready, but the last command failed.
    var m: Model = try .init(parts);
    m.values.set(.psp_boot, 0x8000_0001);
    try testing.expectEqual(.silent, (try State.read(&m, parts)).psp());
    // Bits that say nothing about it.
    m.values.set(.psp_boot, 0xffff_0000);
    try testing.expectEqual(.waits, (try State.read(&m, parts)).psp());
}

test "the memory and the screen" {
    var made: discovery.Made = undefined;
    var room: [64]discovery.Part = undefined;
    const parts = try navi24(&made, &room);
    var m: Model = try .init(parts);
    const s: State = try .read(&m, parts);
    const mem: Memory = .{ .base = 0x80_0000_0000, .end = 0x80_ff00_0000 };
    try testing.expectEqual(mem, try s.memory(size_4080));
    try testing.expectError(error.TooSmall, s.memory(size_4080 + 1));
    try testing.expectEqual(Screen{ .from = 0, .at = 0x10_0000, .width = 1024, .height = 768 }, (try s.screen(mem, size_4080)).?);

    const With = struct {
        fn of(from: State, changes: []const struct { Name, u32 }) State {
            var r = from;
            for (changes) |c| r.values.set(c[0], c[1]);
            return r;
        }
    };
    // Bits above the 24 are not part of it.
    try testing.expectEqual(mem, try With.of(s, &.{ .{ .gc_base, 0x100_8000 }, .{ .mm_top, 0x100_80fe } }).memory(size_4080));
    for ([_]Name{ .gc_base, .gc_top, .mm_base, .mm_top }) |n| try testing.expectError(error.PartsDisagree, With.of(s, &.{.{ n, 0x80f0 }}).memory(1));
    try testing.expectError(error.TooSmall, With.of(s, &.{ .{ .gc_top, 0x7000 }, .{ .mm_top, 0x7000 } }).memory(1));

    // No picture: VGA's, none sent, both that fetch blank, off, or without a size.
    for ([_]struct { Name, u32 }{ .{ .vga, 1 }, .{ .out0, 0x1_0000 }, .{ .fetch0, 1 }, .{ .fetch0, 4 }, .{ .size0, 1024 }, .{ .size0, 768 << 16 } }) |c| {
        try testing.expectEqual(null, try With.of(s, &.{c}).screen(mem, size_4080));
    }
    // The other one, and the other output.
    const other = With.of(s, &.{ .{ .out0, 0 }, .{ .out1, 1 }, .{ .fetch0, 1 }, .{ .fetch1, 0xf0 }, .{ .size1, 1080 << 16 | 1920 }, .{ .low1, 0x3000 }, .{ .high1, 0xffff_0080 } });
    try testing.expectEqual(Screen{ .from = 1, .at = 0x3000, .width = 1920, .height = 1080 }, (try other.screen(mem, size_4080)).?);
    // Before the memory, its last byte, and behind it.
    try testing.expectError(error.NotInMemory, With.of(s, &.{.{ .high0, 0x7f }}).screen(mem, size_4080));
    try testing.expectEqual(@as(u64, size_4080 - 1), (try With.of(s, &.{.{ .low0, 0xfeff_ffff }}).screen(mem, size_4080)).?.at);
    try testing.expectError(error.NotInMemory, With.of(s, &.{.{ .low0, 0xff00_0000 }}).screen(mem, size_4080));
}

test "the screen that was handed over" {
    const block = [_]u8{ 0, 0, 0x10, 0, 0x7e, 0, 0, 0, 0, 0x10, 0, 0, 0, 4, 0, 0, 0, 3, 0, 0, 32, 1 };
    const h = Handed.of(&block).?;
    try testing.expectEqual(Handed{ .address = 0x7e_0010_0000, .pitch = 4096, .width = 1024, .height = 768 }, h);
    try testing.expectEqual(null, Handed.of(block[0..19]));
    try testing.expectEqual(@as(?u64, 0x10_0000), h.in(0x7e_0000_0000, 0x10_0001));
    try testing.expectEqual(null, h.in(0x7e_0000_0000, 0x10_0000));
    try testing.expectEqual(null, h.in(0x7e_0020_0000, 1 << 32));

    const screen: Screen = .{ .from = 0, .at = 0x10_0000, .width = 1024, .height = 768 };
    try shows(screen, 0x10_0000);
    try testing.expectError(error.AnotherPicture, shows(screen, 0));
    try testing.expectError(error.NoPicture, shows(null, 0));
}

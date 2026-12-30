// SPDX-License-Identifier: BSD-2-Clause AND MIT
//
// M18 step 1: reading an AMD card's registers and memory, as far as it takes to find
// the table in which it describes itself (discovery.zig).
//
// The registers, and the order in which they are read, follow
// amdgpu_discovery_get_tmr_info and amdgpu_device_mm_access of Linux's amdgpu driver,
// v7.3 (amdgpu_discovery.c, amdgpu_device.c), which has this licence (MIT):
//
// Copyright 2018-2024 Advanced Micro Devices, Inc. All rights reserved.
// Copyright 2008 Advanced Micro Devices, Inc.
// Copyright 2008 Red Hat Inc.
// Copyright 2009 Jerome Glisse.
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
// Everything reaches the card through an Io, a type with
//     fn read(self, register: u32) u32           a register, by its number (words)
//     fn write(self, register: u32, v: u32) !void
//     fn memory(self, at: u64, len: usize) ?[*]const volatile u32
//                                                the card's memory, if BAR 0 has it
//     fn wait(self) void                         about a millisecond
// Only `place` writes: where to read next. Has host tests, with a model of a card.

const std = @import("std");
const discovery = @import("discovery.zig");

pub const register = struct {
    pub const index = 0x0;
    pub const data = 0x1;
    pub const index_high = 0x6;
    /// Where the table is, if not at its usual place: address, upper half, length.
    pub const scratch = [3]u32{ 0x94, 0x95, 0x96 };
    /// The memory's size, in MiB.
    pub const memory_size = 0xde3;
    /// Bit 31: the card's own firmware is done.
    pub const ready = 0x16061;

    /// How much of BAR 5 these need, in bytes.
    pub const len = 0x80000;
};

const ones = 0xffff_ffff;

/// Where a card's memory and registers are, by the first 64 bytes of its configuration
/// space.
pub const Place = struct {
    memory: u64,
    registers: u64,
    /// BAR 2, where the card is told of new commands; 0 if it is not as expected.
    doorbells: u64,

    pub fn of(header: *const [64]u8) error{ DoesNotDecode, NotTheBarsExpected, NoAddress }!Place {
        if (std.mem.readInt(u16, header[4..6], .little) & 2 == 0) return error.DoesNotDecode;
        // BAR 0 and 1 are the memory, a 64-bit one; BAR 5 the registers.
        const low = std.mem.readInt(u32, header[0x10..0x14], .little);
        const high = std.mem.readInt(u32, header[0x14..0x18], .little);
        const regs = std.mem.readInt(u32, header[0x24..0x28], .little);
        if (low & 7 != 4 or regs & 7 != 0) return error.NotTheBarsExpected;
        const bells_low = std.mem.readInt(u32, header[0x18..0x1c], .little);
        const bells_high = std.mem.readInt(u32, header[0x1c..0x20], .little);
        const p: Place = .{
            .memory = @as(u64, high) << 32 | (low & ~@as(u32, 0xf)),
            .registers = regs & ~@as(u32, 0xf),
            .doorbells = if (bells_low & 7 == 4) @as(u64, bells_high) << 32 | (bells_low & ~@as(u32, 0xf)) else 0,
        };
        if (p.memory == 0 or p.registers == 0) return error.NoAddress;
        if (p.registers % register.len != 0) return error.NotTheBarsExpected;
        return p;
    }
};

/// What the registers hold, to be printed before anything is made of it.
pub const State = struct {
    /// In milliseconds.
    waited: u32,
    ready: u32,
    memory_size: u32,
    scratch: [3]u32,

    /// Waits at most two seconds for the card's firmware. Like Linux, it goes on if that is
    /// not done then.
    pub fn read(io: anytype) State {
        var s: State = .{ .waited = 0, .ready = io.read(register.ready), .memory_size = undefined, .scratch = undefined };
        while (s.ready & 1 << 31 == 0 and s.waited < 2000) : (s.waited += 1) {
            io.wait();
            s.ready = io.read(register.ready);
        }
        s.memory_size = io.read(register.memory_size);
        for (&s.scratch, register.scratch) |*v, r| v.* = io.read(r);
        return s;
    }
};

pub const Error = error{
    /// All ones: nothing answers.
    NoAnswer,
    /// It has no memory of its own. Not a card.
    NoMemory,
    /// The table is where the card has no memory, or too long.
    BadPlace,
};

pub const Found = struct {
    at: u64,
    bytes: []const u8,
    /// Read from BAR 0, without writing to the card.
    direct: bool,
    /// At the place where all cards have it.
    usual: bool,
};

/// Read the card's table of itself. Only its first word is looked at here. If that is
/// right at no place, what is at the usual one is given back, to be refused by who reads it.
pub fn readTable(io: anytype, state: State, room: *align(4) [discovery.max_len]u8) !Found {
    if (state.memory_size == ones) return error.NoAnswer;
    if (state.memory_size == 0) return error.NoMemory;
    const end = @as(u64, state.memory_size) << 20;
    const words: *[discovery.max_len / 4]u32 = @ptrCast(room);
    const usual = end - discovery.from_end;
    if (try readFrom(io, usual, words)) |direct| return .{ .at = usual, .bytes = room, .direct = direct, .usual = true };

    const len = state.scratch[2];
    if (len != 0) {
        if (discovery.max_len < len or len % 4 != 0) return error.BadPlace;
        const at = @as(u64, state.scratch[1]) << 32 | state.scratch[0];
        if (at % 4 != 0 or end < len or end - len < at) return error.BadPlace;
        if (try readFrom(io, at, words[0 .. len / 4])) |direct| return .{ .at = at, .bytes = room[0..len], .direct = direct, .usual = false };
        _ = try readFrom(io, usual, words);
    }
    return .{ .at = usual, .bytes = room, .direct = false, .usual = true };
}

/// Read words of the card's memory where the table should be: through BAR 0, if that has
/// them and the first is right, and else by the index registers, the only way that Linux
/// uses for the table. Returns null if the first word is wrong both ways, and else whether it
/// was BAR 0.
fn readFrom(io: anytype, at: u64, out: []u32) !?bool {
    if (io.memory(at, 4 * out.len)) |p| {
        if (p[0] == discovery.signature) {
            for (out, 0..) |*o, i| o.* = p[i];
            return true;
        }
    }
    for (out, 0..) |*o, i| {
        try place(io, at + 4 * i);
        o.* = io.read(register.data);
    }
    return if (out[0] == discovery.signature) false else null;
}

fn place(io: anytype, at: u64) !void {
    try io.write(register.index, @as(u32, @truncate(at)) | 1 << 31);
    try io.write(register.index_high, @truncate(at >> 31));
}

// ---- Host tests ----

const testing = std.testing;

const Model = struct {
    mib: u32 = 4080,
    /// Of BAR 0, in bytes.
    visible: u64 = 256 << 20,
    table: discovery.Made,
    /// Null: at the usual place.
    table_at: ?u64 = null,
    scratch: [3]u32 = .{ 0, 0, 0 },
    /// Times that it is asked before it is ready.
    busy: u32 = 0,
    dead: bool = false,
    /// BAR 0 shows something else than the memory.
    bar_wrong: bool = false,

    asked: u32 = 0,
    waits: u32 = 0,
    index: u32 = 0,
    index_high: u32 = 0,
    writes: u32 = 0,
    bad: u32 = 0,

    fn start(m: *const Model) u64 {
        return m.table_at orelse (@as(u64, m.mib) << 20) - discovery.from_end;
    }

    pub fn read(m: *Model, r: u32) u32 {
        if (m.dead) return ones;
        return switch (r) {
            register.ready => blk: {
                m.asked += 1;
                break :blk if (m.busy < m.asked) 1 << 31 else 0x1234;
            },
            register.memory_size => m.mib,
            register.scratch[0] => m.scratch[0],
            register.scratch[1] => m.scratch[1],
            register.scratch[2] => m.scratch[2],
            register.data => blk: {
                // Without the bit it would be a register that is read.
                if (m.index & 1 << 31 == 0) m.bad += 1;
                const at = @as(u64, m.index_high) << 31 | (m.index & 0x7fff_ffff);
                if (at < m.start() or m.start() + discovery.max_len <= at) break :blk 0xdead_0000 | @as(u32, @truncate(at >> 16 & 0xffff));
                break :blk std.mem.readInt(u32, m.table.bytes[at - m.start() ..][0..4], .little);
            },
            else => blk: {
                m.bad += 1;
                break :blk ones;
            },
        };
    }

    pub fn write(m: *Model, r: u32, v: u32) !void {
        m.writes += 1;
        switch (r) {
            register.index => m.index = v,
            register.index_high => m.index_high = v,
            else => m.bad += 1,
        }
    }

    const nothing: [discovery.max_len / 4]u32 = @splat(0x5555_5555);

    pub fn memory(m: *Model, at: u64, len: usize) ?[*]const volatile u32 {
        if (m.visible < at + len) return null;
        if (at != m.start() or m.bar_wrong) return &nothing;
        return @ptrCast(@alignCast(&m.table.bytes));
    }

    pub fn wait(m: *Model) void {
        m.waits += 1;
    }
};

fn readAll(m: *Model, room: *align(4) [discovery.max_len]u8) !Found {
    return readTable(m, .read(m), room);
}

fn expectNavi24(found: Found) !void {
    var parts: [64]discovery.Part = undefined;
    try testing.expectEqual(discovery.navi24.len, (try discovery.parse(found.bytes, &parts)).len);
}

test "a table that BAR 0 has" {
    var room: [discovery.max_len]u8 align(4) = undefined;
    var m: Model = .{ .table = .init(&discovery.navi24), .visible = 4096 << 20, .busy = 3, .scratch = .{ 5, 6, 7 } };
    const state: State = .read(&m);
    try testing.expectEqual(State{ .waited = 3, .ready = 1 << 31, .memory_size = 4080, .scratch = .{ 5, 6, 7 } }, state);
    const found = try readTable(&m, state, &room);
    try testing.expectEqual(@as(u64, 0xfeff_0000), found.at);
    try testing.expect(found.direct and found.usual);
    try expectNavi24(found);
    try testing.expectEqual([3]u32{ 3, 0, 0 }, [3]u32{ m.waits, m.writes, m.bad });
}

test "a table that it does not have" {
    var room: [discovery.max_len]u8 align(4) = undefined;
    // Below and above 2 GiB, and at the end of what BAR 0 has.
    for ([_]u32{ 1024, 2048, 4080, 12272 }) |mib| {
        const end = @as(u64, mib) << 20;
        for ([_]u64{ 0, 256 << 20, end - discovery.from_end + 4, end - discovery.from_end + discovery.max_len - 4 }) |visible| {
            var m: Model = .{ .table = .init(&discovery.navi24), .mib = mib, .visible = visible };
            const found = try readAll(&m, &room);
            try testing.expect(!found.direct and found.usual);
            try expectNavi24(found);
            try testing.expectEqual(@as(u32, 0), m.bad);
        }
    }
    // It reaches there, and shows something else.
    var m: Model = .{ .table = .init(&discovery.navi24), .visible = 4096 << 20, .bar_wrong = true };
    const found = try readAll(&m, &room);
    try testing.expect(!found.direct and found.usual);
    try expectNavi24(found);
}

test "a table at another place" {
    var room: [discovery.max_len]u8 align(4) = undefined;
    const at = 0x1_2345_6000;
    const good: Model = .{ .table = .init(&discovery.navi24), .mib = 12272, .table_at = at, .scratch = .{ 0x2345_6000, 1, 0x2000 } };
    for ([_]u64{ 256 << 20, 16 << 30 }) |visible| {
        var m = good;
        m.visible = visible;
        const found = try readAll(&m, &room);
        try testing.expect(!found.usual);
        try testing.expectEqual(4 << 30 < visible, found.direct);
        try testing.expectEqual(@as(u64, at), found.at);
        try testing.expectEqual(@as(usize, 0x2000), found.bytes.len);
        try expectNavi24(found);
    }
    for ([_][3]u32{ .{ 0x2345_6000, 1, discovery.max_len + 4 }, .{ 0x2345_6000, 1, 0x1ffe }, .{ 0x2345_6002, 1, 0x2000 }, .{ 0, 3, 0x2000 }, .{ 0xfeff_f000, 2, 0x2000 }, .{ 0, ones, 0x2000 } }) |s| {
        var m = good;
        m.scratch = s;
        try testing.expectError(error.BadPlace, readAll(&m, &room));
        try testing.expectEqual(@as(u32, 0), m.bad);
    }
    // Up to the very end of the memory.
    var m = good;
    m.table_at = (12272 << 20) - 0x2000;
    m.scratch = .{ 0xfeff_e000, 2, 0x2000 };
    try expectNavi24(try readAll(&m, &room));
    // At no place at all: the usual one is given, whatever it holds.
    for ([_][3]u32{ .{ 0, 0, 0 }, .{ 0x1000, 0, 0x2000 } }) |s| {
        m = good;
        m.scratch = s;
        const found = try readAll(&m, &room);
        try testing.expect(found.usual);
        try testing.expectEqual(discovery.max_len, found.bytes.len);
        for ([_]usize{ 0, 0x1ffc, 0x2000 }) |i| try testing.expectEqual(@as(u32, 0xdead_feff), std.mem.readInt(u32, found.bytes[i..][0..4], .little));
        var parts: [64]discovery.Part = undefined;
        try testing.expectError(error.BadSignature, discovery.parse(found.bytes, &parts));
    }
}

test "a card that does not answer, or is not one" {
    var room: [discovery.max_len]u8 align(4) = undefined;
    var m: Model = .{ .table = .init(&discovery.navi24), .dead = true };
    try testing.expectError(error.NoAnswer, readAll(&m, &room));
    try testing.expectEqual(@as(u32, 0), m.waits);
    m = .{ .table = .init(&discovery.navi24), .mib = 0 };
    try testing.expectError(error.NoMemory, readAll(&m, &room));
    m = .{ .table = .init(&discovery.navi24), .mib = ones };
    try testing.expectError(error.NoAnswer, readAll(&m, &room));
    // One whose firmware never says that it is done is read all the same.
    m = .{ .table = .init(&discovery.navi24), .busy = 5000 };
    try expectNavi24(try readAll(&m, &room));
    try testing.expectEqual(@as(u32, 2000), m.waits);
}

/// The first 64 bytes of the configuration space of `weak-agent`'s card.
const weak_agent = [64]u8{
    0x02, 0x10, 0x3f, 0x74, 0x07, 0x04, 0x10, 0x00, 0xc1, 0x00, 0x00, 0x03, 0x10, 0x00, 0x80, 0x00,
    0x0c, 0x00, 0x00, 0x00, 0x7e, 0x00, 0x00, 0x00, 0x0c, 0x00, 0x00, 0x00, 0x7f, 0x00, 0x00, 0x00,
    0x01, 0xe0, 0x00, 0x00, 0x00, 0x00, 0x90, 0xfc, 0x00, 0x00, 0x00, 0x00, 0x8c, 0x14, 0x15, 0x24,
    0x00, 0x00, 0xa0, 0xfc, 0x48, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x04, 0x01, 0x00, 0x00,
};

test "where a card is" {
    try testing.expectEqual(Place{ .memory = 0x7e_0000_0000, .registers = 0xfc90_0000, .doorbells = 0x7f_0000_0000 }, try Place.of(&weak_agent));
    for ([_]struct { usize, u8, anyerror }{
        .{ 0x04, 0x05, error.DoesNotDecode },
        // A 32-bit BAR 0, I/O ports for the registers, and no addresses.
        .{ 0x10, 0x08, error.NotTheBarsExpected },
        .{ 0x24, 0x01, error.NotTheBarsExpected },
        .{ 0x14, 0x00, error.NoAddress },
        .{ 0x26, 0x94, error.NotTheBarsExpected },
    }) |c| {
        var h = weak_agent;
        h[c[0]] = c[1];
        try testing.expectError(c[2], Place.of(&h));
    }
    var h = weak_agent;
    // Only what needs the doorbells is refused then.
    h[0x18] = 0x08;
    try testing.expectEqual(0, (try Place.of(&h)).doorbells);
    h[0x26] = 0;
    h[0x27] = 0;
    try testing.expectError(error.NoAddress, Place.of(&h));
}

test {
    _ = discovery;
}

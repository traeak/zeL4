// SPDX-License-Identifier: BSD-2-Clause AND MIT
//
// M19 step 4: real work for the card. Thousands of groups of 64 threads, on all of its units, each of which mixes
// its numbers by memory that the group shares (programs/mix.zig); every word is compared with what the CPU makes of the same
// source. Then a picture (programs/picture.zig): first into memory of its own, where it is compared, then
// into the part of the card's memory that the screen shows. The kernel's console writes there too, so
// nothing is printed until the picture has been there for some seconds.
//
// They run as those of program.zig do, after them, from the same queue. Which unit a group ran on is told by a register whose
// fields are from Linux's amdgpu driver, v7.3 (drivers/gpu/drm/amd/include/asic_reg: gc_10_3_0), which has this licence (MIT):
//
// Copyright 2016-2022 Advanced Micro Devices, Inc.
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
// Has host tests.

const std = @import("std");
const discovery = @import("discovery.zig");
const mix = @import("programs/mix.zig");
const paging = @import("paging.zig");
const picture = @import("programs/picture.zig");
const program = @import("program.zig");

const mib = 1 << 20;
const page_len = 4096;

/// A picture in the card's memory, from its start on, with 32 bits a point.
pub const Screen = struct {
    at: u64,
    width: u32,
    height: u32,
    /// In bytes.
    pitch: u32,

    pub const Bad = error{ScreenUnusable};

    /// How much of it gets the picture.
    pub fn size(s: Screen) Bad![2]u32 {
        if (s.at % 4 != 0 or s.pitch % 4 != 0 or s.pitch / 4 < s.width) return error.ScreenUnusable;
        if (s.width < 64 or s.height < 64) return error.ScreenUnusable;
        const all = [2]u32{ @min(s.width, most_width), @min(s.height, most_height) };
        // There are tables for no more.
        if (most_shown < @as(u64, s.pitch) * all[1]) return error.ScreenUnusable;
        return all;
    }

    fn len(s: Screen) Bad!usize {
        const wide, const high = try s.size();
        return @as(usize, s.pitch) * (high - 1) + 4 * @as(usize, wide);
    }
};

const most_width = 1920;
const most_height = 1200;
const most_shown = 20 * mib;
/// Without a screen.
const usual_size = [2]u32{ 800, 600 };

pub const groups = 4096;
/// Words that the CPU makes, for whoever calls to have room for them.
pub const made_len = groups * mix.group;

pub const Error = Screen.Bad || error{
    MemoryWrong,
    ProgramUnusable,
    ProgramStays,
    ProgramWrong,
    FaultReported,
    /// The screen is not in front of all that the driver uses.
    ScreenInTheWay,
    /// The picture is right in its own memory, and not where the screen shows it.
    ScreenWrong,
};

pub const Report = struct {
    stage: []const u8 = "nothing",
    /// The work, the picture in its own memory, and on the screen.
    runs: [3]program.Run = @splat(.{}),
    left: u32 = 0,
    /// How long the CPU took for the same work.
    cpu_ms: u64 = 0,
    /// Pairs of units that groups ran on, and parts of these that calculate 32 threads at a time.
    pairs: usize = 0,
    parts: usize = 0,
    size: [2]u32 = usual_size,
    /// It was on the screen, and all of it was right.
    shown: bool = false,
    /// As in program.zig, of the last that was compared.
    compared: usize = 0,
    wrong: usize = 0,
    first: usize = 0,
    is: u32 = 0,
    wanted: u32 = 0,
};

/// In the area: the programs, what they are given, and what they write, each with something unused around it.
const code_at = [_]usize{ 0, page_len };
const arguments_at = 2 * page_len;
/// Of the three runs, in that page.
const arguments_of = [_]usize{ 0, 0x100, 0x200 };
const data_at = 0x4000;
const units_at = 0x8000;
const units_len = 4 * groups;
const out_at = 1 * mib;
const out_len = 4 * made_len;
const picture_at = 0x21_0000;

const base_va = 0x1234_6000_0000;
const code_va = [_]u64{ base_va, base_va + 2 * page_len };
const arguments_va = base_va + 4 * page_len;
const units_va = base_va + 0x1_0000;
const out_va = base_va + 0x20_0000;
const picture_va = base_va + 0x100_0000;
const screen_va = base_va + 0x200_0000;

const seed = 0x2026_1229;
/// So many rounds for each thread, unless a test wants fewer.
pub const usual_rounds = 1000;

/// What it needs of the card's memory, from a multiple of 2 MiB on.
pub fn areaLen(screen: ?Screen) Screen.Bad!usize {
    const wide, const high = if (screen) |s| try s.size() else usual_size;
    return std.mem.alignForward(usize, picture_at + 4 * @as(usize, wide) * high + page_len, 2 * mib);
}

/// At most, for any screen.
pub const most_len = std.mem.alignForward(usize, picture_at + 4 * most_width * most_height + page_len, 2 * mib);

fn pattern(at: usize) u32 {
    return @truncate((at / 4 + 1) *% 0xe703_7ed1_a0b4_28db >> 20);
}

/// In the units' words before, which no unit has: there are fewer of them.
const no_unit = 0xffff_ffff;

/// Of the register HW_ID1: which part of a pair, the pair, the half of the engine, and the engine.
fn partOf(id: u32) u9 {
    return @intCast((id >> 8 & 0x3) | (id >> 10 & 0xf) << 2 | (id >> 16 & 1) << 6 | (id >> 18 & 3) << 7);
}

pub fn Work(comptime Io: type, comptime Space: type) type {
    return struct {
        io: Io,
        n: *const program.Numbers,
        tables: Space,
        /// Where the area is, from the start of the card's memory.
        at: u64,
        r: *Report,
        area: []align(4096) volatile u8,
        programs: [2]program.Program,
        screen: ?Screen,
        /// The screen's memory from the start of its first page on, if there is one.
        shown: ?[*]align(4096) volatile u8,
        made: *[made_len]u32,
        rounds: u32 = usual_rounds,

        const Self = @This();

        fn begin(s: Self, stage: []const u8) void {
            s.r.stage = stage;
            s.io.say("{s}\n", .{stage});
        }

        fn words(s: Self) [*]volatile u32 {
            return @ptrCast(s.area.ptr);
        }

        fn arguments(s: Self) [3][6]u32 {
            const wide, const high = s.r.size;
            const to = screen_va + if (s.screen) |x| x.at % page_len else 0;
            return .{
                .{ @truncate(out_va), out_va >> 32, @truncate(units_va), units_va >> 32, seed, s.rounds },
                .{ @truncate(picture_va), picture_va >> 32, wide, high, wide, 0 },
                .{ @truncate(to), @intCast(to >> 32), wide, high, if (s.screen) |x| x.pitch / 4 else 0, 0 },
            };
        }

        /// What is to be at the byte `at` of the area after the first `done` programs. Not for the units' words after the first.
        fn expected(s: Self, given: *const [3][6]u32, at: usize, done: usize) u32 {
            const i = at % page_len / 4;
            for (code_at, s.programs) |page, p| if (at - at % page_len == page) return if (i < p.code.len) p.code[i] else program.behind;
            if (at - at % page_len == arguments_at) {
                for (arguments_of, given) |from, all| if (from / 4 <= i and i < from / 4 + all.len) return all[i - from / 4];
                return 0;
            }
            if (units_at <= at and at < units_at + units_len) return no_unit;
            if (0 < done and out_at <= at and at < out_at + out_len) return s.made[(at - out_at) / 4];
            const wide, const high = s.r.size;
            if (1 < done and picture_at <= at and at < picture_at + 4 * @as(usize, wide) * high) {
                const n: u32 = @intCast((at - picture_at) / 4);
                return picture.point(n % wide, n / wide, wide, high);
            }
            return pattern(at);
        }

        fn is(s: Self, at: usize, found: u32, wanted: u32) void {
            s.r.compared += 1;
            if (found == wanted) return;
            if (s.r.wrong == 0) {
                s.r.first = at;
                s.r.is = found;
                s.r.wanted = wanted;
            }
            s.r.wrong += 1;
        }

        fn compare(s: Self, queue: anytype, done: usize) !void {
            try queue.invalidate();
            s.r.compared = 0;
            s.r.wrong = 0;
            const given = s.arguments();
            var parts: std.StaticBitSet(1 << 9) = .empty;
            var pairs: std.StaticBitSet(1 << 7) = .empty;
            for (0..s.area.len / 4) |i| {
                const found = s.words()[i];
                const wanted = s.expected(&given, 4 * i, done);
                if (0 < done and units_at <= 4 * i and 4 * i < units_at + units_len) {
                    // Any but what was there.
                    s.is(4 * i, @intFromBool(found == no_unit), 0);
                    if (found == no_unit) continue;
                    parts.set(partOf(found));
                    pairs.set(partOf(found) >> 2);
                } else s.is(4 * i, found, wanted);
            }
            s.r.parts = parts.count();
            s.r.pairs = pairs.count();
        }

        /// The same of the screen; `at` is then counted from its first point.
        fn compareScreen(s: Self, queue: anytype, x: Screen) !void {
            try queue.invalidate();
            s.r.compared = 0;
            s.r.wrong = 0;
            const wide, const high = s.r.size;
            const from: [*]volatile u32 = @ptrCast(@alignCast(s.shown.? + @as(usize, @intCast(x.at % page_len))));
            for (0..high) |row| for (0..wide) |column| {
                const i = x.pitch / 4 * row + column;
                s.is(4 * i, from[i], picture.point(@intCast(column), @intCast(row), wide, high));
            };
        }

        fn mapRange(s: Self, va: u64, to: u64, len: usize, flags: u64) !void {
            var i: u64 = 0;
            while (i < len) : (i += page_len) try s.tables.map(va + i, to + i, flags);
        }

        fn map(s: Self, queue: anytype) !void {
            const Entry = paging.Entry;
            const both = Entry.readable | Entry.writable;
            const wide, const high = s.r.size;
            for (code_va, code_at) |va, at| try s.tables.map(va, s.at + at, Entry.readable | Entry.executable);
            try s.tables.map(arguments_va, s.at + arguments_at, Entry.readable);
            try s.mapRange(units_va, s.at + units_at, units_len, both);
            try s.mapRange(out_va, s.at + out_at, out_len, both);
            try s.mapRange(picture_va, s.at + picture_at, 4 * @as(usize, wide) * high, both);
            if (s.screen) |x| {
                const before = x.at % page_len;
                try s.mapRange(screen_va, x.at - before, @as(usize, @intCast(before)) + try x.len(), both);
            }
            try queue.flush();
            try s.tables.forget();
        }

        fn launch(s: Self, queue: anytype, i: usize) !void {
            const which = @min(i, 1);
            const to = arguments_va + arguments_of[i];
            const count: u32 = if (i == 0) groups else @intCast(std.math.divCeil(usize, @as(usize, s.r.size[0]) * s.r.size[1], picture.group) catch unreachable);
            const p: program.Packets = .of(s.programs[which], code_va[which], &.{ 0, 0, 0, 0, @truncate(to), @intCast(to >> 32) }, count, 64);
            const launcher: program.Launcher(Io) = .{ .io = s.io, .n = s.n, .left = &s.r.left };
            try launcher.launch(queue, p, &s.r.runs[i]);
        }

        fn tell(s: Self, i: usize) !void {
            const r = s.r.runs[i];
            if (r.ms) |ms| s.io.say("  after {d} ms", .{ms}) else s.io.say("  so far", .{});
            s.io.say("; {d} of {d} words wrong\n", .{ s.r.wrong, s.r.compared });
            if (s.r.wrong != 0) s.io.say("  the first at 0x{x}: {x:0>8} instead of {x:0>8}\n", .{ s.r.first, s.r.is, s.r.wanted });
            if (r.ms == null) return error.ProgramStays;
            if (r.fault != 0) {
                s.io.say("  fault {x:0>8} at 0x{x}\n", .{ r.fault, r.fault_at });
                return error.FaultReported;
            }
            if (s.r.wrong != 0) return if (i == 2) error.ScreenWrong else error.ProgramWrong;
        }

        /// `queue` is as for program.zig's.
        pub fn run(s: Self, queue: anytype) !void {
            for (s.programs, [_]u32{ 24, 20 }, [_]u32{ 4 * 2 * mix.group, 0 }) |p, arguments_len, group_len| {
                if (page_len - 256 < 4 * p.code.len or p.given != 6 or !p.has_buffer or !p.has_arguments) return error.ProgramUnusable;
                if (p.arguments_len != arguments_len or p.group_len != group_len) return error.ProgramUnusable;
            }
            if (s.screen) |x| {
                s.r.size = try x.size();
                if (s.at < x.at + try x.len()) return error.ScreenInTheWay;
            }
            std.debug.assert(s.area.len == try areaLen(s.screen));

            s.begin("having the CPU do the work that the card is to do");
            const start = s.io.micros();
            for (0..groups) |i| s.made[mix.group * i ..][0..mix.group].* = mix.onCpu(@intCast(i), seed, s.rounds);
            s.r.cpu_ms = (s.io.micros() - start) / 1000;
            s.io.say("  {d} ms\n", .{s.r.cpu_ms});

            s.begin("trying the memory for that");
            const given = s.arguments();
            for (0..s.area.len / 4) |i| s.words()[i] = s.expected(&given, 4 * i, 0);
            try queue.flush();
            try s.compare(queue, 0);
            if (s.r.wrong != 0) return error.MemoryWrong;
            try s.map(queue);

            s.begin("having the card do it: 4096 groups of 64 threads");
            try s.launch(queue, 0);
            try s.compare(queue, 1);
            try s.tell(0);
            s.io.say("  on {d} pairs of units, {d} parts of them\n", .{ s.r.pairs, s.r.parts });

            s.begin("having it draw a picture where nobody sees it");
            try s.launch(queue, 1);
            try s.compare(queue, 2);
            try s.tell(1);

            const x = s.screen orelse {
                s.begin("there is no screen to show it");
                return;
            };
            s.begin("having it draw that on the screen, for ten seconds");
            s.io.settle();
            try s.launch(queue, 2);
            // Nothing is printed from here on until it was seen.
            if (s.r.runs[2].ms != null) {
                try s.compareScreen(queue, x);
                s.io.hold();
            }
            try s.tell(2);
            s.r.shown = true;
            s.begin("looking if that changed anything else");
            try s.compare(queue, 2);
            if (s.r.wrong != 0) return error.ProgramWrong;
            s.r.stage = "all done";
        }
    };
}

// ---- Host tests ----

const testing = std.testing;

const mix_object = @embedFile("mix_program");
const picture_object = @embedFile("picture_program");

/// The queue and the card, by numbers written here by hand. It knows what the two programs do, by their CPU's side, and has to find
/// what they need where they look for it.
const Model = struct {
    const place = 0xc0_0000;
    const rounds = 3;
    const usual_screen: Screen = .{ .at = 0x1_0080, .width = 100, .height = 70, .pitch = 448 };

    /// The card's memory up to the end of the area: as the driver sees it, and as the card has it.
    near: []align(4096) u8,
    far: []align(4096) u8,
    n: program.Numbers,
    made: *[made_len]u32,
    set: [0x400]?u32 = @splat(null),
    pages: std.AutoHashMapUnmanaged(u64, [2]u64) = .empty,
    /// Entries that are not in the card's memory yet, or that it has not looked for.
    fresh: bool = false,
    unseen: bool = false,
    old: bool = true,
    dispatched: usize = 0,
    fault: u32 = 0,
    clock: u64 = 0,
    /// What happened, in order: a program, or that the picture is held.
    events: std.ArrayList(u8) = .empty,
    /// How many groups each had, and what the last was given.
    counts: [3]u32 = @splat(0),
    failure: ?[]const u8 = null,

    // Faults to be put in.
    broken_memory: bool = false,
    stays: ?usize = null,
    faults: ?usize = null,
    /// This program changes this byte of the card's memory too.
    breaks: ?struct { usize, usize } = null,
    idle: ?usize = null,
    /// A group that doesn't say where it ran.
    quiet: ?usize = null,

    fn init() !*Model {
        const m = try testing.allocator.create(Model);
        var made: discovery.Made = .init(&discovery.navi24);
        var room: [64]discovery.Part = undefined;
        const len = place + most_len;
        m.* = .{
            .near = try testing.allocator.alignedAlloc(u8, .fromByteUnits(4096), len),
            .far = try testing.allocator.alignedAlloc(u8, .fromByteUnits(4096), len),
            .n = try program.numbers(try discovery.parse(&made.bytes, &room)),
            .made = try testing.allocator.create([made_len]u32),
        };
        @memset(m.near, 0x55);
        @memset(m.far, 0x55);
        return m;
    }

    fn deinit(m: *Model) void {
        testing.allocator.free(m.near);
        testing.allocator.free(m.far);
        testing.allocator.destroy(m.made);
        m.pages.deinit(testing.allocator);
        m.events.deinit(testing.allocator);
        testing.allocator.destroy(m);
    }

    fn wrong(m: *Model, what: []const u8) void {
        if (m.failure == null) m.failure = what;
    }

    pub fn read(m: *Model, register: u32) u32 {
        return switch (register) {
            0x2828 => m.fault,
            0x2829 => 0x3460_0055,
            0x282a => 0x2,
            else => 0,
        };
    }

    pub fn write(m: *Model, register: u32, _: u32) !void {
        if (register != 0xc200 and register != 0x2378) m.wrong("a register that is none of its");
    }

    pub fn say(m: *Model, comptime fmt: []const u8, args: anytype) void {
        std.debug.assert(std.fmt.count(fmt, args) != 0);
        m.events.append(testing.allocator, 's') catch unreachable;
    }

    pub fn settle(m: *Model) void {
        m.events.append(testing.allocator, 'w') catch unreachable;
    }

    pub fn hold(m: *Model) void {
        m.events.append(testing.allocator, 'h') catch unreachable;
    }

    pub fn micros(m: *Model) u64 {
        m.clock += 7000;
        return m.clock;
    }

    pub fn map(m: *Model, va: u64, to: u64, flags: u64) !void {
        if (va % 4096 != 0 or to % 4096 != 0) m.wrong("not a page");
        if ((try m.pages.fetchPut(testing.allocator, va, .{ to, flags })) != null) m.wrong("a page that was there");
        m.fresh = true;
        m.unseen = true;
    }

    pub fn forget(m: *Model) !void {
        if (m.fresh) m.wrong("entries that the card does not have yet");
        m.unseen = false;
    }

    pub fn flush(m: *Model) !void {
        @memcpy(m.far, m.near);
        if (m.broken_memory) m.far[place + 0x7_0003] ^= 1;
        m.fresh = false;
        m.old = true;
    }

    pub fn invalidate(m: *Model) !void {
        @memcpy(m.near, m.far);
    }

    fn word(m: *Model, va: u64, how: u64) *align(4) [4]u8 {
        const p = m.pages.get(va & ~@as(u64, 0xfff)) orelse .{ 0, 0 };
        if (p[1] & how == how and va % 4 == 0) return @alignCast(m.far[@intCast(p[0] + va % 4096)..][0..4]);
        m.wrong("an address that is nowhere, or not for that");
        return m.far[0..4];
    }

    fn get(m: *Model, va: u64, how: u64) u32 {
        return std.mem.readInt(u32, m.word(va, how), .little);
    }

    fn long(m: *Model, va: u64) u64 {
        return @as(u64, m.get(va + 4, 0x20)) << 32 | m.get(va, 0x20);
    }

    fn put(m: *Model, va: u64, v: u32) void {
        std.mem.writeInt(u32, m.word(va, 0x40), v, .little);
    }

    fn holds(m: *Model, number: u32) u32 {
        return m.set[number - 0x2c00] orelse {
            m.wrong("a register that was not set");
            return 0;
        };
    }

    pub fn do(m: *Model, packets: []const u32) !?u32 {
        var i: usize = 0;
        while (i < packets.len) {
            const len = (packets[i] >> 16 & 0x3fff) + 1;
            const w = packets[i + 1 ..][0..len];
            switch (packets[i] >> 8 & 0xff) {
                0x58 => m.old = false,
                0x76 => for (w[1..], 0..) |v, j| {
                    m.set[w[0] + j] = v;
                },
                0x15 => m.dispatch(w),
                0x46 => {},
                else => m.wrong("a packet not known"),
            }
            i += 1 + len;
        }
        if (m.stays) |p| if (m.dispatched == p + 1) return null;
        return 4;
    }

    fn dispatch(m: *Model, w: []const u32) void {
        const which = m.dispatched;
        m.dispatched += 1;
        m.events.append(testing.allocator, '0' + @as(u8, @intCast(which))) catch unreachable;
        if (which == 3) return m.wrong("one more");
        if (m.old or m.unseen) m.wrong("the caches are old");
        if (w[1] != 1 or w[2] != 1 or w[3] != 0x8001 or m.holds(0x2e07) != 64 or m.holds(0x2e08) != 1) m.wrong("how it is started");
        m.counts[which] = w[0];
        const code = (@as(u64, m.holds(0x2e0d)) << 32 | m.holds(0x2e0c)) << 8;
        const object: []const u8 = if (which == 0) mix_object else picture_object;
        const p = program.Program.parse(object, if (which == 0) "mix" else "picture") catch return m.wrong("the object");
        for (p.code, 0..) |v, i| if (m.get(code + 4 * i, 0x10) != v) m.wrong("the instructions");
        if (m.get(code + 4 * p.code.len, 0x10) != 0xbf9f_0000) m.wrong("what is behind them");
        // One block of 512 bytes for each group of the first, none for the picture.
        if (m.holds(0x2e13) >> 15 & 0x1ff != @as(u32, if (which == 0) 1 else 0)) m.wrong("the group's memory");
        const given = @as(u64, m.holds(0x2e45)) << 32 | m.holds(0x2e44);
        if (m.faults == which) m.fault = 0x10_0031;
        if (m.idle == which) return;
        if (which == 0) {
            const out = m.long(given);
            const units = m.long(given + 8);
            for (0..w[0]) |g| {
                const all = mix.onCpu(@intCast(g), m.get(given + 16, 0x20), m.get(given + 20, 0x20));
                for (all, 0..) |v, i| m.put(out + 256 * g + 4 * i, v);
                // Two engines' halves, five pairs in each, four parts; and which thread, and bits that nobody knows.
                const id: u32 = @intCast(g % 2 << 16 | g / 2 % 5 << 10 | g / 10 % 4 << 8 | g % 20 | 1 << 5);
                if (m.quiet != g) m.put(units + 4 * g, id);
            }
        } else {
            const out = m.long(given);
            const wide = m.get(given + 8, 0x20);
            const high = m.get(given + 12, 0x20);
            const pitch = m.get(given + 16, 0x20);
            for (0..64 * w[0]) |i| {
                const y: u32 = @intCast(i / wide);
                const x: u32 = @intCast(i % wide);
                if (y < high) m.put(out + 4 * (@as(u64, y) * pitch + x), picture.point(x, y, wide, high));
            }
        }
        if (m.breaks) |b| if (b[0] == which) {
            m.far[b[1]] ^= 1;
        };
    }

    fn run(m: *Model, r: *Report, screen: ?Screen) !void {
        return m.runThese(r, screen, .{ try .parse(mix_object, "mix"), try .parse(picture_object, "picture") });
    }

    fn runThese(m: *Model, r: *Report, screen: ?Screen, programs: [2]program.Program) !void {
        const w: Work(*Model, *Model) = .{
            .io = m,
            .n = &m.n,
            .tables = m,
            .at = place,
            .r = r,
            .area = @alignCast(m.near[place..][0 .. areaLen(screen) catch 2 * mib]),
            .programs = programs,
            .screen = screen,
            .shown = if (screen) |s| @alignCast(m.near.ptr + @as(usize, @intCast(s.at & ~@as(u64, 0xfff)))) else null,
            .made = m.made,
            .rounds = rounds,
        };
        const result = w.run(m);
        if (m.failure) |f| {
            std.debug.print("the model: {s}\n", .{f});
            return error.TestUnexpectedResult;
        }
        return result;
    }

    fn farWord(m: *Model, x: usize) u32 {
        return std.mem.readInt(u32, m.far[x..][0..4], .little);
    }
};

test "what the CPU makes of the programs" {
    // Made by another program, in another language.
    {
        const all = mix.onCpu(0, seed, 1000);
        try testing.expectEqualSlices(u32, &.{ 0x8390_bf46, 0xdd80_9437, 0x8fb3_857c, 0xc8b1_80cf }, &.{ all[0], all[1], all[31], all[63] });
    }
    {
        const all = mix.onCpu(4095, seed, 1000);
        try testing.expectEqualSlices(u32, &.{ 0x53aa_b756, 0x3e2e_846c, 0xdd3f_287d, 0x53ef_ee60 }, &.{ all[0], all[1], all[31], all[63] });
    }
    {
        const all = mix.onCpu(77, seed, 3);
        try testing.expectEqualSlices(u32, &.{ 0x55b4_f1de, 0x2454_7ebc, 0xd37d_0e11, 0xebf7_145c }, &.{ all[0], all[1], all[31], all[63] });
    }
    for ([_][5]u32{
        .{ 3, 100, 800, 600, 0xff_ffff },
        .{ 4, 4, 800, 600, 0xb_0545 },
        .{ 795, 595, 800, 600, 0x16_0a4e },
        .{ 796, 300, 800, 600, 0xff_ffff },
        .{ 400, 300, 800, 600, 0x0_0000 },
        .{ 560, 300, 800, 600, 0x0_0000 },
        .{ 575, 200, 800, 600, 0x0_0000 },
        .{ 200, 420, 800, 600, 0x21_0f57 },
        .{ 480, 150, 800, 600, 0x0_0000 },
        // The last round that counts.
        .{ 462, 142, 800, 600, 0xff_ffff },
        .{ 1000, 300, 1920, 1200, 0xff_8cff },
        .{ 650, 560, 1920, 1200, 0xbb_55d5 },
    }) |c| try testing.expectEqual(c[4], picture.point(c[0], c[1], c[2], c[3]));
}

test "each number depends on all of its group" {
    const all = mix.onCpu(7, seed, 1);
    for (0..mix.group) |changed| {
        // The same stages, with another number to begin with in one thread.
        var x: [mix.group]u32 = undefined;
        for (&x, 0..) |*own, i| own.* = mix.begin(7 * mix.group + @as(u32, @intCast(i)), seed, 1);
        x[changed] ^= 1;
        for (0..mix.stages) |s| {
            const old = x;
            for (&x, 0..) |*own, i| own.* = mix.mix(@intCast(i), @intCast(s), old[i], old[i ^ @as(usize, 1) << @intCast(s)]);
        }
        for (x, all) |a, b| try testing.expect(a != b);
    }
}

test "what the compiler says of them" {
    const a: program.Program = try .parse(mix_object, "mix");
    try testing.expectEqual(512, a.group_len);
    try testing.expectEqual(24, a.arguments_len);
    // One block, the group's number, and six registers.
    try testing.expectEqual(1 << 15 | 0x8c, a.resources[1]);
    try testing.expect(a.has_buffer and a.has_arguments and a.narrow and a.given == 6);
    // The six barriers are there.
    var barriers: usize = 0;
    for (a.code) |w| barriers += @intFromBool(w == 0xbf8a_0000);
    try testing.expectEqual(6, barriers);
    const b: program.Program = try .parse(picture_object, "picture");
    try testing.expectEqual(0, b.group_len);
    try testing.expectEqual(20, b.arguments_len);
    try testing.expectEqual(0x8c, b.resources[1]);
    try testing.expect(b.has_buffer and b.has_arguments and b.narrow and b.given == 6);
}

test "the work and the picture" {
    var m: *Model = try .init();
    defer m.deinit();
    var r: Report = .{};
    try m.run(&r, Model.usual_screen);
    try testing.expectEqualStrings("all done", r.stage);
    try testing.expect(r.shown);
    for (r.runs) |x| try testing.expectEqual(4, x.ms);
    try testing.expectEqual(7, r.cpu_ms);
    try testing.expectEqual(0, r.wrong);
    try testing.expectEqual(0x10_0000, r.compared);
    try testing.expectEqual(10, r.pairs);
    try testing.expectEqual(40, r.parts);
    try testing.expectEqual([3]u32{ 4096, 110, 110 }, m.counts);
    // Nothing is said while the picture is there.
    try testing.expect(std.mem.indexOf(u8, m.events.items, "w2h") != null);
    // On the screen: the frame, up to the last point of a line and not behind it, and the lines at their distance.
    const at = 0x1_0080;
    for ([_]usize{ 0, 396, 448, 69 * 448 + 396 }) |x| try testing.expectEqual(0xff_ffff, m.farWord(at + x));
    for ([_]usize{ 0x1_0000 - 4, at - 4, at + 400, at + 444, at + 69 * 448 + 400, at + 70 * 448 }) |x| try testing.expectEqual(0x5555_5555, m.farWord(x));
    // The set is black; it is there as it is in the middle of its own memory.
    try testing.expectEqual(0, m.farWord(at + 35 * 448 + 4 * 50));
    try testing.expectEqual(0, m.farWord(0xe1_0000 + 4 * (35 * 100 + 50)));
    // What each page may be used for.
    try testing.expectEqual([2]u64{ 0xc0_0000, 0x30 }, m.pages.get(0x1234_6000_0000).?);
    try testing.expectEqual([2]u64{ 0xc0_1000, 0x30 }, m.pages.get(0x1234_6000_2000).?);
    try testing.expectEqual([2]u64{ 0xc0_2000, 0x20 }, m.pages.get(0x1234_6000_4000).?);
    try testing.expectEqual([2]u64{ 0xc0_b000, 0x60 }, m.pages.get(0x1234_6001_3000).?);
    try testing.expectEqual([2]u64{ 0xdf_f000, 0x60 }, m.pages.get(0x1234_602f_f000).?);
    try testing.expectEqual([2]u64{ 0xe1_6000, 0x60 }, m.pages.get(0x1234_6100_6000).?);
    try testing.expectEqual([2]u64{ 0x1_7000, 0x60 }, m.pages.get(0x1234_6200_7000).?);
    // The three first, 4 for the units, 256, 7 for 28000 bytes, and 8 for the screen.
    try testing.expectEqual(3 + 4 + 256 + 7 + 8, m.pages.count());
}

test "without a screen, and with others" {
    {
        var m: *Model = try .init();
        defer m.deinit();
        var r: Report = .{};
        try m.run(&r, null);
        try testing.expect(!r.shown);
        try testing.expectEqual(2, m.dispatched);
        try testing.expectEqual([2]u32{ 800, 600 }, r.size);
        try testing.expectEqual(7500, m.counts[1]);
    }
    const usual = Model.usual_screen;
    const S = struct { Screen, Error };
    for ([_]S{
        .{ .{ .at = 0xc0_0000 - 448 * 69 - 396, .width = 100, .height = 70, .pitch = 448 }, error.ScreenInTheWay },
        .{ .{ .at = 0x1000_0000, .width = 100, .height = 70, .pitch = 448 }, error.ScreenInTheWay },
        .{ .{ .at = 0x1_0082, .width = 100, .height = 70, .pitch = 448 }, error.ScreenUnusable },
        // 24 bits a point.
        .{ .{ .at = usual.at, .width = 800, .height = 600, .pitch = 2400 }, error.ScreenUnusable },
        .{ .{ .at = usual.at, .width = 100, .height = 70, .pitch = 450 }, error.ScreenUnusable },
        .{ .{ .at = usual.at, .width = 63, .height = 70, .pitch = 448 }, error.ScreenUnusable },
        .{ .{ .at = usual.at, .width = 100, .height = 63, .pitch = 448 }, error.ScreenUnusable },
        .{ .{ .at = usual.at, .width = 100, .height = 70, .pitch = 0x4_9250 }, error.ScreenUnusable },
    }) |x| {
        var m: *Model = try .init();
        defer m.deinit();
        var r: Report = .{};
        try testing.expectError(x[1], m.run(&r, x[0]));
        try testing.expectEqual(0, m.pages.count());
    }
    // One whose place in its first page makes it need one more.
    {
        var m: *Model = try .init();
        defer m.deinit();
        var r: Report = .{};
        try m.run(&r, .{ .at = 0x1_0f80, .width = 100, .height = 70, .pitch = 448 });
        try testing.expectEqual(3 + 4 + 256 + 7 + 9, m.pages.count());
    }
    // One that ends right before the area is fine. A large one gets as much as there is room for.
    {
        var m: *Model = try .init();
        defer m.deinit();
        var r: Report = .{};
        try m.run(&r, .{ .at = 0xc0_0000 - 448 * 69 - 400, .width = 100, .height = 70, .pitch = 448 });
    }
    const large: Screen = .{ .at = 0, .width = 3840, .height = 2160, .pitch = 3840 * 4 };
    try testing.expectEqual([2]u32{ 1920, 1200 }, try large.size());
    try testing.expectEqual(most_len, try areaLen(large));
    try testing.expectEqual(0xc0_0000, most_len);
    try testing.expectEqual(0x40_0000, try areaLen(null));
}

test "work that goes wrong" {
    const Case = struct { ?[2]usize, ?usize, Error, usize };
    // A byte too many: in the instructions, what is given, around what is written, in it, and behind the picture.
    for ([_]Case{
        .{ .{ 0, 0xc0_0000 }, null, error.ProgramWrong, 1 },
        .{ .{ 0, 0xc0_2010 }, null, error.ProgramWrong, 1 },
        .{ .{ 0, 0xc0_2ffc }, null, error.ProgramWrong, 1 },
        .{ .{ 0, 0xc0_7ffc }, null, error.ProgramWrong, 1 },
        .{ .{ 0, 0xc0_c000 }, null, error.ProgramWrong, 1 },
        .{ .{ 0, 0xcf_fffc }, null, error.ProgramWrong, 1 },
        .{ .{ 0, 0xd4_5678 }, null, error.ProgramWrong, 1 },
        .{ .{ 0, 0xe0_0000 }, null, error.ProgramWrong, 1 },
        .{ .{ 1, 0xe0_fffc }, null, error.ProgramWrong, 2 },
        .{ .{ 1, 0xe1_3000 }, null, error.ProgramWrong, 2 },
        .{ .{ 1, 0xe1_0000 + 28000 }, null, error.ProgramWrong, 2 },
        .{ .{ 1, 0xd0_0000 }, null, error.ProgramWrong, 2 },
        .{ .{ 2, 0x1_0080 + 448 * 69 + 396 }, null, error.ScreenWrong, 3 },
        .{ .{ 2, 0xe1_0004 }, null, error.ProgramWrong, 3 },
        .{ null, 0, error.ProgramWrong, 1 },
        .{ null, 1, error.ProgramWrong, 2 },
        .{ null, 2, error.ScreenWrong, 3 },
    }) |c| {
        var m: *Model = try .init();
        defer m.deinit();
        if (c[0]) |b| m.breaks = .{ b[0], b[1] };
        m.idle = c[1];
        var r: Report = .{};
        try testing.expectError(c[2], m.run(&r, Model.usual_screen));
        try testing.expectEqual(c[3], m.dispatched);
        // What was shown was right, if only something else was not.
        try testing.expectEqual(c[3] == 3 and c[2] == error.ProgramWrong, r.shown);
        if (c[0]) |b| {
            try testing.expectEqual(1, r.wrong);
            try testing.expectEqual(b[1] - @as(usize, if (c[2] == error.ScreenWrong) 0x1_0080 else 0xc0_0000), r.first);
        } else {
            try testing.expectEqual(([_]usize{ 0x4_1000, 7000, 7000 })[c[1].?], r.wrong);
            // The first of them all.
            try testing.expectEqual(([_]usize{ 0x8000, 0x21_0000, 0 })[c[1].?], r.first);
        }
    }
    for (0..3) |i| {
        {
            var m: *Model = try .init();
            defer m.deinit();
            m.stays = i;
            var r: Report = .{};
            try testing.expectError(error.ProgramStays, m.run(&r, Model.usual_screen));
            try testing.expectEqual(i + 1, m.dispatched);
        }
        var m: *Model = try .init();
        defer m.deinit();
        m.faults = i;
        var r: Report = .{};
        try testing.expectError(error.FaultReported, m.run(&r, Model.usual_screen));
        try testing.expectEqual(i + 1, m.dispatched);
        try testing.expectEqual(0x2_3460_0055_000, r.runs[i].fault_at);
    }
    {
        var m: *Model = try .init();
        defer m.deinit();
        m.quiet = 4095;
        var r: Report = .{};
        try testing.expectError(error.ProgramWrong, m.run(&r, null));
        try testing.expectEqual(1, r.wrong);
        try testing.expectEqual(0xbffc, r.first);
        // It counts for no unit.
        try testing.expectEqual(40, r.parts);
        try testing.expectEqual(10, r.pairs);
    }
    var m: *Model = try .init();
    defer m.deinit();
    m.broken_memory = true;
    var r: Report = .{};
    try testing.expectError(error.MemoryWrong, m.run(&r, null));
    try testing.expectEqual(0x7_0000, r.first);
    try testing.expectEqual(0, m.dispatched);
}

test "programs that are not these" {
    const a: program.Program = try .parse(mix_object, "mix");
    const b: program.Program = try .parse(picture_object, "picture");
    const long: [961]u32 = @splat(0xbf80_0000);
    var all: [7][2]program.Program = @splat(.{ a, b });
    all[0][0].code = &long;
    all[1][1].given = 7;
    all[2][0].has_buffer = false;
    all[3][1].has_arguments = false;
    all[4][0].arguments_len = 20;
    all[5][0].group_len = 256;
    all[6][1].group_len = 512;
    for (all) |programs| {
        var m: *Model = try .init();
        defer m.deinit();
        var r: Report = .{};
        try testing.expectError(error.ProgramUnusable, m.runThese(&r, null, programs));
        try testing.expectEqual(0, m.pages.count());
    }
}

test "which unit" {
    // By hand, from gc_10_3_0: SIMD_ID is at bit 8, WGP_ID at 10, SA_ID at 16, SE_ID at 18.
    try testing.expectEqual(0, partOf(0xfff2_c0ff));
    try testing.expectEqual(0x1ff, partOf(0x000d_3f00));
    try testing.expectEqual(1 | 2 << 2, partOf(1 << 8 | 2 << 10));
}

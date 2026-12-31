// SPDX-License-Identifier: BSD-2-Clause AND MIT
//
// M19 step 3: programs of ours run on the card. The first is a few instructions in assembly, the second is in
// Zig (programs/); the compiler's object files are read here, for the instructions and for what the card
// has to be told of them. They run from the programs' queue of compute.zig, by the page tables of paging.zig.
//
// The registers and packets follow Linux's amdgpu driver, v7.3 (drivers/gpu/drm/amd: amdgpu/nvd.h, gfx_v10_0.c,
// and gfx_v9_0.c, which runs programs to clear registers; include/asic_reg: gc_10_3_0, and
// include/navi10_enum.h), which has this licence (MIT):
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
// What an object file says of a program is described in LLVM's "User Guide for AMDGPU Backend". Has host tests.

const std = @import("std");
const discovery = @import("discovery.zig");
const paging = @import("paging.zig");
const state = @import("state.zig");

const mib = 1 << 20;
const page_len = 4096;

/// A program as the compiler made it.
pub const Program = struct {
    code: []align(1) const u32,
    /// COMPUTE_PGM_RSRC1 to 3: how many registers it needs, what it is given in them, and how it calculates.
    resources: [3]u32,
    /// How many of its registers the driver fills.
    given: u32,
    /// Of these, the first four are for memory of its own, which it has none of; and an address of its arguments comes next.
    has_buffer: bool,
    has_arguments: bool,
    /// Of its arguments, in bytes.
    arguments_len: u32,
    /// 32 threads at a time, not 64.
    narrow: bool,
    /// Memory that a group shares, in bytes.
    group_len: u32,

    pub const Bad = error{
        NotAnObject,
        /// It is for another card.
        NotForThisCard,
        NoSuchProgram,
        /// It has places that somebody would have to fill in.
        NotWhole,
        /// It wants something that the driver doesn't give.
        WantsMore,
    };

    fn int(comptime T: type, bytes: []const u8, at: u64) Bad!T {
        if (bytes.len < at or bytes.len - at < @sizeOf(T)) return error.NotAnObject;
        return std.mem.readInt(T, bytes[@intCast(at)..][0..@sizeOf(T)], .little);
    }

    fn part(bytes: []const u8, at: u64, len: u64) Bad![]const u8 {
        if (bytes.len < at or bytes.len - at < len) return error.NotAnObject;
        return bytes[@intCast(at)..][0..@intCast(len)];
    }

    const Section = struct {
        kind: u32,
        flags: u64,
        bytes: []const u8,
        link: u32,
        info: u32,

        fn of(object: []const u8, i: u64) Bad!Section {
            const start = try int(u64, object, 0x28);
            if (object.len < start) return error.NotAnObject;
            const h = try part(object, start + 64 * i, 64);
            const kind = try int(u32, h, 4);
            const none = kind == std.elf.SHT_NOBITS;
            return .{
                .kind = kind,
                .flags = try int(u64, h, 8),
                .bytes = if (none) &.{} else try part(object, try int(u64, h, 0x18), try int(u64, h, 0x20)),
                .link = try int(u32, h, 0x28),
                .info = try int(u32, h, 0x2c),
            };
        }
    };

    const Symbol = struct { section: u16, bytes: []const u8 };

    /// The bytes that `name` with `after` behind it stands for.
    fn find(object: []const u8, name: []const u8, after: []const u8) Bad!Symbol {
        for (0..try int(u16, object, 0x3c)) |i| {
            const table: Section = try .of(object, i);
            if (table.kind != std.elf.SHT_SYMTAB) continue;
            const names: Section = try .of(object, table.link);
            for (0..table.bytes.len / 24) |j| {
                const s = table.bytes[24 * j ..][0..24];
                const n = try int(u32, s, 0);
                if (names.bytes.len < n) return error.NotAnObject;
                const rest = std.mem.sliceTo(names.bytes[n..], 0);
                if (rest.len != name.len + after.len or !std.mem.startsWith(u8, rest, name) or !std.mem.endsWith(u8, rest, after)) continue;
                const section = try int(u16, s, 6);
                if (section == 0) return error.NotWhole;
                return .{ .section = section, .bytes = try part((try Section.of(object, section)).bytes, try int(u64, s, 8), try int(u64, s, 16)) };
            }
        }
        return error.NoSuchProgram;
    }

    pub fn parse(object: []const u8, name: []const u8) Bad!Program {
        if (object.len < 64 or !std.mem.startsWith(u8, object, "\x7fELF\x02\x01") or try int(u16, object, 0x10) != @backingInt(std.elf.ET.REL)) return error.NotAnObject;
        // AMD's graphics cards, and of these gfx1034.
        if (try int(u16, object, 0x12) != 224 or try int(u32, object, 0x30) & 0xff != 0x3e) return error.NotForThisCard;
        const text = try find(object, name, "");
        const about = (try find(object, name, ".kd")).bytes;
        if (about.len != 64 or text.bytes.len == 0 or text.bytes.len % 4 != 0) return error.NotAnObject;
        for (0..try int(u16, object, 0x3c)) |i| {
            const s: Section = try .of(object, i);
            if ((s.kind == std.elf.SHT_RELA or s.kind == std.elf.SHT_REL) and s.info == text.section and s.bytes.len != 0) return error.NotWhole;
        }
        const wants = try int(u16, about, 56);
        var p: Program = .{
            .code = std.mem.bytesAsSlice(u32, text.bytes),
            .resources = .{ try int(u32, about, 48), try int(u32, about, 52), try int(u32, about, 44) },
            .given = try int(u32, about, 52) >> 1 & 0x1f,
            .has_buffer = wants & 1 != 0,
            .has_arguments = wants & 1 << 3 != 0,
            .arguments_len = try int(u32, about, 8),
            .narrow = wants & 1 << 10 != 0,
            .group_len = try int(u32, about, 0),
        };
        // No memory of its own, and nothing else in its registers.
        if (try int(u32, about, 4) != 0 or p.resources[1] & 1 != 0) return error.WantsMore;
        // That of its group is for the driver to say, in blocks; the compiler leaves the place empty.
        if (max_group_len < p.group_len or p.resources[1] & 0x1ff << 15 != 0) return error.WantsMore;
        p.resources[1] |= (p.group_len + group_block - 1) / group_block << 15;
        if (wants & ~@as(u16, 1 | 1 << 3 | 1 << 10) != 0 or try int(u16, about, 58) != 0) return error.WantsMore;
        const usual = 4 * @as(u32, @intFromBool(p.has_buffer)) + 2 * @as(u32, @intFromBool(p.has_arguments));
        if (p.given < usual or max_given < p.given) return error.WantsMore;
        // The processor's rights, and stops for whoever looks for mistakes.
        if (p.resources[0] & (1 << 20 | 1 << 22) != 0 or p.resources[1] & (1 << 6 | 0x7f << 24 | 3 << 13) != 0) return error.WantsMore;
        return p;
    }
};

/// So many registers can be filled from the queue.
const max_given = 16;

const max_group_len = 0x1_0000;
const group_block = 512;

pub const Packets = struct {
    words: [64]u32 = undefined,
    len: usize = 0,

    fn add(p: *Packets, op: u32, all: []const u32) void {
        p.words[p.len] = 3 << 30 | @as(u32, @intCast(all.len - 1)) << 16 | op << 8;
        @memcpy(p.words[p.len + 1 ..][0..all.len], all);
        p.len += 1 + all.len;
    }

    /// Registers from `first` on, as gc_10_3_0 counts them.
    fn registers(p: *Packets, first: u32, all: []const u32) void {
        var words: [1 + max_given]u32 = undefined;
        // Counted from 0x2c00; the part's own start at 0x1260.
        words[0] = gc_start + first - 0x2c00;
        @memcpy(words[1..][0..all.len], all);
        p.add(0x76, words[0 .. 1 + all.len]);
    }

    const gc_start = 0x1260;
    const start = 0x1ba4;
    const place = 0x1bac;
    const resources = 0x1bb2;
    const limits = 0x1bb5;
    const resources3 = 0x1bc8;
    const given = 0x1be0;

    /// Have `groups` groups of `in_group` threads each run the program whose instructions are at `code`.
    pub fn of(program: Program, code: u64, values: []const u32, groups: u32, in_group: u32) Packets {
        std.debug.assert(values.len == program.given and code % 256 == 0);
        var p: Packets = .{};
        // What the caches hold of memory is written to it and forgotten, instructions too, as in Linux before a job.
        p.add(0x58, &.{ 0, 0xffff_ffff, 0xff_ffff, 0, 0, 0xa, 1 << 0 | 1 << 4 | 1 << 5 | 1 << 7 | 1 << 8 | 1 << 9 | 1 << 14 | 1 << 15 });
        // The first group's number, and the threads of a group.
        p.registers(start, &.{ 0, 0, 0, in_group, 1, 1 });
        p.registers(place, &.{ @truncate(code >> 8), @intCast(code >> 40) });
        p.registers(resources, program.resources[0..2]);
        // No limits, all units, and no memory for each thread.
        p.registers(limits, &.{ 0, 0xffff_ffff, 0xffff_ffff, 0, 0xffff_ffff, 0xffff_ffff });
        p.registers(resources3, program.resources[2..3]);
        if (values.len != 0) p.registers(given, values);
        p.add(0x15, &.{ groups, 1, 1, 1 | @as(u32, if (program.narrow) 1 << 15 else 0) });
        // Wait until it has ended.
        p.add(0x46, &.{7 | 4 << 8});
        return p;
    }
};

const Name = enum {
    /// Which of the units that there are several of a register is read of.
    which,
    /// One word of what a thread's unit knows of it: which, and that.
    thread_index,
    thread_data,
    active,
    fault,
    fault_low,
    fault_high,
};

fn gc(base: u8, number: u32) state.Register {
    return .{ .part = discovery.gc, .base = base, .number = number };
}

const registers = std.EnumArray(Name, state.Register).init(.{
    .which = gc(1, 0x2200),
    .thread_index = gc(0, 0x1118),
    .thread_data = gc(0, 0x1119),
    .active = gc(0, 0x127b),
    .fault = gc(0, 0x15c8),
    .fault_low = gc(0, 0x15c9),
    .fault_high = gc(0, 0x15ca),
});

pub const Numbers = std.EnumArray(Name, u32);

pub fn numbers(parts: []const discovery.Part) state.Error!Numbers {
    var n: Numbers = .initUndefined();
    for (std.enums.values(Name)) |name| n.set(name, try state.numberOf(parts, registers.get(name)));
    // The packets count registers from there.
    if (try state.numberOf(parts, gc(0, 0)) != Packets.gc_start) return error.OutOfReach;
    return n;
}

pub const Error = error{
    MemoryWrong,
    /// Too long for its page, or it wants other values than it is given.
    ProgramUnusable,
    /// The card did not say that the program was done.
    ProgramStays,
    /// It did, but the words are not all there, or something else was written.
    ProgramWrong,
    FaultReported,
};

pub const Run = struct {
    /// After how many milliseconds it was done.
    ms: ?u32 = null,
    fault: u32 = 0,
    fault_at: u64 = 0,
};

pub const Report = struct {
    stage: []const u8 = "nothing",
    runs: [2]Run = @splat(.{}),
    /// Threads, 32 at a time, that were still there when a program did not end.
    left: u32 = 0,
    /// As in compute.zig; and what is there, and was to be.
    compared: usize = 0,
    wrong: usize = 0,
    first: usize = 0,
    is: u32 = 0,
    wanted: u32 = 0,
};

/// What it needs of the card's memory, from a multiple of 1 MiB on.
pub const area_len = mib;

/// In the area: each program's page, and that of the second's arguments; and from `data_at` on nothing is to change but what they write.
const code_at = [_]usize{ 0, page_len };
const arguments_at = 2 * page_len;
const data_at = 0x1_0000;
/// The buffers' pages, in the order that the programs see them.
const first_page = data_at + 9 * page_len;
const second_pages = [_]usize{ data_at + 33 * page_len, data_at + 20 * page_len };

/// Between these is nothing, so that a program that goes on behind its end is reported.
const code_va = [_]u64{ 0x1234_5010_0000, 0x1234_5010_2000 };
const arguments_va = 0x1234_5010_4000;
const first_va = 0x1234_5010_6000;
const second_va = 0x1234_5010_8000;

const threads = 64;
const second_groups = 4;
/// Where in its pages each writes: in the middle of one, and over the end of one.
const first_from = 0x700;
const second_from = 0xe00;
const seed = 0x1234_5678;

/// s_code_end, which compilers put behind a program: the card reads ahead.
pub const behind = 0xbf9f_0000;

fn pattern(at: usize) u32 {
    return @truncate((at / 4 + 1) *% 0x9fb2_1c65_1e98_df25 >> 20);
}

/// Has a program run, and says what became of it.
pub fn Launcher(comptime Io: type) type {
    return struct {
        io: Io,
        n: *const Numbers,
        /// Threads, 32 at a time, that are still there when it does not end.
        left: *u32,

        const Self = @This();

        fn get(s: Self, name: Name) u32 {
            return s.io.read(s.n.get(name));
        }

        fn set(s: Self, name: Name, v: u32) !void {
            try s.io.write(s.n.get(name), v);
        }

        /// One word that a unit knows of the threads of number `wave`.
        fn ofThreads(s: Self, wave: u32, word: u32) !u32 {
            try s.set(.thread_index, wave | word << 16);
            return s.get(.thread_data);
        }

        /// Threads that are there though all should have ended: where they are, and why.
        fn lookAtThreads(s: Self) !void {
            s.io.say("  threads of queues at work: {x:0>8}\n", .{s.get(.active)});
            const all = 1 << 31 | 1 << 30 | 1 << 29;
            errdefer s.set(.which, all) catch {};
            for (0..2) |half| for (0..32) |unit| {
                try s.set(.which, @intCast(half << 8 | unit));
                for (0..20) |i| {
                    const wave: u32 = @intCast(i);
                    const status = try s.ofThreads(wave, 0x102);
                    if (status & 1 << 16 == 0) continue;
                    s.left.* += 1;
                    if (4 < s.left.*) continue;
                    s.io.say("  half {d}, unit {d}, {d}: status {x:0>8}, trap {x:0>8}, at 0x{x}, instruction {x:0>8}, threads {x:0>8}\n", .{
                        half, unit, wave, status, try s.ofThreads(wave, 0x103), @as(u64, try s.ofThreads(wave, 0x109)) << 32 | try s.ofThreads(wave, 0x108), try s.ofThreads(wave, 0x10a), try s.ofThreads(wave, 0x27e),
                    });
                }
            };
            try s.set(.which, all);
            // Which numbers units have is not in Linux's source, so all that there may be are asked.
            s.io.say("  found, of 64 units asked: {d} times 32 threads\n", .{s.left.*});
        }

        /// Nothing is printed if it ended.
        pub fn launch(s: Self, queue: anytype, p: Packets, r: *Run) !void {
            r.ms = try queue.do(p.words[0..p.len]);
            r.fault = s.get(.fault);
            r.fault_at = (@as(u64, s.get(.fault_high)) << 32 | s.get(.fault_low)) << 12;
            if (r.ms != null) return;
            s.io.say("  it did not end; fault {x:0>8} at 0x{x}\n", .{ r.fault, r.fault_at });
            try s.lookAtThreads();
        }
    };
}

pub fn Programs(comptime Io: type, comptime Space: type) type {
    return struct {
        io: Io,
        n: *const Numbers,
        tables: Space,
        /// Where the area is, from the start of the card's memory.
        at: u64,
        r: *Report,
        area: [*]align(4096) volatile u8,
        programs: [2]Program,

        const Self = @This();

        fn begin(s: Self, stage: []const u8) void {
            s.r.stage = stage;
            s.io.say("{s}\n", .{stage});
        }

        fn words(s: Self) [*]volatile u32 {
            return @ptrCast(s.area);
        }

        const arguments = [_]u32{ @truncate(second_va + second_from), (second_va + second_from) >> 32, seed };

        /// What is to be at the byte `at` of the area after the first `done` programs.
        fn expected(s: Self, at: usize, done: usize) u32 {
            const i = at % page_len / 4;
            for (code_at, s.programs) |page, p| if (at - at % page_len == page) return if (i < p.code.len) p.code[i] else behind;
            if (at - at % page_len == arguments_at) return if (i < arguments.len) arguments[i] else 0;
            if (at < data_at) return 0;
            if (0 < done and first_page + first_from <= at and at < first_page + first_from + 4 * threads) return 0x51de_0000 | @as(u32, @intCast((at - first_page - first_from) / 4));
            if (1 < done) for (second_pages, 0..) |page, j| if (at - at % page_len == page) {
                const byte = page_len * j + at % page_len;
                if (second_from <= byte and byte < second_from + 4 * threads * second_groups) return (@as(u32, @intCast((byte - second_from) / 4)) +% seed) *% 0x9e37_79b9;
            };
            return pattern(at);
        }

        fn compare(s: Self, queue: anytype, done: usize) !void {
            try queue.invalidate();
            s.r.compared = 0;
            s.r.wrong = 0;
            for (0..area_len / 4) |i| {
                const is = s.words()[i];
                const wanted = s.expected(4 * i, done);
                s.r.compared += 1;
                if (is == wanted) continue;
                if (s.r.wrong == 0) {
                    s.r.first = 4 * i;
                    s.r.is = is;
                    s.r.wanted = wanted;
                }
                s.r.wrong += 1;
            }
        }

        fn map(s: Self, queue: anytype) !void {
            const Entry = paging.Entry;
            for (code_va, code_at) |va, at| try s.tables.map(va, s.at + at, Entry.readable | Entry.executable);
            try s.tables.map(arguments_va, s.at + arguments_at, Entry.readable);
            try s.tables.map(first_va, s.at + first_page, Entry.readable | Entry.writable);
            for (second_pages, 0..) |page, i| try s.tables.map(second_va + page_len * i, s.at + page, Entry.readable | Entry.writable);
            try queue.flush();
            try s.tables.forget();
        }

        fn one(s: Self, queue: anytype, i: usize, values: []const u32, groups: u32) !void {
            const r = &s.r.runs[i];
            const p: Packets = .of(s.programs[i], code_va[i], values, groups, threads);
            const launcher: Launcher(Io) = .{ .io = s.io, .n = s.n, .left = &s.r.left };
            try launcher.launch(queue, p, r);
            try s.compare(queue, i + 1);
            if (r.ms) |ms| s.io.say("  after {d} ms", .{ms}) else s.io.say("  so far", .{});
            s.io.say("; {d} of {d} words wrong\n", .{ s.r.wrong, s.r.compared });
            if (s.r.wrong != 0) s.io.say("  the first at 0x{x}: {x:0>8} instead of {x:0>8}\n", .{ s.r.first, s.r.is, s.r.wanted });
            if (r.ms == null) return error.ProgramStays;
            if (r.fault != 0) {
                s.io.say("  fault {x:0>8} at 0x{x}\n", .{ r.fault, r.fault_at });
                return error.FaultReported;
            }
            if (s.r.wrong != 0) return error.ProgramWrong;
        }

        /// `queue` has `do`, `flush` and `invalidate`: compute.zig's Session.
        pub fn run(s: Self, queue: anytype) !void {
            for (s.programs) |p| if (page_len - 256 < 4 * p.code.len) return error.ProgramUnusable;
            if (s.programs[0].given != 2 or s.programs[0].has_buffer or s.programs[0].has_arguments) return error.ProgramUnusable;
            if (s.programs[1].given != 6 or !s.programs[1].has_buffer or !s.programs[1].has_arguments or s.programs[1].arguments_len != 4 * arguments.len) return error.ProgramUnusable;

            s.begin("trying the memory for programs");
            for (0..area_len / 4) |i| s.words()[i] = s.expected(4 * i, 0);
            try queue.flush();
            try s.compare(queue, 0);
            if (s.r.wrong != 0) return error.MemoryWrong;
            try s.map(queue);

            s.begin("having 64 threads of the card run a program in assembly");
            const to = first_va + first_from;
            try s.one(queue, 0, &.{ @truncate(to), to >> 32 }, 1);
            s.begin("having 4 times 64 run one in Zig");
            try s.one(queue, 1, &.{ 0, 0, 0, 0, @truncate(arguments_va), arguments_va >> 32 }, second_groups);
            s.r.stage = "all done";
        }
    };
}

// ---- Host tests ----

const testing = std.testing;

const first_object = @embedFile("first_program");
const second_object = @embedFile("numbers_program");

/// The programs' queue and the card behind it, by numbers written here by hand, not by those above. It knows what
/// the two programs do, and has to find all that they need where they look for it.
const Model = struct {
    const place = 0xb0_0000;

    near: []align(4096) u8,
    far: []align(4096) u8,
    n: Numbers,
    values: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    trace: std.ArrayList([2]u32) = .empty,
    /// Every packet that it was given.
    told: std.ArrayList(u32) = .empty,
    /// Registers of a program, from 0x2c00 on; not known before they are set.
    set: [0x400]?u32 = @splat(null),
    pages: [16][3]u64 = undefined,
    count: usize = 0,
    known: usize = 0,
    /// Entries that have got to the card's memory.
    there: usize = 0,
    /// The caches have not forgotten what was there before.
    old: bool = true,
    dispatched: usize = 0,
    waited: bool = false,
    failure: ?[]const u8 = null,

    // Faults to be put in.
    broken_memory: bool = false,
    /// This program does not end.
    stays: ?usize = null,
    /// This program changes this byte too.
    breaks: ?struct { usize, usize } = null,
    /// So many threads more are there.
    crowd: u32 = 0,
    /// Lines that were written about threads.
    lines: usize = 0,
    /// This program doesn't write.
    idle: ?usize = null,

    fn init() !*Model {
        const m = try testing.allocator.create(Model);
        var made: discovery.Made = .init(&discovery.navi24);
        var room: [64]discovery.Part = undefined;
        m.* = .{
            .near = try testing.allocator.alignedAlloc(u8, .fromByteUnits(4096), area_len),
            .far = try testing.allocator.alignedAlloc(u8, .fromByteUnits(4096), area_len),
            .n = try numbers(try discovery.parse(&made.bytes, &room)),
        };
        @memset(m.near, 0x55);
        @memset(m.far, 0xaa);
        return m;
    }

    fn deinit(m: *Model) void {
        testing.allocator.free(m.near);
        testing.allocator.free(m.far);
        m.values.deinit(testing.allocator);
        m.trace.deinit(testing.allocator);
        m.told.deinit(testing.allocator);
        testing.allocator.destroy(m);
    }

    fn wrong(m: *Model, what: []const u8) void {
        if (m.failure == null) m.failure = what;
    }

    pub fn read(m: *Model, register: u32) u32 {
        if (register == 0x2379) {
            // One thing of threads: unit 9 of the second half has two that are there.
            if (m.values.get(0xc200) != 0x109) return 0;
            const index = m.values.get(0x2378) orelse return 0;
            const wave = index & 0xffff;
            if (wave != 0 and wave != 19 and m.crowd <= wave) return 0;
            return switch (index >> 16) {
                0x102 => 0x0001_0000,
                0x103 => 0x100,
                0x108 => 0x5010_0010,
                0x109 => 0x1234,
                0x10a => 0xdc70_8000,
                0x27e => 0xffff_ffff,
                else => blk: {
                    m.wrong("what is asked of a thread");
                    break :blk 0;
                },
            };
        }
        return m.values.get(register) orelse 0;
    }

    pub fn write(m: *Model, register: u32, v: u32) !void {
        if (register != 0xc200 and register != 0x2378) m.wrong("a register that is none of its");
        try m.trace.append(testing.allocator, .{ register, v });
        try m.values.put(testing.allocator, register, v);
    }

    pub fn say(m: *Model, comptime fmt: []const u8, args: anytype) void {
        if (comptime std.mem.startsWith(u8, fmt, "  half")) m.lines += 1;
        std.debug.assert(std.fmt.count(fmt, args) != 0);
    }

    pub fn map(m: *Model, va: u64, to: u64, flags: u64) !void {
        m.pages[m.count] = .{ va, to, flags };
        m.count += 1;
    }

    pub fn forget(m: *Model) !void {
        if (m.there != m.count) m.wrong("entries that the card does not have yet");
        m.known = m.count;
    }

    pub fn flush(m: *Model) !void {
        @memcpy(m.far, m.near);
        if (m.broken_memory) m.far[0x7_0003] ^= 1;
        m.old = true;
        m.there = m.count;
    }

    pub fn invalidate(m: *Model) !void {
        @memcpy(m.near, m.far);
    }

    /// The word there, if the page may be used so: 0x10 to run, 0x20 to read, 0x40 to write.
    fn at(m: *Model, va: u64, how: u64) ?*align(4) [4]u8 {
        for (m.pages[0..m.known]) |p| if (p[0] == va & ~@as(u64, 0xfff) and p[2] & how == how) {
            return @alignCast(m.far[@intCast(p[1] - place + (va & 0xfff))..][0..4]);
        };
        m.wrong("an address that is nowhere, or not for that");
        return null;
    }

    fn word(m: *Model, va: u64, how: u64) u32 {
        return std.mem.readInt(u32, m.at(va, how) orelse return 0, .little);
    }

    fn put(m: *Model, va: u64, v: u32) void {
        if (m.idle == m.dispatched) return;
        std.mem.writeInt(u32, m.at(va, 0x40) orelse return, v, .little);
    }

    fn holds(m: *Model, number: u32) u32 {
        return m.set[number - 0x2c00] orelse {
            m.wrong("a register that was not set");
            return 0;
        };
    }

    fn long(m: *Model, number: u32) u64 {
        return @as(u64, m.holds(number + 1)) << 32 | m.holds(number);
    }

    pub fn do(m: *Model, packets: []const u32) !?u32 {
        try m.told.appendSlice(testing.allocator, packets);
        m.waited = false;
        var i: usize = 0;
        while (i < packets.len) {
            const head = packets[i];
            const len = (head >> 16 & 0x3fff) + 1;
            if (head >> 30 != 3 or head & 0xff != 0 or packets.len < i + 1 + len) {
                m.wrong("not a packet");
                return null;
            }
            const w = packets[i + 1 ..][0..len];
            switch (head >> 8 & 0xff) {
                // All that is held of memory, and instructions with it.
                0x58 => if (len == 7 and w[0] == 0 and w[1] == 0xffff_ffff and w[2] == 0xff_ffff and w[3] == 0 and w[4] == 0 and w[6] == 0xc3b1) {
                    m.old = false;
                } else m.wrong("what is to be forgotten"),
                0x76 => for (w[1..], 0..) |v, j| {
                    m.set[w[0] + j] = v;
                },
                0x15 => try m.dispatch(w),
                0x46 => {
                    if (len != 1 or w[0] != 0x407) m.wrong("what is waited for");
                    m.waited = true;
                },
                else => m.wrong("a packet not known"),
            }
            i += 1 + len;
        }
        if (!m.waited) m.wrong("nobody waits for its end");
        if (m.stays) |p| if (m.dispatched == p + 1) return null;
        return 4;
    }

    fn dispatch(m: *Model, w: []const u32) !void {
        const program = m.dispatched;
        defer m.dispatched += 1;
        if (m.old) m.wrong("the caches are old");
        if (w.len != 4 or w[1] != 1 or w[2] != 1 or w[3] != 0x8001) return m.wrong("how it is started");
        for ([_]u32{ 0x2e04, 0x2e05, 0x2e06, 0x2e15, 0x2e18, 0x2e28 }) |r| if (m.holds(r) != 0) m.wrong("a register that is to be 0");
        for ([_]u32{ 0x2e16, 0x2e17, 0x2e19, 0x2e1a }) |r| if (m.holds(r) != 0xffff_ffff) m.wrong("not on all units");
        if (m.holds(0x2e07) != 64 or m.holds(0x2e08) != 1 or m.holds(0x2e09) != 1) m.wrong("how many threads");
        const code = m.long(0x2e0c) << 8;
        if (m.stays == program) return;
        switch (m.word(code, 0x10)) {
            0x3402_0082 => {
                for ([_]u32{ 0x3402_0082, 0x3800_00ff, 0x51de_0000, 0xdc70_8000, 0x0000_0001, 0xbf81_0000, 0xbf9f_0000 }, 0..) |v, i| if (m.word(code + 4 * i, 0x10) != v) m.wrong("the instructions");
                if (m.holds(0x2e12) != 0xe0ac_0000 or m.holds(0x2e13) != 4) m.wrong("what it needs");
                const to = m.long(0x2e40);
                for (0..64 * w[0]) |i| m.put(to + 4 * (i % 64), 0x51de_0000 | @as(u32, @intCast(i % 64)));
            },
            0xbfa1_0001 => {
                const p: Program = try .parse(second_object, "numbers");
                for (p.code, 0..) |v, i| if (m.word(code + 4 * i, 0x10) != v) m.wrong("the instructions");
                if (m.word(code + 4 * p.code.len, 0x10) != 0xbf9f_0000) m.wrong("what is behind them");
                // Six registers and the group's number.
                if (m.holds(0x2e12) != 0xe0af_0000 or m.holds(0x2e13) != 0x8c) m.wrong("what it needs");
                const from = m.long(0x2e44);
                const to = @as(u64, m.word(from + 4, 0x20)) << 32 | m.word(from, 0x20);
                const add = m.word(from + 8, 0x20);
                for (0..64 * w[0]) |i| m.put(to + 4 * i, (@as(u32, @intCast(i)) +% add) *% 2654435769);
            },
            else => m.wrong("no program"),
        }
        if (m.breaks) |b| if (b[0] == program) {
            m.far[b[1]] ^= 1;
        };
    }

    fn run(m: *Model, r: *Report) !void {
        return m.runThese(r, .{ try .parse(first_object, "first"), try .parse(second_object, "numbers") });
    }

    fn runThese(m: *Model, r: *Report, programs: [2]Program) !void {
        const all: Programs(*Model, *Model) = .{ .io = m, .n = &m.n, .tables = m, .at = place, .r = r, .area = m.near.ptr, .programs = programs };
        const result = all.run(m);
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

test "what the compiler says of the programs" {
    const a: Program = try .parse(first_object, "first");
    // Put together by hand from the instructions' fields, before the assembler was asked; AMD's manual was not used.
    // v_lshlrev_b32 v1, 2, v0: the operation 26, v1, v0, and 130, which is the number 2;
    // v_or_b32 v0, 0x51de0000, v0: 28, v0, v0, and 255, for the word behind it;
    // global_store_dword v1, v0, s[0:1]: 28, with 2 for global; then s0, v0 and v1; s_endpgm: 1.
    try testing.expectEqual(26 << 25 | 1 << 17 | 0 << 9 | 130, a.code[0]);
    try testing.expectEqual(28 << 25 | 0 << 17 | 0 << 9 | 255, a.code[1]);
    try testing.expectEqual(0x37 << 26 | 28 << 18 | 2 << 14, a.code[3]);
    try testing.expectEqual(0 << 16 | 0 << 8 | 1, a.code[4]);
    try testing.expectEqual(0x17f << 23 | 1 << 16, a.code[5]);
    try testing.expectEqualSlices(u32, &.{ 0x3402_0082, 0x3800_00ff, 0x51de_0000, 0xdc70_8000, 0x0000_0001, 0xbf81_0000 }, &@as([6]u32, a.code[0..6].*));
    try testing.expectEqual(6, a.code.len);
    try testing.expectEqual([3]u32{ 0xe0ac_0000, 4, 0 }, a.resources);
    try testing.expectEqual(2, a.given);
    try testing.expect(!a.has_buffer and !a.has_arguments and a.narrow);
    const b: Program = try .parse(second_object, "numbers");
    try testing.expectEqual([3]u32{ 0xe0af_0000, 0x8c, 0 }, b.resources);
    try testing.expectEqual(6, b.given);
    try testing.expectEqual(12, b.arguments_len);
    try testing.expect(b.has_buffer and b.has_arguments and b.narrow);
    try testing.expectEqual(0xbf81_0000, b.code[b.code.len - 1]);
}

test "an object file that is refused" {
    try testing.expectError(error.NoSuchProgram, Program.parse(first_object, "numbers"));
    try testing.expectError(error.NoSuchProgram, Program.parse(first_object, "firs"));
    try testing.expectError(error.NotAnObject, Program.parse(first_object[0..63], "first"));
    var bytes: [first_object.len]u8 = undefined;
    // Wherever it ends, it is not used.
    for (0..first_object.len) |len| {
        @memcpy(bytes[0..len], first_object[0..len]);
        try testing.expect(std.meta.isError(Program.parse(bytes[0..len], "first")));
    }
    // Where the description is in the file, from the list of sections.
    const about = 0x140;
    const relocation = 0x268 + 64 * 3;
    for ([_]struct { usize, u8, Program.Bad }{
        .{ 0, 0, error.NotAnObject },
        .{ 4, 1, error.NotAnObject },
        .{ 0x10, 2, error.NotAnObject },
        .{ 0x12, 62, error.NotForThisCard },
        .{ 0x30, 0x36, error.NotForThisCard },
        // For the instructions instead of the description.
        .{ relocation + 0x2c, 1, error.NotWhole },
        // Too much memory of its group, and a place that is not empty; its own, and who sees to that.
        .{ about + 2, 2, error.WantsMore },
        .{ about + 54, 1, error.WantsMore },
        .{ about + 4, 4, error.WantsMore },
        .{ about + 52, 5, error.WantsMore },
        // Stops, and rights.
        .{ about + 52, 4 | 1 << 6, error.WantsMore },
        .{ about + 55, 1, error.WantsMore },
        .{ about + 53, 1 << 5, error.WantsMore },
        .{ about + 50, 0xac | 1 << 4, error.WantsMore },
        .{ about + 50, 0xac | 1 << 6, error.WantsMore },
        // More in its registers, or more than are filled.
        .{ about + 56, 2, error.WantsMore },
        .{ about + 58, 1, error.WantsMore },
        .{ about + 56, 9, error.WantsMore },
        .{ about + 52, 17 << 1, error.WantsMore },
    }) |c| {
        @memcpy(&bytes, first_object);
        bytes[c[0]] = c[1];
        try testing.expectError(c[2], Program.parse(&bytes, "first"));
    }
}

test "what the queue is told" {
    var m: *Model = try .init();
    defer m.deinit();
    var r: Report = .{};
    try m.run(&r);
    // By hand, from nvd.h and gc_10_3_0; the resources as the compiler has them.
    try testing.expectEqualSlices(u32, &.{
        0xc006_5800, 0,           0xffff_ffff, 0xff_ffff,   0,           0,           0xa,         0xc3b1,
        0xc006_7600, 0x204,       0,           0,           0,           64,          1,           1,
        0xc002_7600, 0x20c,       0x3450_1000, 0x12,        0xc002_7600, 0x212,       0xe0ac_0000, 4,
        0xc006_7600, 0x215,       0,           0xffff_ffff, 0xffff_ffff, 0,           0xffff_ffff, 0xffff_ffff,
        0xc001_7600, 0x228,       0,           0xc002_7600, 0x240,       0x5010_6700, 0x1234,      0xc003_1500,
        1,           1,           1,           0x8001,      0xc000_4600, 0x407,
        // the second
              0xc006_5800, 0,
        0xffff_ffff, 0xff_ffff,   0,           0,           0xa,         0xc3b1,      0xc006_7600, 0x204,
        0,           0,           0,           64,          1,           1,           0xc002_7600, 0x20c,
        0x3450_1020, 0x12,        0xc002_7600, 0x212,       0xe0af_0000, 0x8c,        0xc006_7600, 0x215,
        0,           0xffff_ffff, 0xffff_ffff, 0,           0xffff_ffff, 0xffff_ffff, 0xc001_7600, 0x228,
        0,           0xc006_7600, 0x240,       0,           0,           0,           0,           0x5010_4000,
        0x1234,      0xc003_1500, 4,           1,           1,           0x8001,      0xc000_4600, 0x407,
    }, m.told.items);
    // Nothing is written to registers when all is well.
    try testing.expectEqual(0, m.trace.items.len);
}

test "what the programs do" {
    var m: *Model = try .init();
    defer m.deinit();
    var r: Report = .{};
    try m.run(&r);
    try testing.expectEqualStrings("all done", r.stage);
    try testing.expectEqual([2]Run{ .{ .ms = 4 }, .{ .ms = 4 } }, r.runs);
    try testing.expectEqual(0x4_0000, r.compared);
    try testing.expectEqual(0, r.wrong);
    // By hand: the first and last word of each, and where the second goes over the end of a page.
    try testing.expectEqual(0x51de_0000, m.farWord(0x1_9700));
    try testing.expectEqual(0x51de_003f, m.farWord(0x1_97fc));
    try testing.expectEqual(@as(u32, @truncate(0x1234_5678 * 0x9e37_79b9)), m.farWord(0x3_1e00));
    try testing.expectEqual(@as(u32, @truncate((0x1234_5678 + 127) * 0x9e37_79b9)), m.farWord(0x3_1ffc));
    try testing.expectEqual(@as(u32, @truncate((0x1234_5678 + 128) * 0x9e37_79b9)), m.farWord(0x2_4000));
    try testing.expectEqual(@as(u32, @truncate((0x1234_5678 + 255) * 0x9e37_79b9)), m.farWord(0x2_41fc));
    // The pages: instructions only to run and read, arguments only to read.
    try testing.expectEqualSlices([3]u64, &.{
        .{ 0x1234_5010_0000, 0xb0_0000, 0x30 },
        .{ 0x1234_5010_2000, 0xb0_1000, 0x30 },
        .{ 0x1234_5010_4000, 0xb0_2000, 0x20 },
        .{ 0x1234_5010_6000, 0xb1_9000, 0x60 },
        .{ 0x1234_5010_8000, 0xb3_1000, 0x60 },
        .{ 0x1234_5010_9000, 0xb2_4000, 0x60 },
    }, m.pages[0..m.known]);
}

test "a program that does something else" {
    for (0..2) |i| {
        // It writes nothing, or too much, wherever that is.
        for ([_]?usize{ null, 0x4, 0x1ffd, 0x2008, 0x3000, 0x1_0000, 0x1_96fc, 0x1_9800, 0x3_1dfc, 0x2_4200, 0xf_ffff }) |byte| {
            var m: *Model = try .init();
            defer m.deinit();
            if (byte) |b| m.breaks = .{ i, b } else m.idle = i;
            var r: Report = .{};
            try testing.expectError(error.ProgramWrong, m.run(&r));
            try testing.expectEqual(i + 1, m.dispatched);
            if (byte) |b| {
                try testing.expectEqual(1, r.wrong);
                try testing.expectEqual(b & ~@as(usize, 3), r.first);
                try testing.expectEqual(@as(u32, 1) << @intCast(8 * (b % 4)), r.is ^ r.wanted);
            } else {
                try testing.expectEqual(([_]usize{ 64, 256 })[i], r.wrong);
                // The first of them all: of the second program's, on the page that it sees as the second.
                try testing.expectEqual(([_]usize{ 0x1_9700, 0x2_4000 })[i], r.first);
            }
        }
        // It does not end: its threads are looked at, and all is read as before afterwards.
        {
            var m: *Model = try .init();
            defer m.deinit();
            m.stays = i;
            var r: Report = .{};
            try testing.expectError(error.ProgramStays, m.run(&r));
            try testing.expectEqual(i + 1, m.dispatched);
            try testing.expectEqual(null, r.runs[i].ms);
            try testing.expectEqual(2, r.left);
            try testing.expectEqual(0xe000_0000, m.values.get(0xc200));
            // 64 units with 20 numbers each, six more words of two of them, and the units' numbers.
            try testing.expectEqual(64 * 20 + 2 * 5 + 64 + 1, m.trace.items.len);
        }
        // Of many, four are shown and all are counted.
        {
            var m: *Model = try .init();
            defer m.deinit();
            m.stays = i;
            m.crowd = 7;
            var r: Report = .{};
            try testing.expectError(error.ProgramStays, m.run(&r));
            try testing.expectEqual(8, r.left);
            try testing.expectEqual(4, m.lines);
        }
    }
    {
        var m: *Model = try .init();
        defer m.deinit();
        try m.values.put(testing.allocator, 0x2828, 0x10_0031);
        try m.values.put(testing.allocator, 0x2829, 0x3450_1030);
        try m.values.put(testing.allocator, 0x282a, 0x2);
        var r: Report = .{};
        try testing.expectError(error.FaultReported, m.run(&r));
        try testing.expectEqual(1, m.dispatched);
        try testing.expectEqual(0x2_3450_1030_000, r.runs[0].fault_at);
    }
    var m: *Model = try .init();
    defer m.deinit();
    m.broken_memory = true;
    var r: Report = .{};
    try testing.expectError(error.MemoryWrong, m.run(&r));
    try testing.expectEqual(0x7_0000, r.first);
    try testing.expectEqual(0, m.dispatched);
}

test "programs that are not these two" {
    const a: Program = try .parse(first_object, "first");
    const b: Program = try .parse(second_object, "numbers");
    const long: [961]u32 = @splat(0xbf80_0000);
    var all: [9][2]Program = @splat(.{ a, b });
    all[0][0].code = &long;
    all[1][1].code = &long;
    all[2][0].given = 3;
    all[3][0].has_buffer = true;
    all[4][0].has_arguments = true;
    all[5][1].given = 7;
    all[6][1].has_buffer = false;
    all[7][1].has_arguments = false;
    all[8][1].arguments_len = 16;
    for (all) |programs| {
        var m: *Model = try .init();
        defer m.deinit();
        var r: Report = .{};
        try testing.expectError(error.ProgramUnusable, m.runThese(&r, programs));
        try testing.expectEqual(0, m.count);
    }
    // The other names are looked at to their end.
    var bytes: [first_object.len]u8 = undefined;
    @memcpy(&bytes, first_object);
    bytes[std.mem.indexOf(u8, first_object, "first.kd").? + 7] = 'x';
    try testing.expectError(error.NoSuchProgram, Program.parse(&bytes, "first"));
}

test "where the registers are" {
    var made: discovery.Made = .init(&discovery.navi24);
    var room: [64]discovery.Part = undefined;
    const n = try numbers(try discovery.parse(&made.bytes, &room));
    // By hand, from gc_10_3_0 and the card's list.
    for ([_]struct { Name, u32 }{ .{ .which, 0xc200 }, .{ .thread_index, 0x2378 }, .{ .thread_data, 0x2379 }, .{ .active, 0x24db }, .{ .fault, 0x2828 }, .{ .fault_low, 0x2829 }, .{ .fault_high, 0x282a } }) |x| try testing.expectEqual(x[1], n.get(x[0]));
}

// SPDX-License-Identifier: BSD-2-Clause AND MIT
//
// M19 step 2: the card's compute engine takes commands. It gets the settings that Linux gives it, and two
// queues, one after the other: one of the driver's, by the memory's own addresses, which has it write a
// register, a word, and that it is done; and one as programs have it, all of whose addresses go by the page
// tables of paging.zig. The card is told of new commands by its doorbells, a range of its own (BAR 2).
//
// The registers, their order, the queue's block and the packets follow Linux's amdgpu driver, v7.3
// (drivers/gpu/drm/amd: amdgpu/gfx_v10_0.c, nv.c, nvd.h, nbio_v2_3.c, amdgpu_doorbell.h and
// amdgpu_amdkfd_gfx_v10_3.c; amdkfd/kfd_mqd_manager_v10.c; include/v10_structs.h, and asic_reg: gc_10_1_0,
// which gfx_v10_0.c uses for this card too, gc_10_3_0 and nbio_2_3), which has this licence (MIT):
//
// Copyright 2018-2022 Advanced Micro Devices, Inc.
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
// Unlike there, no firmware on the card gives out the queues: both are written to its registers, as Linux
// does it where that is switched off. No interrupts. Has host tests.

const std = @import("std");
const card = @import("card.zig");
const discovery = @import("discovery.zig");
const paging = @import("paging.zig");
const state = @import("state.zig");

const mib = 1 << 20;
const page_len = 4096;

const Name = enum {
    /// Bit 0: the card listens to BAR 2.
    listen,
    /// As in psp.zig.
    flush,
    invalidate,
    /// Of which queue and which space the registers are that there is one of for each.
    select,
    /// How long a register is waited for.
    patience,
    /// What the engine and its parts are doing.
    status,
    status2,
    cp_status,
    engine_status,
    stalled,
    fetcher_status,
    /// Bits 30 and 28: its two halves are halted.
    engine,
    /// How programs see memory, for each space.
    memory_config,
    memory_bases,
    /// What each space has of the memory that all programs share: nothing.
    shared_base,
    shared_size,
    shared_waves,
    shared_order,
    /// Which queues are the driver's.
    schedulers,
    /// Bit 31: the engine looks at all queues' positions in memory from time to time; and to look once, at those of these.
    polling,
    poll_once,
    /// Which doorbells are the engine's, in bytes, and bit 1: it listens to them.
    bells_first,
    bells_last,
    bells,
    /// A queue's registers, of which this is the first, are in the order of its block in memory.
    queue,
    queue_active,
    queue_control,
    queue_bell,
    queue_poll_low,
    queue_poll_high,
    queue_read,
    queue_leave,
    queue_done_read,
    queue_written_low,
    queue_written_high,
    /// For anybody.
    scratch,
    fault,
};

fn gc(base: u8, number: u32) state.Register {
    return .{ .part = discovery.gc, .base = base, .number = number };
}

const registers = std.EnumArray(Name, state.Register).init(.{
    .listen = .{ .part = 108, .base = 2, .number = 0xc0 },
    .flush = .{ .part = 108, .base = 2, .number = 0xf7 },
    .invalidate = .{ .part = 41, .base = 0, .number = 0xd1 },
    .select = gc(0, 0xdc2),
    .patience = gc(0, 0xda0),
    .status = gc(0, 0xda4),
    .status2 = gc(0, 0xda2),
    .cp_status = gc(0, 0xf40),
    .engine_status = gc(0, 0xe24),
    .stalled = gc(0, 0xe26),
    .fetcher_status = gc(0, 0xe27),
    .engine = gc(0, 0xf55),
    .memory_config = gc(0, 0x10ad),
    .memory_bases = gc(0, 0x10aa),
    .shared_base = gc(0, 0x20a0 + 2 * space),
    .shared_size = gc(0, 0x20a1 + 2 * space),
    .shared_waves = gc(0, 0x20c0 + space),
    .shared_order = gc(0, 0x20d0 + space),
    .schedulers = gc(1, 0x4ca1),
    .polling = gc(0, 0x1e23),
    .poll_once = gc(0, 0x1e24),
    .bells_first = gc(0, 0x1dfc),
    .bells_last = gc(0, 0x1dfd),
    .bells = gc(0, 0x1e58),
    .queue = gc(0, 0x1fa9),
    .queue_active = gc(0, 0x1fab),
    .queue_control = gc(0, 0x1fba),
    .queue_bell = gc(0, 0x1fb8),
    .queue_poll_low = gc(0, 0x1fb6),
    .queue_poll_high = gc(0, 0x1fb7),
    .queue_read = gc(0, 0x1fb3),
    .queue_leave = gc(0, 0x1fc1),
    .queue_done_read = gc(0, 0x1fd1),
    .queue_written_low = gc(0, 0x1fdf),
    .queue_written_high = gc(0, 0x1fe0),
    .scratch = gc(1, 0x2040),
    .fault = gc(0, 0x15c8),
});

/// Linux's list of settings for this kind of card (golden_settings_gc_10_3_5): the bits that are set, and to what.
const Setting = struct { base: u8, number: u32, mask: u32, value: u32 };
const settings = [_]Setting{
    .{ .base = 1, .number = 0x507c, .mask = 0x7800_0000, .value = 0x7800_0100 }, // CGTT_SPI_CS_CLK_CTRL
    .{ .base = 1, .number = 0x507a, .mask = 0xb000_0ff0, .value = 0x3000_0100 }, // CGTT_SPI_RA0_CLK_CTRL
    .{ .base = 1, .number = 0x507b, .mask = 0xff00_0000, .value = 0x7e00_0100 }, // CGTT_SPI_RA1_CLK_CTRL
    .{ .base = 0, .number = 0x1f53, .mask = 0x0007_ffff, .value = 0x0000_c000 }, // CPF_GCR_CNTL
    .{ .base = 0, .number = 0x13ae, .mask = 0xffff_ffff, .value = 0x0000_0280 }, // DB_DEBUG3
    .{ .base = 0, .number = 0x13af, .mask = 0xffff_ffff, .value = 0x0080_0000 }, // DB_DEBUG4
    .{ .base = 0, .number = 0x1580, .mask = 0x1ff1_ffff, .value = 0x0000_0500 }, // GCR_GENERAL_CNTL
    .{ .base = 1, .number = 0x2e21, .mask = 0xffff_ffff, .value = 0xffff_ffcf }, // GL2A_ADDR_MATCH_MASK
    .{ .base = 1, .number = 0x2e03, .mask = 0xffff_ffff, .value = 0xffff_ffcf }, // GL2C_ADDR_MATCH_MASK
    .{ .base = 1, .number = 0x2e08, .mask = 0xff8f_ff0f, .value = 0x580f_1008 }, // GL2C_CM_CTRL1
    .{ .base = 1, .number = 0x2e0c, .mask = 0xf7ff_ffff, .value = 0x00f8_0988 }, // GL2C_CTRL3
    .{ .base = 0, .number = 0x10a2, .mask = 0x0000_01ff, .value = 0x0000_0020 }, // LDS_CONFIG
    .{ .base = 0, .number = 0x1025, .mask = 0xf17f_ffff, .value = 0x0120_0007 }, // PA_CL_ENHANCE
    .{ .base = 0, .number = 0x10a0, .mask = 0xe07d_f47f, .value = 0x0018_0070 }, // SQ_CONFIG
} ++ counters ++ [_]Setting{
    .{ .base = 0, .number = 0x12e2, .mask = 0xfff7_ffff, .value = 0x0103_0000 }, // TA_CNTL_AUX
    .{ .base = 0, .number = 0x1588, .mask = 0xffbf_ffff, .value = 0x00a0_0000 }, // UTCL1_CTRL
};

/// SQ_PERFCOUNTER0_SELECT to 15, in Linux's order.
const counters = counters: {
    var all: [16]Setting = undefined;
    for (&all, [_]u32{ 0, 1, 10, 11, 12, 13, 14, 15, 2, 3, 4, 5, 6, 7, 8, 9 }) |*s, i| s.* = .{ .base = 1, .number = 0x39c0 + i, .mask = 0xf0f0_01ff, .value = 0 };
    break :counters all;
};

pub const Numbers = struct {
    names: std.EnumArray(Name, u32),
    settings: [settings.len]u32,
};

pub fn numbers(parts: []const discovery.Part) state.Error!Numbers {
    var n: Numbers = .{ .names = .initUndefined(), .settings = undefined };
    for (std.enums.values(Name)) |name| n.names.set(name, try state.numberOf(parts, registers.get(name)));
    for (&n.settings, settings) |*x, s| x.* = try state.numberOf(parts, gc(s.base, s.number));
    return n;
}

pub const Error = error{
    MemoryWrong,
    /// The driver's queue did not do the first thing it was told: to write a register.
    QueueSilent,
    /// It did, but wrote no word, or didn't say that it was done.
    WordMissing,
    EndMissing,
    /// The same of the programs' queue.
    ProgramQueueSilent,
    ProgramWordMissing,
    /// Something else was written.
    MemoryChanged,
    /// The card reported an address that it could not use.
    FaultReported,
    /// A queue did not end when it was told to.
    QueueStays,
};

/// By what the engine found out that there are new commands.
pub const Way = enum { doorbell, look, register };

pub const QueueReport = struct {
    loaded: bool = false,
    /// What it holds of what it was given: the doorbell's register, how it is, and if it is on.
    bell: u32 = 0,
    control: u32 = 0,
    active: u32 = 0,
    way: ?Way = null,
    /// After how many milliseconds each thing it was told was there.
    done: [3]?u32 = @splat(null),
    /// In words: how far it has read by its register and by what it says in memory, and how far it is written.
    read: u32 = 0,
    said: u32 = 0,
    written: u32 = 0,
    /// How long it took to end.
    ended: ?u32 = null,
};

pub const Report = struct {
    stage: []const u8 = "nothing",
    queues: [2]QueueReport = @splat(.{}),
    engine_status: u32 = 0,
    stalled: u32 = 0,
    fetcher_status: u32 = 0,
    fault: u32 = 0,
    /// Words compared, how many were wrong, and where the first one is.
    compared: usize = 0,
    wrong: usize = 0,
    first: usize = 0,
    /// All of this is well, whatever became of those who used the programs' queue.
    done: bool = false,
};

/// What it needs of the card's memory, from a multiple of 1 MiB on.
pub const area_len = mib;

const space = 1;

const ring_len = 0x4000;
const ring_pages = ring_len / page_len;
const block_words = 512;

/// Where things are in the area: for each queue its ring, its block, room for what is done, and a page of positions.
const Places = struct {
    ring: usize,
    block: usize,
    ends: usize,
    positions: usize,
};
/// In the page of positions, each in a line of its own.
const read_at = 0;
const written_at = 0x40;
const word_at = 0x80;
const end_at = 0xc0;
/// The programs' page; and from here on, nothing is to change but one word in it for each time.
const data_at = 0x1_0000;
const target_page = data_at + 5 * page_len;
const target_at = [_]usize{ 0x124, 0xffc };

const target_va = 0x1234_5000_8000;

const Queue = struct {
    number: u3,
    space: u4,
    /// In words, from the start of BAR 2. Each has two.
    bell: u32,
    places: Places,
    /// As the engine sees them; the block has the memory's own address.
    ring: u64,
    block: u64,
    ends: u64,
    positions: u64,
    /// Linux lets only its own queues write to all registers.
    ours: bool,

    /// Where word `i` of the ring is in the area. The programs' queue has its pages in the opposite order.
    fn wordAt(q: Queue, i: usize) usize {
        const page = i / (page_len / 4);
        return q.places.ring + page_len * (if (q.ours) page else ring_pages - 1 - page) + 4 * (i % (page_len / 4));
    }

    fn describe(q: Queue) [block_words]u32 {
        var b: [block_words]u32 = @splat(0);
        b[0] = 0xc031_0800;
        b[11] = 1;
        // All units of all parts.
        for ([_]usize{ 23, 24, 26, 27 }) |i| b[i] = 0xffff_ffff;
        b[128] = @truncate(q.block);
        b[129] = @intCast(q.block >> 32);
        b[131] = q.space;
        // Bring its settings along, and how many.
        b[132] = 1 | 0x53 << 8;
        // It has to let others on after a while.
        b[135] = 1 | 1 << 4 | 1 << 8;
        b[136] = @truncate(q.ring >> 8);
        b[137] = @intCast(q.ring >> 40);
        b[139] = @truncate(q.positions + read_at);
        b[140] = @intCast(q.positions + read_at >> 32);
        b[141] = @truncate(q.positions + written_at);
        b[142] = @intCast(q.positions + written_at >> 32);
        b[143] = q.bell << 2;
        // The size, as a power of two of words, less one; it says how far it has read after 64 words; programs in any order.
        b[145] = @as(u32, std.math.log2_int(u32, ring_len / 4) - 1) | 5 << 8 | 1 << 28;
        if (q.ours) b[145] |= 1 << 30 | 1 << 31;
        b[149] = 3 << 20;
        b[160] = 1 << 14;
        b[162] = 1 << 8;
        b[165] = @truncate(q.ends >> 8);
        b[166] = @intCast(q.ends >> 40);
        // A page, as a power of two of words, less one.
        b[167] = std.math.log2_int(u32, page_len / 4) - 1;
        return b;
    }
};

const Packet = struct {
    fn head(op: u32, count: u32) u32 {
        return 3 << 30 | count - 1 << 16 | op << 8;
    }
    /// One word of nothing.
    const nop = 0xffff_1000;
    const write = head(0x37, 4);
    /// To memory, and wait until it is there.
    const to_memory = 5 << 8 | 1 << 20;
    const end = head(0x49, 7);
    /// What the engines wrote goes to the memory first (Linux's bits for that), and the end past the caches.
    const end_how = 0x14 | 5 << 8 | 1 << 12 | 1 << 13 | 1 << 21 | 1 << 22 | 3 << 25;
    const end_word = 1 << 29;
    const register = head(0x79, 2);
    const registers_from = 0xc000;
};

/// The engine looks at so many words at a time.
const chunk = 256;

const before = 0xcafe_dead;
const the_word = 0xdead_beef;

fn pattern(at: usize) u32 {
    return @truncate((at / 4 + 1) *% 0xa076_1d64_78bd_642f >> 20);
}

fn wordFor(i: usize) u32 {
    return the_word - @as(u32, @intCast(i));
}

/// For nobody else to use the queue.
pub const Nothing = struct {
    pub fn run(_: Nothing, _: anytype) !void {}
};

/// `Space` has `map` and `forget`, for the space whose tables are on. `Then` has `run`, which gets the programs' queue
/// as a `Session` when that is known to work.
pub fn Compute(comptime Io: type, comptime Space: type, comptime Then: type) type {
    return struct {
        io: Io,
        n: *const Numbers,
        tables: Space,
        /// Where the card's memory starts in its own addresses, and where the area is, from there.
        base: u64,
        at: u64,
        r: *Report,
        area: [*]align(4096) volatile u8,
        then: Then,

        const Self = @This();

        /// The programs' queue, for others.
        pub const Session = struct {
            c: Self,
            q: Queue,
            r: *QueueReport,
            /// What it says when it is done with the next.
            next: *u32,

            /// Have it do this, and say after how many milliseconds all was done; null: not in time.
            pub fn do(x: Session, packets: []const u32) !?u32 {
                var all: [chunk]u32 = undefined;
                const last = end(x.q, x.next.*);
                @memcpy(all[0..packets.len], packets);
                @memcpy(all[packets.len..][0..last.len], &last);
                defer x.next.* += 1;
                return x.c.have(x.q, x.r, all[0 .. packets.len + last.len], .{ .word = .{ x.q.places.positions + end_at, x.next.* } });
            }

            pub fn flush(x: Session) !void {
                try x.c.flush();
            }

            pub fn invalidate(x: Session) !void {
                try x.c.invalidate();
            }
        };

        fn get(s: Self, name: Name) u32 {
            return s.io.read(s.n.names.get(name));
        }

        fn set(s: Self, name: Name, v: u32) !void {
            try s.io.write(s.n.names.get(name), v);
        }

        fn change(s: Self, name: Name, mask: u32, v: u32) !void {
            try s.set(name, (s.get(name) & ~mask) | v);
        }

        fn begin(s: Self, stage: []const u8) void {
            s.r.stage = stage;
            s.io.say("{s}\n", .{stage});
        }

        fn words(s: Self) [*]volatile u32 {
            return @ptrCast(s.area);
        }

        fn flush(s: Self) !void {
            try s.set(.flush, 0);
            _ = s.io.read(card.register.memory_size);
        }

        fn invalidate(s: Self) !void {
            try s.set(.invalidate, 1);
            _ = s.get(.invalidate);
        }

        fn show(s: Self) void {
            const names = [_]Name{ .listen, .engine, .schedulers, .polling, .bells, .bells_first, .bells_last, .status, .status2, .cp_status, .engine_status, .stalled, .fetcher_status, .fault };
            for ([_][]const Name{ names[0..5], names[5..10], names[10..] }) |line| {
                for (line) |name| s.io.say(" {s} {x:0>8}", .{ @tagName(name), s.get(name) });
                s.io.say("\n", .{});
            }
        }

        fn queues(s: Self) [2]Queue {
            const start = s.base + s.at;
            const a: Places = .{ .ring = 0, .block = 0x4000, .ends = 0x5000, .positions = 0x6000 };
            const b: Places = .{ .ring = 0x8000, .block = 0xc000, .ends = 0xd000, .positions = 0xe000 };
            return .{
                .{ .number = 0, .space = 0, .bell = 3 << 1, .places = a, .ring = start + a.ring, .block = start + a.block, .ends = start + a.ends, .positions = start + a.positions, .ours = true },
                .{ .number = 1, .space = space, .bell = 4 << 1, .places = b, .ring = target_va + 1 * page_len, .block = start + b.block, .ends = target_va + 6 * page_len, .positions = target_va + 7 * page_len, .ours = false },
            };
        }

        fn mapAll(s: Self, q: Queue) !void {
            const Entry = paging.Entry;
            const usual = Entry.readable | Entry.writable | Entry.executable;
            // What both sides look at is not to stay in the card's caches.
            for (0..ring_pages) |i| try s.tables.map(q.ring + page_len * i, s.at + q.wordAt(i * page_len / 4), usual | Entry.uncached);
            try s.tables.map(q.ends, s.at + q.places.ends, usual | Entry.uncached);
            try s.tables.map(q.positions, s.at + q.places.positions, usual | Entry.uncached);
            try s.tables.map(target_va, s.at + target_page, usual);
            try s.flush();
            try s.tables.forget();
        }

        /// Everything of a queue's registers is done with it chosen, and nothing is chosen afterwards.
        fn choose(s: Self, q: Queue) !void {
            try s.set(.select, 1 << 2 | @as(u32, q.number) << 8);
        }

        fn chooseNone(s: Self) !void {
            try s.set(.select, 0);
        }

        /// In the order that Linux has.
        fn setUp(s: Self) !void {
            try s.change(.listen, 0, 1);
            for (settings, s.n.settings) |g, register| {
                const old = if (g.mask == 0xffff_ffff) 0 else s.io.read(register) & ~g.mask;
                try s.io.write(register, old | (g.value & g.mask));
            }
            try s.change(.patience, 0xff, 0xff);
            for ([_]u32{ 0, space }) |i| {
                try s.set(.select, i << 4);
                // Addresses of 64 bits, at any byte; three lines of a program ahead.
                try s.set(.memory_config, 3 << 2 | 3 << 14);
                // Where programs see their own memory, and their group's.
                if (i != 0) try s.set(.memory_bases, 0x2000 << 16 | 0x1000);
            }
            try s.chooseNone();
            for ([_]Name{ .shared_base, .shared_size, .shared_waves, .shared_order }) |name| try s.set(name, 0);
            try s.set(.engine, 0);
            s.io.wait();
            try s.change(.polling, 1 << 31, 0);
            try s.set(.bells_first, 0);
            // The last that Linux has for it.
            try s.set(.bells_last, 0x8a * 2 << 2);
            try s.change(.bells, 0, 1 << 1);
        }

        fn load(s: Self, q: Queue, r: *QueueReport) !void {
            const b = q.describe();
            for (b, 0..) |w, i| s.words()[q.places.block / 4 + i] = w;
            try s.flush();
            if (q.ours) try s.change(.schedulers, 0xff00, (1 << 5 | @as(u32, q.number) | 0x80) << 8);
            {
                try s.choose(q);
                errdefer s.chooseNone() catch {};
                const first = s.n.names.get(.queue);
                for (first..s.n.names.get(.queue_written_high) + 1) |x| try s.io.write(@intCast(x), b[128 + x - first]);
                try s.set(.queue_bell, b[143] | 1 << 30);
                try s.set(.queue_written_low, 0);
                try s.set(.queue_written_high, 0);
                try s.set(.queue_poll_low, b[141]);
                try s.set(.queue_poll_high, b[142]);
                try s.set(.poll_once, @as(u32, 1) << q.number);
                try s.set(.queue_done_read, 1 << 31);
                try s.set(.queue_active, 1);
                r.loaded = true;
                r.bell = s.get(.queue_bell);
                r.control = s.get(.queue_control);
                r.active = s.get(.queue_active);
                try s.chooseNone();
            }
            s.io.say("  its bell {x:0>8}, control {x:0>8}, active {x}\n", .{ r.bell, r.control, r.active });
        }

        const What = union(enum) {
            /// This word at this place in the area.
            word: struct { usize, u32 },
            scratch,
        };

        fn there(s: Self, what: What) !bool {
            switch (what) {
                .scratch => return s.get(.scratch) == the_word,
                .word => |w| {
                    try s.invalidate();
                    return s.words()[w[0] / 4] == w[1];
                },
            }
        }

        fn tell(s: Self, q: Queue, way: Way, written: u32) !void {
            switch (way) {
                .doorbell => return s.io.ring(q.bell, written),
                .look => try s.set(.poll_once, @as(u32, 1) << q.number),
                .register => {
                    try s.choose(q);
                    errdefer s.chooseNone() catch {};
                    try s.set(.queue_written_low, written);
                    try s.set(.queue_written_high, 0);
                    try s.chooseNone();
                },
            }
        }

        /// Packets into the ring, and nothing behind them up to a multiple of `chunk`. Then until `what` is there; null: not in time.
        fn have(s: Self, q: Queue, r: *QueueReport, packets: []const u32, what: What) !?u32 {
            const count = std.mem.alignForward(usize, packets.len, chunk);
            std.debug.assert(4 * (r.written + count) <= ring_len);
            for (0..count) |i| s.words()[q.wordAt(r.written + i) / 4] = if (i < packets.len) packets[i] else Packet.nop;
            r.written += @intCast(count);
            s.words()[(q.places.positions + written_at) / 4] = r.written;
            s.words()[(q.places.positions + written_at) / 4 + 1] = 0;
            try s.flush();
            for (std.enums.values(Way)) |way| {
                // What has worked is not asked again.
                if (r.way) |known| if (known != way) continue;
                try s.tell(q, way, r.written);
                var ms: u32 = 0;
                while (ms <= 1000) : (ms += 1) {
                    if (try s.there(what)) {
                        r.way = way;
                        return ms;
                    }
                    s.io.wait();
                }
                try s.look(q, r);
                s.io.say("  nothing by the {s}: its bell {x:0>8}, active {x}, read {d} of {d}; status {x:0>8} {x:0>8} {x:0>8}, fault {x:0>8}\n", .{ @tagName(way), r.bell, r.active, r.read, r.written, s.get(.engine_status), s.get(.stalled), s.get(.fetcher_status), s.get(.fault) });
            }
            return null;
        }

        /// What the queue says of itself.
        fn look(s: Self, q: Queue, r: *QueueReport) !void {
            {
                try s.choose(q);
                errdefer s.chooseNone() catch {};
                r.bell = s.get(.queue_bell);
                r.active = s.get(.queue_active);
                r.read = s.get(.queue_read);
                try s.chooseNone();
            }
            try s.invalidate();
            r.said = s.words()[(q.places.positions + read_at) / 4];
        }

        fn write(to: u64, v: u32) [5]u32 {
            return .{ Packet.write, Packet.to_memory, @truncate(to), @intCast(to >> 32), v };
        }

        fn end(q: Queue, v: u32) [8]u32 {
            const to = q.positions + end_at;
            return .{ Packet.end, Packet.end_how, Packet.end_word, @truncate(to), @intCast(to >> 32), v, 0, 0 };
        }

        fn ours(s: Self, q: Queue, r: *QueueReport) !void {
            s.begin("giving the compute engine a queue of the driver's");
            try s.load(q, r);
            s.begin("having it write a register");
            try s.set(.scratch, before);
            r.done[0] = try s.have(q, r, &.{ Packet.register, s.n.names.get(.scratch) - Packet.registers_from, the_word }, .scratch);
            try s.told(r, 0, error.QueueSilent);
            s.begin("a word");
            r.done[1] = try s.have(q, r, &write(q.positions + word_at, the_word), .{ .word = .{ q.places.positions + word_at, the_word } });
            try s.told(r, 1, error.WordMissing);
            s.begin("and that it is done");
            r.done[2] = try s.have(q, r, &end(q, 1), .{ .word = .{ q.places.positions + end_at, 1 } });
            try s.told(r, 2, error.EndMissing);
        }

        fn told(s: Self, r: *QueueReport, i: usize, e: Error) !void {
            s.io.say("  after {d} ms, by the {s}\n", .{ r.done[i] orelse return e, @tagName(r.way.?) });
        }

        fn programs(s: Self, q: Queue, r: *QueueReport) !void {
            s.begin("giving it a queue as programs have it, by the page tables");
            try s.mapAll(q);
            try s.load(q, r);
            s.begin("having that write a word, and that it is done; twice");
            for (target_at, 0..) |at, i| {
                const n: u32 = @intCast(i + 1);
                r.done[i] = try s.have(q, r, &(write(target_va + at, wordFor(i)) ++ end(q, n)), .{ .word = .{ q.places.positions + end_at, n } });
                try s.told(r, i, error.ProgramQueueSilent);
                // Not waited for: it has to be there before the end is.
                if (s.words()[(target_page + at) / 4] != wordFor(i)) return error.ProgramWordMissing;
            }
        }

        fn compare(s: Self, done: usize) !void {
            try s.invalidate();
            s.r.compared = 0;
            s.r.wrong = 0;
            for (data_at / 4..area_len / 4) |i| {
                var want = pattern(4 * i);
                for (target_at[0..done], 0..) |at, j| if (target_page + at == 4 * i) {
                    want = wordFor(j);
                };
                s.r.compared += 1;
                if (s.words()[i] == want) continue;
                if (s.r.wrong == 0) s.r.first = 4 * i;
                s.r.wrong += 1;
            }
        }

        /// No more commands from it, when those it has are done; or if they don't end, without them.
        fn leave(s: Self, q: Queue, r: *QueueReport, stuck: bool) !void {
            if (!r.loaded) return;
            try s.look(q, r);
            if (q.ours) try s.change(.schedulers, 0xff00, 0);
            try s.choose(q);
            errdefer s.chooseNone() catch {};
            // Linux's word for that; its threads end too.
            try s.set(.queue_leave, if (stuck) 2 else 1);
            for (0..1000) |ms| {
                if (s.get(.queue_active) & 1 == 0) {
                    r.ended = @intCast(ms);
                    break;
                }
                s.io.wait();
            }
            try s.chooseNone();
        }

        /// The space has to be on, and is on afterwards.
        pub fn run(s: Self) !void {
            s.begin("trying the memory for the compute engine");
            for (0..data_at / 4) |i| s.words()[i] = 0;
            for (data_at / 4..area_len / 4) |i| s.words()[i] = pattern(4 * i);
            try s.flush();
            try s.compare(0);
            if (s.r.wrong != 0) return error.MemoryWrong;

            s.begin("setting the compute engine up; the picture may go");
            s.show();
            s.io.settle();
            try s.setUp();
            const q = s.queues();
            // One doesn't need the other, so both are tried.
            const first = s.ours(q[0], &s.r.queues[0]);
            if (first) |_| {} else |e| s.io.say("  not done: error.{s}\n", .{@errorName(e)});
            const second = s.programs(q[1], &s.r.queues[1]);
            if (second) |_| {} else |e| s.io.say("  not done: error.{s}\n", .{@errorName(e)});
            const stage = s.r.stage;

            s.r.engine_status = s.get(.engine_status);
            s.r.stalled = s.get(.stalled);
            s.r.fetcher_status = s.get(.fetcher_status);
            s.r.fault = s.get(.fault);
            if (std.meta.isError(first) or std.meta.isError(second)) s.show();
            var next: u32 = target_at.len + 1;
            const third = if (std.meta.isError(second) or s.r.fault != 0) {} else s.then.run(Session{ .c = s, .q = q[1], .r = &s.r.queues[1], .next = &next });
            if (third) |_| {} else |e| {
                s.io.say("  not done: error.{s}\n", .{@errorName(e)});
                s.show();
            }
            s.begin("ending the queues");
            for (q, &s.r.queues, [_]bool{ false, std.meta.isError(third) }) |x, *r, stuck| try s.leave(x, r, stuck);
            // As Linux leaves it: halted, and nobody listens.
            try s.set(.engine, 1 << 30 | 1 << 28);
            s.io.wait();
            try s.change(.listen, 1, 0);

            var done: usize = 0;
            for (s.r.queues[1].done) |x| done += @intFromBool(x != null);
            try s.compare(done);
            s.r.stage = stage;
            try first;
            try second;
            if (s.r.wrong != 0) return error.MemoryChanged;
            if (s.r.fault != 0) return error.FaultReported;
            if (s.r.queues[0].ended == null) return error.QueueStays;
            // Not its own fault, if there are threads that don't end.
            if (s.r.queues[1].ended == null and !std.meta.isError(third)) return error.QueueStays;
            s.r.stage = "all done";
            s.r.done = true;
            try third;
        }
    };
}

// ---- Host tests ----

const testing = std.testing;

/// The card, by numbers written here by hand, not by those above.
const Model = struct {
    const base = 0x80_0000_0000;
    const place = 0x50_0000;
    const select = 0x2022;
    const first = 0x3209;
    const last = 0x3240;

    near: []align(4096) u8,
    far: []align(4096) u8,
    n: Numbers,
    values: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    /// The registers of each queue.
    queues: [2][56]u32 = @splat(@splat(0x5a5a_5a5a)),
    trace: std.ArrayList([2]u32) = .empty,
    rung: std.ArrayList([2]u32) = .empty,
    /// Pages as mapped, and as the card knows them.
    pages: [32][3]u64 = undefined,
    count: usize = 0,
    known: usize = 0,
    settled: u32 = 0,
    delay: u32 = 0,
    next: ?usize = null,
    leaving: ?usize = null,
    failure: ?[]const u8 = null,

    // Faults to be put in.
    /// It does not find out in this many ways.
    deaf: u32 = 0,
    /// This queue does nothing.
    dead: ?usize = null,
    /// The packets, counted from 0, from which on nothing is done.
    stuck: ?u32 = null,
    packets: u32 = 0,
    /// A word that is not written, or somewhere else.
    loses: ?u32 = null,
    broken: ?usize = null,
    broken_memory: bool = false,
    stays: bool = false,
    stays_second: bool = false,
    /// The programs' queue is to end without waiting for its threads.
    hard: bool = false,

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
        // Bits that are to be kept, or to go.
        for ([_][2]u32{ .{ 0x2000, 0xffff_ff00 }, .{ 0xeca1, 0xaabb_ccdd }, .{ 0x3083, 0x8000_0012 }, .{ 0x30b8, 0x1 }, .{ 0x21b5, 0x5000_0000 } }) |v| try m.values.put(testing.allocator, v[0], v[1]);
        // The opposite of what they get, so that it shows which bits are set.
        for (m.n.settings, settings) |x, s| try m.values.put(testing.allocator, x, ~s.value);
        return m;
    }

    fn deinit(m: *Model) void {
        testing.allocator.free(m.near);
        testing.allocator.free(m.far);
        m.values.deinit(testing.allocator);
        m.trace.deinit(testing.allocator);
        m.rung.deinit(testing.allocator);
        testing.allocator.destroy(m);
    }

    fn wrong(m: *Model, what: []const u8) void {
        if (m.failure == null) m.failure = what;
    }

    fn value(m: *Model, register: u32) u32 {
        return m.values.get(register) orelse 0;
    }

    /// The queue that is chosen, if one is.
    fn chosen(m: *Model) ?usize {
        return switch (m.value(select)) {
            0x004 => 0,
            0x104 => 1,
            else => null,
        };
    }

    pub fn read(m: *Model, register: u32) u32 {
        if (first <= register and register <= last) {
            const q = m.chosen() orelse {
                m.wrong("a queue's register, and none is chosen");
                return 0;
            };
            return m.queues[q][register - first];
        }
        return m.value(register);
    }

    pub fn write(m: *Model, register: u32, v: u32) !void {
        try m.trace.append(testing.allocator, .{ register, v });
        if (first <= register and register <= last) {
            const q = m.chosen() orelse return m.wrong("a queue's register, and none is chosen");
            const all = &m.queues[q];
            const was_on = all[2] == 1;
            all[register - first] = v;
            if (register == first + 2 and v == 1) try m.starts(q);
            // Read too far by itself, or told so.
            if (was_on and register == last and m.deaf <= 2) m.wakes(q);
            if (register == first + 0x18 and v != 0) {
                if (v != @as(u32, if (m.hard and q == 1) 2 else 1)) m.wrong("how it is to end");
                m.leaving = q;
                m.delay = 2;
            }
            return;
        }
        if (register == 0x230d or register == 0x230a) {
            const s = m.value(select);
            if (s & ~@as(u32, 0xf0) != 0) m.wrong("a space's register, and a queue is chosen");
            if (register == 0x230a and s == 0) m.wrong("a register that the first space does not have");
        } else if (register != select and register != 0x3084 and m.value(select) != 0) m.wrong("something is still chosen");
        try m.values.put(testing.allocator, register, v);
        if (register == m.n.names.get(.flush)) {
            @memcpy(m.far, m.near);
            if (m.broken_memory) m.far[0x2_0000] ^= 1;
        } else if (register == m.n.names.get(.invalidate)) {
            try m.values.put(testing.allocator, register, 0);
            @memcpy(m.near, m.far);
        } else if (register == 0x3084) {
            for (0..2) |q| if (v == @as(u32, 1) << @intCast(q) and m.queues[q][2] == 1 and m.deaf <= 1) {
                const at = m.reach(q, @as(u64, m.queues[q][14]) << 32 | m.queues[q][13]) orelse return;
                m.queues[q][54] = m.word(at);
                m.wakes(q);
            };
        }
    }

    pub fn ring(m: *Model, bell: u32, v: u64) !void {
        try m.rung.append(testing.allocator, .{ bell, @intCast(v) });
        if (m.value(select) != 0) m.wrong("a bell rung while something is chosen");
        if (m.deaf != 0) return;
        if (m.value(m.n.names.get(.listen)) & 1 == 0 or m.value(0x30b8) & 2 == 0) return m.wrong("nobody listens");
        if (bell * 4 < m.value(0x305c) or m.value(0x305d) < bell * 4) return m.wrong("a bell that is not the engine's");
        for (&m.queues, 0..) |*q, i| if (q[2] == 1 and q[15] == bell * 4 | 0x4000_0000) {
            q[54] = @intCast(v);
            q[55] = 0;
            return m.wakes(i);
        };
        m.wrong("a bell that is nobody's");
    }

    fn wakes(m: *Model, q: usize) void {
        m.next = q;
        m.delay = 3;
    }

    /// A queue is switched on: all that it holds is what its block says, and as Linux wants it.
    fn starts(m: *Model, q: usize) !void {
        const r = &m.queues[q];
        if (m.value(0x21b5) != 0) m.wrong("the engine is halted");
        if (m.value(0x3083) & 0x8000_0000 != 0) m.wrong("it looks by itself");
        const block = (@as(u64, r[1]) << 32 | r[0]) -% (base + place);
        if (area_len <= block) return m.wrong("where the block is");
        if (m.word(@intCast(block)) != 0xc031_0800) m.wrong("the block's head");
        for (r, 0..) |v, i| {
            const w = m.word(@intCast(block + 512 + 4 * i));
            const want = switch (i) {
                2 => 1,
                15 => w | 0x4000_0000,
                40 => 0x8000_0000,
                else => w,
            };
            if (v != want) m.wrong("the block and the registers differ");
        }
        // The driver's is to be known as that.
        const known_as = m.value(0xeca1) >> 8 & 0xff;
        if (known_as != 0xa0) m.wrong("whose queue it is");
    }

    fn word(m: *Model, at: usize) u32 {
        return std.mem.readInt(u32, m.far[at..][0..4], .little);
    }

    fn reach(m: *Model, q: usize, address: u64) ?usize {
        if (m.queues[q][3] == 0) {
            const at = address -% (base + place);
            if (at < area_len) return @intCast(at);
        } else for (m.pages[0..m.known]) |p| if (p[0] == address & ~@as(u64, 0xfff)) return @intCast(p[1] - place + (address & 0xfff));
        m.wrong("an address that is nowhere");
        return null;
    }

    fn put(m: *Model, q: usize, low: u32, high: u32, v: u32) void {
        if (low % 4 != 0) m.wrong("not at a word");
        const at = m.reach(q, @as(u64, high) << 32 | low) orelse return;
        std.mem.writeInt(u32, m.far[at..][0..4], v, .little);
    }

    fn go(m: *Model, q: usize) void {
        const r = &m.queues[q];
        if (m.dead == q) return;
        const len = @as(u32, 2) << @intCast(r[17] & 0x3f);
        const start = (@as(u64, r[9]) << 32 | r[8]) << 8;
        if (r[54] % 256 != 0) m.wrong("not a whole line");
        while (r[10] != r[54]) {
            var w: [8]u32 = @splat(0);
            for (&w, 0..) |*x, i| x.* = m.word(m.reach(q, start + 4 * ((r[10] + i) % len)) orelse return);
            if (w[0] == 0xffff_1000) {
                r[10] += 1;
                continue;
            }
            if (m.stuck) |s| if (s <= m.packets) return;
            m.packets += 1;
            switch (w[0]) {
                0xc001_7900 => {
                    if (r[17] >> 30 != 3) return m.wrong("a register, from a program");
                    if (w[1] != 0x40) return m.wrong("which register");
                    m.values.put(testing.allocator, 0xc040, w[2]) catch unreachable;
                    r[10] += 3;
                },
                0xc003_3700 => {
                    if (w[1] != 0x10_0500) return m.wrong("how it is written");
                    if (m.loses != m.packets - 1) m.put(q, w[2], w[3], w[4]);
                    if (m.broken) |at| if (m.packets == 4) {
                        m.far[at] ^= 1;
                    };
                    r[10] += 5;
                },
                0xc006_4900 => {
                    if (w[1] != 0x0660_3514 or w[2] != 0x2000_0000 or w[6] != 0 or w[7] != 0) return m.wrong("how it ends");
                    // Without these it would never be said.
                    if (r[40] != 0x8000_0000 or r[39] != 9) return m.wrong("the ends have no place");
                    _ = m.reach(q, (@as(u64, r[38]) << 32 | r[37]) << 8) orelse return;
                    m.put(q, w[3], w[4], w[5]);
                    r[10] += 8;
                },
                else => return m.wrong("a packet not known"),
            }
        }
        m.put(q, r[11], r[12], r[10]);
    }

    pub fn wait(m: *Model) void {
        if (m.delay == 0) return;
        m.delay -= 1;
        if (m.delay != 0) return;
        if (m.next) |q| m.go(q);
        m.next = null;
        if (m.leaving) |q| if (!m.stays and !(m.stays_second and q == 1)) {
            m.queues[q][2] = 0;
        };
        m.leaving = null;
    }

    pub fn map(m: *Model, va: u64, to: u64, flags: u64) !void {
        m.pages[m.count] = .{ va, to, flags };
        m.count += 1;
    }

    pub fn forget(m: *Model) !void {
        m.known = m.count;
    }

    pub fn say(_: *Model, comptime fmt: []const u8, args: anytype) void {
        std.debug.assert(std.fmt.count(fmt, args) != 0);
    }

    pub fn settle(m: *Model) void {
        m.settled += 1;
    }

    fn run(m: *Model, r: *Report) !void {
        return m.runWith(r, Nothing{});
    }

    fn runWith(m: *Model, r: *Report, then: anytype) !void {
        const c: Compute(*Model, *Model, @TypeOf(then)) = .{ .io = m, .n = &m.n, .tables = m, .base = base, .at = place, .r = r, .area = m.near.ptr, .then = then };
        const result = c.run();
        if (m.failure) |f| {
            std.debug.print("the model: {s}\n", .{f});
            return error.TestUnexpectedResult;
        }
        // However it went.
        try testing.expectEqual(0, m.value(select));
        return result;
    }
};

/// All that is written, but for the memory being brought up to date: made from the headers named at the
/// top, by the names that Linux has there, and by hand, with 0x1260 and 0xa000 from the list of the card of `weak-agent`.
const all_written = [_][2]u32{
    // it listens; the settings; and the waiting
    .{ 0xde0, 0x1 },          .{ 0xf07c, 0xffff_feff }, .{ 0xf07a, 0x7fff_f10f }, .{ 0xf07b, 0x7eff_feff }, .{ 0x31b3, 0xfff8_c000 },
    .{ 0x260e, 0x280 },       .{ 0x260f, 0x80_0000 },   .{ 0x27e0, 0xe00e_0500 }, .{ 0xce21, 0xffff_ffcf }, .{ 0xce03, 0xffff_ffcf },
    .{ 0xce08, 0x587f_10f8 }, .{ 0xce0c, 0x8f8_0988 },  .{ 0x2302, 0xffff_fe20 }, .{ 0x2285, 0xfa0_0007 },  .{ 0x2300, 0x1f9a_0bf0 },
    .{ 0xd9c0, 0xf0f_fe00 },  .{ 0xd9c1, 0xf0f_fe00 },  .{ 0xd9ca, 0xf0f_fe00 },  .{ 0xd9cb, 0xf0f_fe00 },  .{ 0xd9cc, 0xf0f_fe00 },
    .{ 0xd9cd, 0xf0f_fe00 },  .{ 0xd9ce, 0xf0f_fe00 },  .{ 0xd9cf, 0xf0f_fe00 },  .{ 0xd9c2, 0xf0f_fe00 },  .{ 0xd9c3, 0xf0f_fe00 },
    .{ 0xd9c4, 0xf0f_fe00 },  .{ 0xd9c5, 0xf0f_fe00 },  .{ 0xd9c6, 0xf0f_fe00 },  .{ 0xd9c7, 0xf0f_fe00 },  .{ 0xd9c8, 0xf0f_fe00 },
    .{ 0xd9c9, 0xf0f_fe00 },  .{ 0x2542, 0x10b_0000 },  .{ 0x27e8, 0xe0_0000 },   .{ 0x2000, 0xffff_ffff },
    // how programs see memory, in both spaces, and nothing of what all share
    .{ 0x2022, 0x0 },
    .{ 0x230d, 0xc00c },      .{ 0x2022, 0x10 },        .{ 0x230d, 0xc00c },      .{ 0x230a, 0x2000_1000 }, .{ 0x2022, 0x0 },
    .{ 0x3302, 0x0 },         .{ 0x3303, 0x0 },         .{ 0x3321, 0x0 },         .{ 0x3331, 0x0 },
    // the engine is on; no looking by itself; the bells
            .{ 0x21b5, 0x0 },
    .{ 0x3083, 0x12 },        .{ 0x305c, 0x0 },         .{ 0x305d, 0x450 },       .{ 0x30b8, 0x3 },
    // the driver's queue
            .{ 0xeca1, 0xaabb_a0dd },
    .{ 0x2022, 0x4 },         .{ 0x3209, 0x50_4000 },   .{ 0x320a, 0x80 },        .{ 0x320b, 0x0 },         .{ 0x320c, 0x0 },
    .{ 0x320d, 0x5301 },      .{ 0x320e, 0x0 },         .{ 0x320f, 0x0 },         .{ 0x3210, 0x111 },       .{ 0x3211, 0x8000_5000 },
    .{ 0x3212, 0x0 },         .{ 0x3213, 0x0 },         .{ 0x3214, 0x50_6000 },   .{ 0x3215, 0x80 },        .{ 0x3216, 0x50_6040 },
    .{ 0x3217, 0x80 },        .{ 0x3218, 0x18 },        .{ 0x3219, 0x0 },         .{ 0x321a, 0xd000_050b }, .{ 0x321b, 0x0 },
    .{ 0x321c, 0x0 },         .{ 0x321d, 0x0 },         .{ 0x321e, 0x30_0000 },   .{ 0x321f, 0x0 },         .{ 0x3220, 0x0 },
    .{ 0x3221, 0x0 },         .{ 0x3222, 0x0 },         .{ 0x3223, 0x0 },         .{ 0x3224, 0x0 },         .{ 0x3225, 0x0 },
    .{ 0x3226, 0x0 },         .{ 0x3227, 0x0 },         .{ 0x3228, 0x0 },         .{ 0x3229, 0x4000 },      .{ 0x322a, 0x0 },
    .{ 0x322b, 0x100 },       .{ 0x322c, 0x0 },         .{ 0x322d, 0x0 },         .{ 0x322e, 0x8000_5050 }, .{ 0x322f, 0x0 },
    .{ 0x3230, 0x9 },         .{ 0x3231, 0x0 },         .{ 0x3232, 0x0 },         .{ 0x3233, 0x0 },         .{ 0x3234, 0x0 },
    .{ 0x3235, 0x0 },         .{ 0x3236, 0x0 },         .{ 0x3237, 0x0 },         .{ 0x3238, 0x0 },         .{ 0x3239, 0x0 },
    .{ 0x323a, 0x0 },         .{ 0x323b, 0x0 },         .{ 0x323c, 0x0 },         .{ 0x323d, 0x0 },         .{ 0x323e, 0x0 },
    .{ 0x323f, 0x0 },         .{ 0x3240, 0x0 },         .{ 0x3218, 0x4000_0018 }, .{ 0x323f, 0x0 },         .{ 0x3240, 0x0 },
    .{ 0x3216, 0x50_6040 },   .{ 0x3217, 0x80 },        .{ 0x3084, 0x1 },         .{ 0x3231, 0x8000_0000 }, .{ 0x320b, 0x1 },
    .{ 0x2022, 0x0 },
    // what is to be overwritten
            .{ 0xc040, 0xcafe_dead },
    // the programs' queue
    .{ 0x2022, 0x104 },       .{ 0x3209, 0x50_c000 },   .{ 0x320a, 0x80 },
    .{ 0x320b, 0x0 },         .{ 0x320c, 0x1 },         .{ 0x320d, 0x5301 },      .{ 0x320e, 0x0 },         .{ 0x320f, 0x0 },
    .{ 0x3210, 0x111 },       .{ 0x3211, 0x3450_0090 }, .{ 0x3212, 0x12 },        .{ 0x3213, 0x0 },         .{ 0x3214, 0x5000_f000 },
    .{ 0x3215, 0x1234 },      .{ 0x3216, 0x5000_f040 }, .{ 0x3217, 0x1234 },      .{ 0x3218, 0x20 },        .{ 0x3219, 0x0 },
    .{ 0x321a, 0x1000_050b }, .{ 0x321b, 0x0 },         .{ 0x321c, 0x0 },         .{ 0x321d, 0x0 },         .{ 0x321e, 0x30_0000 },
    .{ 0x321f, 0x0 },         .{ 0x3220, 0x0 },         .{ 0x3221, 0x0 },         .{ 0x3222, 0x0 },         .{ 0x3223, 0x0 },
    .{ 0x3224, 0x0 },         .{ 0x3225, 0x0 },         .{ 0x3226, 0x0 },         .{ 0x3227, 0x0 },         .{ 0x3228, 0x0 },
    .{ 0x3229, 0x4000 },      .{ 0x322a, 0x0 },         .{ 0x322b, 0x100 },       .{ 0x322c, 0x0 },         .{ 0x322d, 0x0 },
    .{ 0x322e, 0x3450_00e0 }, .{ 0x322f, 0x12 },        .{ 0x3230, 0x9 },         .{ 0x3231, 0x0 },         .{ 0x3232, 0x0 },
    .{ 0x3233, 0x0 },         .{ 0x3234, 0x0 },         .{ 0x3235, 0x0 },         .{ 0x3236, 0x0 },         .{ 0x3237, 0x0 },
    .{ 0x3238, 0x0 },         .{ 0x3239, 0x0 },         .{ 0x323a, 0x0 },         .{ 0x323b, 0x0 },         .{ 0x323c, 0x0 },
    .{ 0x323d, 0x0 },         .{ 0x323e, 0x0 },         .{ 0x323f, 0x0 },         .{ 0x3240, 0x0 },         .{ 0x3218, 0x4000_0020 },
    .{ 0x323f, 0x0 },         .{ 0x3240, 0x0 },         .{ 0x3216, 0x5000_f040 }, .{ 0x3217, 0x1234 },      .{ 0x3084, 0x2 },
    .{ 0x3231, 0x8000_0000 }, .{ 0x320b, 0x1 },         .{ 0x2022, 0x0 },
    // both end
            .{ 0x2022, 0x4 },         .{ 0x2022, 0x0 },
    .{ 0xeca1, 0xaabb_00dd }, .{ 0x2022, 0x4 },         .{ 0x3221, 0x1 },         .{ 0x2022, 0x0 },         .{ 0x2022, 0x104 },
    .{ 0x2022, 0x0 },         .{ 0x2022, 0x104 },       .{ 0x3221, 0x1 },         .{ 0x2022, 0x0 },         .{ 0x21b5, 0x5000_0000 },
    .{ 0xde0, 0x0 },
};

test "the engine is set up, and the queues are, in the order that Linux has" {
    var m: *Model = try .init();
    defer m.deinit();
    var r: Report = .{};
    try m.run(&r);
    var i: usize = 0;
    for (m.trace.items) |w| {
        if (w[0] == m.n.names.get(.flush) or w[0] == m.n.names.get(.invalidate)) continue;
        try testing.expect(i < all_written.len);
        try testing.expectEqual(all_written[i], w);
        i += 1;
    }
    try testing.expectEqual(all_written.len, i);
    // Doorbells count words of four bytes, and so does what they say.
    try testing.expectEqualSlices([2]u32, &.{ .{ 6, 256 }, .{ 6, 512 }, .{ 6, 768 }, .{ 8, 256 }, .{ 8, 512 } }, m.rung.items);
}

test "what the queues do" {
    var m: *Model = try .init();
    defer m.deinit();
    var r: Report = .{};
    try m.run(&r);
    try testing.expectEqualStrings("all done", r.stage);
    try testing.expect(r.done);
    try testing.expectEqual(1, m.settled);
    const a: QueueReport = .{ .loaded = true, .bell = 0x4000_0018, .control = 0xd000_050b, .active = 1, .way = .doorbell, .done = .{ 3, 3, 3 }, .read = 768, .said = 768, .written = 768, .ended = 2 };
    const b: QueueReport = .{ .loaded = true, .bell = 0x4000_0020, .control = 0x1000_050b, .active = 1, .way = .doorbell, .done = .{ 3, 3, null }, .read = 512, .said = 512, .written = 512, .ended = 2 };
    try testing.expectEqual([2]QueueReport{ a, b }, r.queues);
    try testing.expectEqual(0xf_0000 / 4, r.compared);
    try testing.expectEqual(0, r.wrong);
    try testing.expectEqual(0xdead_beef, m.value(0xc040));
    // By hand: the driver's word; the programs' two, one of them the last of its page.
    try testing.expectEqual(0xdead_beef, m.word(0x6080));
    try testing.expectEqual(0xdead_beef, m.word(0x1_5124));
    try testing.expectEqual(0xdead_beee, m.word(0x1_5ffc));
    // The programs' pages: the ring's in the opposite order; what both sides look at not in the caches.
    const uncached = 0x3_0000_0000_0070;
    try testing.expectEqualSlices([3]u64, &.{
        .{ 0x1234_5000_9000, 0x50_b000, uncached },
        .{ 0x1234_5000_a000, 0x50_a000, uncached },
        .{ 0x1234_5000_b000, 0x50_9000, uncached },
        .{ 0x1234_5000_c000, 0x50_8000, uncached },
        .{ 0x1234_5000_e000, 0x50_d000, uncached },
        .{ 0x1234_5000_f000, 0x50_e000, uncached },
        .{ 0x1234_5000_8000, 0x51_5000, 0x70 },
    }, m.pages[0..m.known]);
}

test "a card that does not listen to the doorbells" {
    for ([_]Way{ .look, .register }, 1..) |way, deaf| {
        var m: *Model = try .init();
        defer m.deinit();
        m.deaf = @intCast(deaf);
        var r: Report = .{};
        try m.run(&r);
        for (r.queues) |q| try testing.expectEqual(way, q.way);
        // After what works is known, nothing else is tried: a bell for each queue.
        try testing.expectEqual(2, m.rung.items.len);
    }
}

test "a card that does something else" {
    const Change = struct { []const u8, u32, anyerror };
    for ([_]Change{
        .{ "deaf", 3, error.QueueSilent },
        .{ "dead", 0, error.QueueSilent },
        .{ "dead", 1, error.ProgramQueueSilent },
        .{ "stuck", 0, error.QueueSilent },
        .{ "stuck", 1, error.WordMissing },
        .{ "stuck", 2, error.EndMissing },
        .{ "stuck", 3, error.ProgramQueueSilent },
        .{ "stuck", 4, error.ProgramQueueSilent },
        .{ "stuck", 6, error.ProgramQueueSilent },
        .{ "loses", 1, error.WordMissing },
        .{ "loses", 3, error.ProgramWordMissing },
        .{ "loses", 5, error.ProgramWordMissing },
        .{ "broken", 0x1_0000, error.MemoryChanged },
        .{ "broken", 0x1_5120, error.MemoryChanged },
        .{ "broken", 0xf_ffff, error.MemoryChanged },
        .{ "stays", 0, error.QueueStays },
        .{ "fault", 0x10_0031, error.FaultReported },
    }) |c| {
        var m: *Model = try .init();
        defer m.deinit();
        inline for (.{ "deaf", "dead", "stuck", "loses", "broken" }) |f| if (std.mem.eql(u8, f, c[0])) {
            @field(m, f) = c[1];
        };
        if (std.mem.eql(u8, c[0], "stays")) m.stays = true;
        if (std.mem.eql(u8, c[0], "fault")) try m.values.put(testing.allocator, 0x2828, c[1]);
        var r: Report = .{};
        try testing.expectError(c[2], m.run(&r));
        // The other queue is tried all the same.
        if (c[2] == error.QueueSilent and c[1] == 0 and m.stuck == null) try testing.expectEqual(3, r.queues[1].done[1]);
        if (c[2] == error.ProgramQueueSilent) try testing.expectEqual(3, r.queues[0].done[2]);
        // The engine is halted, and nobody listens; the queues are off, if they let go.
        try testing.expectEqual(0x5000_0000, m.value(0x21b5));
        try testing.expectEqual(0, m.value(0xde0) & 1);
        for (m.queues) |q| try testing.expectEqual(@intFromBool(m.stays), q[2]);
        try testing.expectEqual(0xaabb_00dd, m.value(0xeca1));
        if (m.broken) |at| try testing.expectEqual(at & ~@as(usize, 3), r.first);
    }
    // Nothing was told to the engine.
    var m: *Model = try .init();
    defer m.deinit();
    m.broken_memory = true;
    var r: Report = .{};
    try testing.expectError(error.MemoryWrong, m.run(&r));
    try testing.expectEqual(0x5000_0000, m.value(0x21b5));
    try testing.expectEqual(0, m.value(0xde0));
}

test "others with the programs' queue" {
    const Then = struct {
        fails: bool = false,

        pub fn run(t: @This(), queue: anytype) !void {
            // As by hand: a word at the start of the page that is mapped for programs.
            const word = [_]u32{ 0xc003_3700, 0x10_0500, 0x5000_8000, 0x1234, 0x77 };
            for (0..2) |_| try testing.expectEqual(3, try queue.do(&word));
            try queue.flush();
            try queue.invalidate();
            if (t.fails) return error.ProgramStays;
        }
    };
    {
        var m: *Model = try .init();
        defer m.deinit();
        var r: Report = .{};
        // The word is one too many for this step.
        try testing.expectError(error.MemoryChanged, m.runWith(&r, Then{}));
        try testing.expectEqual(1, r.wrong);
        try testing.expectEqual(0x1_5000, r.first);
        try testing.expect(!r.done);
        // It goes on counting where this step ended: words in the ring, and what is said at the end.
        try testing.expectEqualSlices([2]u32, &.{ .{ 8, 256 }, .{ 8, 512 }, .{ 8, 768 }, .{ 8, 1024 } }, m.rung.items[3..]);
        try testing.expectEqual(4, m.word(0xe0c0));
    }
    const Fails = struct {
        stops: ?*Model = null,

        pub fn run(t: @This(), _: anytype) !void {
            if (t.stops) |m| m.stays_second = true;
            return error.ProgramStays;
        }
    };
    for ([_]bool{ false, true }) |stays| {
        var m: *Model = try .init();
        defer m.deinit();
        m.hard = true;
        var r: Report = .{};
        // This step is well all the same, also if the queue does not end because of that.
        try testing.expectError(error.ProgramStays, m.runWith(&r, Fails{ .stops = if (stays) m else null }));
        try testing.expect(r.done);
        try testing.expectEqual(2, r.queues[0].ended);
        try testing.expectEqual(if (stays) @as(?u32, null) else 2, r.queues[1].ended);
    }
    // Not asked if the queue doesn't work, or an address was wrong.
    const Never = struct {
        pub fn run(_: @This(), _: anytype) !void {
            return error.TestUnexpectedResult;
        }
    };
    for (0..2) |i| {
        var m: *Model = try .init();
        defer m.deinit();
        if (i == 0) m.dead = 1 else try m.values.put(testing.allocator, 0x2828, 1);
        var r: Report = .{};
        try testing.expectError(if (i == 0) error.ProgramQueueSilent else error.FaultReported, m.runWith(&r, Never{}));
    }
}

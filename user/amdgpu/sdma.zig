// SPDX-License-Identifier: BSD-2-Clause AND MIT
//
// M18 step 6: the card's copy engine (SDMA 5.2). It is reset and given a ring in the card's memory;
// by that it writes a word, and copies from one place in that memory to another. Then all is
// compared: the copy, what it was made from, and what is around it.
//
// The registers, their order, and the packets follow Linux's amdgpu driver, v7.3
// (drivers/gpu/drm/amd/amdgpu: sdma_v5_2.c, sdma_common.h, navi10_sdma_pkt_open.h and gfxhub_v2_1.c;
// include/asic_reg: gc_10_3_0), which has this licence (MIT):
//
// Copyright 2019 Advanced Micro Devices, Inc.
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
// Unlike there, no doorbell is used, and no page tables. Has host tests.

const std = @import("std");
const card = @import("card.zig");
const discovery = @import("discovery.zig");
const state = @import("state.zig");

const mib = 1 << 20;

const Name = enum {
    /// The hub by which the engine reaches the card's memory, as in psp.zig; and its cache.
    agp_base,
    agp_first,
    agp_last,
    system_first,
    system_last,
    tlb,
    fault,
    l2,
    l2_2,
    l2_3,
    l2_4,
    l2_5,
    /// Of the page tables, which stay off.
    context,
    reset,
    cntl,
    /// Bit 0: halted.
    f32_cntl,
    status,
    status1,
    semaphore,
    utcl1,
    utcl1_page,
    utcl1_read,
    utcl1_write,
    /// The ring: how it is, its address >> 8, how far it is read and written, in bytes.
    ring,
    ring_low,
    ring_high,
    read_low,
    read_high,
    written_low,
    written_high,
    /// Where in memory the engine looks for that too, and where it says how far it has read.
    poll,
    poll_low,
    poll_high,
    said_low,
    said_high,
    minor,
    doorbell,
    doorbell_offset,
    indirect,
    /// As in psp.zig.
    flush,
    invalidate,
};

fn gc(number: u32) state.Register {
    return .{ .part = discovery.gc, .base = 0, .number = number };
}

const registers = std.EnumArray(Name, state.Register).init(.{
    .agp_base = gc(0x1700),
    .agp_first = gc(0x16ff),
    .agp_last = gc(0x16fe),
    .system_first = gc(0x1701),
    .system_last = gc(0x1702),
    .tlb = gc(0x1703),
    .fault = gc(0x15c8),
    .l2 = gc(0x15bc),
    .l2_2 = gc(0x15bd),
    .l2_3 = gc(0x15be),
    .l2_4 = gc(0x15d4),
    .l2_5 = gc(0x15dc),
    .context = gc(0x15fc),
    .reset = gc(0xda8),
    .cntl = gc(0x1c),
    .f32_cntl = gc(0x2a),
    .status = gc(0x25),
    .status1 = gc(0x26),
    .semaphore = gc(0x21),
    .utcl1 = gc(0x3c),
    .utcl1_page = gc(0x48),
    .utcl1_read = gc(0x3e),
    .utcl1_write = gc(0x3f),
    .ring = gc(0x80),
    .ring_low = gc(0x81),
    .ring_high = gc(0x82),
    .read_low = gc(0x83),
    .read_high = gc(0x84),
    .written_low = gc(0x85),
    .written_high = gc(0x86),
    .poll = gc(0x87),
    .poll_low = gc(0xb3),
    .poll_high = gc(0xb2),
    .said_low = gc(0x89),
    .said_high = gc(0x88),
    .minor = gc(0xb5),
    .doorbell = gc(0x92),
    .doorbell_offset = gc(0xab),
    .indirect = gc(0x8a),
    .flush = .{ .part = 108, .base = 2, .number = 0xf7 },
    .invalidate = .{ .part = 41, .base = 0, .number = 0xd1 },
});

pub const Numbers = std.EnumArray(Name, u32);

pub fn numbers(parts: []const discovery.Part) state.Error!Numbers {
    var n: Numbers = .initUndefined();
    for (std.enums.values(Name)) |name| n.set(name, try state.numberOf(parts, registers.get(name)));
    return n;
}

pub const Error = error{
    MemoryWrong,
    /// The engine did not do the first thing it was told: to write a word.
    EngineSilent,
    CopyUnanswered,
    /// The copy is not what it was made from, or something else was written.
    CopyWrong,
};

pub const Report = struct {
    stage: []const u8 = "nothing",
    /// The copies are right.
    done: bool = false,
    /// After how many milliseconds the word was there, and the copies' numbers.
    word: ?u32 = null,
    copied: [2]?u32 = @splat(null),
    fence: u32 = 0,
    /// How far the engine says it has read the ring, in bytes, and how far it was written.
    read: u64 = 0,
    written: u64 = 0,
    /// The first of these by its register: it can't always say it in memory.
    read_by_register: u64 = 0,
    status: [2]u32 = @splat(0),
    utcl1: [2]u32 = @splat(0),
    fault: u32 = 0,
    /// Words of 8 bytes compared, how many were wrong, and where the first one is.
    compared: usize = 0,
    wrong: usize = 0,
    first: usize = 0,
};

/// What it needs of the card's memory, from a multiple of 1 MiB on.
pub const area_len = 4 * mib;

const ring_at = 0;
const ring_len = 0x1000;
// Each in a line of its own.
const read_at = 0x1000;
const written_at = 0x1040;
const word_at = 0x1080;
const fence_at = 0x10c0;
/// All of it from here on is compared.
const data_at = mib;

const Copy = struct { from: usize, to: usize, len: usize };

/// The second one is not of whole pages, nor at the start of any.
const copies = [_]Copy{
    .{ .from = mib, .to = 2 * mib + 0x1_0000, .len = mib },
    .{ .from = mib + 0x2004, .to = 3 * mib + 0x8_0ffc, .len = 0x1_2344 },
};

const Packet = struct {
    const nop = 0;
    const copy = 1;
    const write = 2;
    /// Commands somewhere else; the space they are in, and work in, goes to bit 16.
    const indirect = 4;
    // Uncached.
    const fence = 5 | 3 << 16;
};

const the_word = 0xdead_beef;

fn pattern(at: usize) u32 {
    return @truncate((at / 4 + 1) *% 0x9e37_79b9_7f4a_7c15 >> 16);
}

/// What is to be at `at` after the first `done` copies.
fn expected(at: usize, done: usize) u32 {
    var i = done;
    while (0 < i) {
        i -= 1;
        const c = copies[i];
        if (c.to <= at and at < c.to + c.len) return expected(at - c.to + c.from, i);
    }
    return pattern(at);
}

/// The engine, while it runs. What is public is for the steps that use it (paging.zig).
pub fn Session(comptime Io: type) type {
    return struct {
        io: Io,
        n: *const Numbers,
        /// Where the card's memory starts and ends in its own addresses, and where the area is.
        base: u64,
        end: u64,
        at: u64,
        area: [*]align(4096) volatile u8,
        r: *Report,

        const Self = @This();

        fn get(s: Self, name: Name) u32 {
            return s.io.read(s.n.get(name));
        }

        fn set(s: Self, name: Name, v: u32) !void {
            try s.io.write(s.n.get(name), v);
        }

        /// The bits of `mask` become `v`.
        fn change(s: Self, name: Name, mask: u32, v: u32) !void {
            try s.set(name, (s.get(name) & ~mask) | v);
        }

        fn setLong(s: Self, low: Name, high: Name, v: u64) !void {
            try s.set(low, @truncate(v));
            try s.set(high, @intCast(v >> 32));
        }

        pub fn begin(s: Self, stage: []const u8) void {
            s.r.stage = stage;
            s.io.say("{s}\n", .{stage});
        }

        /// What was written into the card's memory has got there.
        pub fn flush(s: Self) !void {
            try s.set(.flush, 0);
            _ = s.io.read(card.register.memory_size);
        }

        /// What is read from it now is new.
        pub fn invalidate(s: Self) !void {
            try s.set(.invalidate, 1);
            _ = s.get(.invalidate);
        }

        fn words(s: Self) [*]volatile u32 {
            return @ptrCast(@alignCast(s.area));
        }

        fn show(s: Self) void {
            const names = [_]Name{ .system_first, .system_last, .tlb, .fault, .l2, .l2_2, .l2_3, .l2_4, .l2_5, .context, .cntl, .f32_cntl, .status, .ring, .utcl1, .utcl1_page };
            for ([_][]const Name{ names[0..4], names[4..10], names[10..] }) |line| {
                for (line) |name| s.io.say(" {s} {x:0>8}", .{ @tagName(name), s.get(name) });
                s.io.say("\n", .{});
            }
        }

        /// The way to the memory: as psp.zig set it, if the engines' start changed it. Then, as in
        /// Linux, the hub's cache.
        fn hub(s: Self) !void {
            try s.set(.agp_base, 0);
            try s.set(.agp_first, 0xff_ffff);
            try s.set(.agp_last, 0);
            try s.set(.system_first, @intCast(s.base >> 18));
            try s.set(.system_last, @intCast((s.end - 1) >> 18));
            try s.change(.tlb, 0x3879, 0x1 | 3 << 3 | 1 << 6 | 3 << 11);
            // On; what has no page goes to the machine's memory; of context 1, nothing is taken as it is.
            try s.change(.l2, 0x3fc_0903, 0x1 | 1 << 11 | 1 << 19);
            // Nothing old in it, nor in the engines'.
            try s.change(.l2_2, 0, 3);
            // The usual values, but for the sizes of the pages it keeps, and that tables are at the card's addresses.
            try s.set(.l2_3, 0x8013_0009);
            try s.set(.l2_4, 0x1);
            try s.set(.l2_5, 0x3fe0);
        }

        fn resetEngine(s: Self) !void {
            const bit = 1 << 23;
            // At least 50 microseconds each.
            try s.change(.reset, 0, bit);
            _ = s.get(.reset);
            s.io.wait();
            try s.change(.reset, bit, 0);
            _ = s.get(.reset);
            s.io.wait();
        }

        /// The ring, in Linux's order.
        fn ring(s: Self) !void {
            // Not halted; it may change between queues.
            try s.change(.f32_cntl, 1, 0);
            try s.change(.cntl, 0, 1 << 18);

            try s.set(.semaphore, 0);
            // The size, as a power of two of words.
            const size: u32 = std.math.log2_int(u32, ring_len / 4);
            const how = (s.get(.ring) & ~@as(u32, 0x3e)) | size << 1;
            try s.set(.ring, how);
            try s.setLong(.read_low, .read_high, 0);
            try s.setLong(.written_low, .written_high, 0);
            try s.setLong(.poll_low, .poll_high, s.at + written_at);
            try s.change(.poll, 0, 1 << 2);
            try s.set(.said_high, @intCast((s.at + read_at) >> 32));
            try s.set(.said_low, @truncate(s.at + read_at));
            try s.setLong(.ring_low, .ring_high, (s.at + ring_at) >> 8);
            // Without this it can't be set to less than it was.
            try s.set(.minor, 1);
            try s.setLong(.written_low, .written_high, 0);
            try s.change(.doorbell, 1 << 28, 0);
            try s.change(.doorbell_offset, 0, 0);
            try s.set(.minor, 0);
            // Addresses go by the hub; a copy can be interrupted.
            try s.change(.cntl, 0, 1 << 1 | 1 << 5);
            try s.change(.utcl1, 0xe3e, 3 << 9 | 9 << 1);
            // Linux's way with the hub's cache: reads leave nothing in it, writes go past it.
            try s.set(.utcl1_page, (s.get(.utcl1_page) & 0xff_0fff) | 2 << 12 | 3 << 14 | 1 << 24);
            try s.change(.f32_cntl, 1, 0);
            // It says how far it has read; and on.
            try s.set(.ring, how | 1 << 12 | 1);
            try s.change(.indirect, 0, 1);
        }

        /// What the engine says of itself.
        fn note(s: Self) !void {
            try s.invalidate();
            s.r.read = @as(u64, s.words()[read_at / 4 + 1]) << 32 | s.words()[read_at / 4];
            s.r.read_by_register = @as(u64, s.get(.read_high)) << 32 | s.get(.read_low);
            s.r.status = .{ s.get(.status), s.get(.status1) };
            s.r.utcl1 = .{ s.get(.utcl1_read), s.get(.utcl1_write) };
            s.r.fault = s.get(.fault);
        }

        fn stop(s: Self) !void {
            try s.change(.ring, 1, 0);
            try s.change(.indirect, 1, 0);
            try s.change(.f32_cntl, 0, 1);
        }

        /// Packets into the ring, with nothing behind them up to a multiple of 16 words.
        fn send(s: Self, packets: []const u32) !void {
            const count = std.mem.alignForward(usize, packets.len, 16);
            const at: usize = @intCast(s.r.written);
            std.debug.assert(at + 4 * count <= ring_len);
            for (0..count) |i| s.words()[(ring_at + at) / 4 + i] = if (i < packets.len) packets[i] else Packet.nop;
            s.r.written += 4 * count;
            s.words()[written_at / 4] = @truncate(s.r.written);
            s.words()[written_at / 4 + 1] = 0;
            try s.flush();
            try s.setLong(.written_low, .written_high, s.r.written);
        }

        /// How long until the engine has written it; null: not in time.
        fn until(s: Self, at: usize, want: u32) !?u32 {
            var ms: u32 = 0;
            while (true) : (ms += 1) {
                try s.invalidate();
                if (s.words()[at / 4] == want) return ms;
                if (ms == 2000) return null;
                s.io.wait();
            }
        }

        /// The `count` words at `va` in this space, a multiple of 8, are commands. How long until they
        /// are done, which `fence` says, a number not used before; null: not in time.
        pub fn inSpace(s: Self, space: u4, va: u64, count: u32, fence: u32) !?u32 {
            const f = s.at + fence_at;
            try s.send(&.{
                // The next packet has to end at a multiple of 8 words.
                Packet.nop,                              Packet.nop,
                Packet.indirect | @as(u32, space) << 16, @truncate(va),
                @intCast(va >> 32),                      count,
                0,                                       0,
                Packet.fence,                            @truncate(f),
                @intCast(f >> 32),                       fence,
            });
            const ms = try s.until(fence_at, fence);
            s.r.fence = s.words()[fence_at / 4];
            return ms;
        }

        /// Again from the start, after something that it did not get over.
        pub fn restart(s: Self) !void {
            // Else the ring is still on while it is set up: a reset does not change that.
            try s.stop();
            s.words()[read_at / 4] = 0;
            s.words()[read_at / 4 + 1] = 0;
            s.words()[written_at / 4] = 0;
            try s.flush();
            s.r.written = 0;
            try s.resetEngine();
            try s.ring();
        }

        fn prepare(s: Self) !void {
            for (0..data_at / 4) |i| s.words()[i] = 0;
            for (data_at / 4..area_len / 4) |i| s.words()[i] = pattern(4 * i);
            try s.flush();
            try s.compare(0);
            if (s.r.wrong != 0) return error.MemoryWrong;
        }

        fn compare(s: Self, done: usize) !void {
            try s.invalidate();
            s.r.compared = 0;
            s.r.wrong = 0;
            for (data_at / 4..area_len / 4) |i| {
                s.r.compared += 1;
                if (s.words()[i] == expected(4 * i, done)) continue;
                if (s.r.wrong == 0) s.r.first = 4 * i;
                s.r.wrong += 1;
            }
        }

        fn copy(s: Self, i: usize) !void {
            const c = copies[i];
            const from = s.at + c.from;
            const to = s.at + c.to;
            const fence = s.at + fence_at;
            try s.send(&.{
                Packet.copy,  @intCast(c.len - 1), 0,                     @truncate(from), @intCast(from >> 32), @truncate(to), @intCast(to >> 32),
                Packet.fence, @truncate(fence),    @intCast(fence >> 32), @intCast(i + 1),
            });
            s.r.copied[i] = try s.until(fence_at, @intCast(i + 1));
            s.r.fence = s.words()[fence_at / 4];
            if (s.r.copied[i] == null) return error.CopyUnanswered;
            try s.compare(i + 1);
            s.io.say("  0x{x} bytes from 0x{x} to 0x{x}, after {d} ms; {d} of {d} words wrong\n", .{ c.len, from, to, s.r.copied[i].?, s.r.wrong, s.r.compared });
            if (s.r.wrong != 0) return error.CopyWrong;
        }

        fn use(s: Self) !void {
            s.begin("having the copy engine write a word");
            const at = s.at + word_at;
            try s.send(&.{ Packet.write, @truncate(at), @intCast(at >> 32), 0, the_word });
            s.r.word = try s.until(word_at, the_word);
            if (s.r.word == null) return error.EngineSilent;
            s.io.say("  after {d} ms\n", .{s.r.word.?});
            s.begin("having it copy");
            for (0..copies.len) |i| try s.copy(i);
        }
    };
}

/// `at`: where in the card's memory `area_len` bytes are that nobody else uses, a multiple of 1 MiB.
/// The engines have their firmware. `then` has a `run` for the engine before it is stopped, or is {}.
pub fn start(io: anytype, n: *const Numbers, memory: state.Memory, size: u64, at: u64, r: *Report, then: anytype) !void {
    std.debug.assert(at % mib == 0);
    const s: Session(@TypeOf(io)) = .{
        .io = io,
        .n = n,
        .base = memory.base,
        .end = memory.base + size,
        .at = memory.base + at,
        .area = try io.area(at, area_len),
        .r = r,
    };
    s.begin("trying the memory for the copy");
    try s.prepare();
    s.begin("starting the copy engine; the picture may go");
    s.show();
    s.io.settle();
    try s.hub();
    try s.resetEngine();
    try s.ring();
    const result = both: {
        s.use() catch |e| break :both e;
        r.done = true;
        if (@TypeOf(then) != void) then.run(s) catch |e| break :both e;
    };
    // Before it is stopped, which changes them.
    try s.note();
    if (std.meta.isError(result)) s.show();
    try s.stop();
    try result;
    r.stage = "all done";
}

// ---- Host tests ----

const testing = std.testing;

/// The card, with two views of its memory as in psp.zig: `near` is what BAR 0 shows, `far` what the
/// engine has. The engine works if all is set that it needs, and does what the ring says.
pub const Model = struct {
    pub const size = 16 * mib;
    pub const base = 0x80_0000_0000;
    pub const place = 3 * mib;

    near: []align(4096) u8,
    far: []align(4096) u8,
    n: Numbers,
    values: std.EnumArray(Name, u32) = .initFill(0),
    trace: std.ArrayList(struct { Name, u32 }) = .empty,
    was_reset: bool = false,
    /// How far it has read, and how often it is waited for before it goes on.
    read_to: u32 = 0,
    delay: u32 = 0,
    waits: u32 = 0,
    settled: u32 = 0,
    failure: ?[]const u8 = null,
    /// `near` is what `far` is.
    same: bool = false,

    // Faults to be put in.
    /// The packet, counted from 0, that is not done.
    stuck: ?u32 = null,
    packets: u32 = 0,
    /// A bit that is wrong after a copy, at this place in the memory.
    broken: ?usize = null,
    broken_memory: bool = false,

    /// Of paging.zig's model: where in the memory a space has this address, if it can be used so.
    /// Null: the access goes nowhere.
    walk: ?*const fn (m: *Model, space: u32, va: u64, writing: bool) ?usize = null,
    /// The engine does not get over what the last commands did.
    hangs: bool = false,
    /// How much from `place` on may be used.
    reach: usize = area_len,

    pub fn wrong(m: *Model, what: []const u8) void {
        if (m.failure == null) m.failure = what;
    }

    fn long(m: *Model, low: Name, high: Name) u64 {
        return @as(u64, m.values.get(high)) << 32 | m.values.get(low);
    }

    fn far_at(m: *Model, address: u64, len: usize) []u8 {
        if (address < base + place or base + place + m.reach < address + len) {
            m.wrong("an address outside");
            return m.far[0..len];
        }
        return m.far[@intCast(address - base)..][0..len];
    }

    pub fn read(m: *Model, register: u32) u32 {
        for (std.enums.values(Name)) |name| if (m.n.get(name) == register) return m.values.get(name);
        return 0;
    }

    pub fn write(m: *Model, register: u32, v: u32) !void {
        const name = for (std.enums.values(Name)) |name| {
            if (m.n.get(name) == register) break name;
        } else return error.TestUnexpectedResult;
        try m.trace.append(testing.allocator, .{ name, v });
        const before = m.values.get(name);
        m.values.set(name, v);
        switch (name) {
            .flush => {
                @memcpy(m.far, m.near);
                m.same = true;
                if (m.broken_memory) m.far[place + 2 * mib + 5] ^= 1;
                if (m.broken_memory) m.same = false;
            },
            .invalidate => {
                m.values.set(name, 0);
                if (!m.same) @memcpy(m.near, m.far);
                m.same = true;
            },
            .reset => if (before & 1 << 23 != 0 and v & 1 << 23 == 0) {
                if (m.waits == 0) m.wrong("no time for the reset");
                m.was_reset = true;
                m.hangs = false;
                m.values.set(.f32_cntl, 1);
            },
            .written_high => m.delay = 3,
            .read_low => m.read_to = v,
            // From now on it goes to where the memory says.
            .ring_low => if (m.values.get(.ring) & 1 != 0) m.wrong("a ring that is on is changed"),
            .ring => if (v & 1 != 0 and before & 1 == 0) {
                const shadow = m.far_at(m.long(.poll_low, .poll_high), 8);
                if (std.mem.readInt(u64, shadow[0..8], .little) != 0) m.wrong("an old idea of how far it is written");
            },
            .f32_cntl => m.values.set(.status, if (v & 1 == 0) 0x77 else 0x1),
            else => {},
        }
    }

    pub fn wait(m: *Model) void {
        m.waits += 1;
        if (m.delay == 0) return;
        m.delay -= 1;
        if (m.delay == 0) m.go();
    }

    /// The packets up to where the ring is written.
    /// Commands in a space: copies only.
    fn indirect(m: *Model, space: u32, va: u64, count: u32) void {
        const walk = m.walk orelse return m.wrong("no spaces");
        if (va % 32 != 0 or count % 8 != 0) return m.wrong("commands that can't be there");
        var i: u32 = 0;
        while (i < count) {
            var w: [7]u32 = @splat(0);
            for (&w, 0..) |*x, j| if (i + j < count) {
                const at = walk(m, space, va + 4 * (i + j), false) orelse return m.wrong("commands without a page");
                x.* = std.mem.readInt(u32, m.far[at..][0..4], .little);
            };
            switch (w[0]) {
                0 => i += 1,
                1 => {
                    if (1 << 22 < w[1] + 1 or w[2] != 0) return m.wrong("a copy that can't be");
                    const from = @as(u64, w[4]) << 32 | w[3];
                    const to = @as(u64, w[6]) << 32 | w[5];
                    for (0..w[1] + 1) |k| {
                        const a = walk(m, space, from + k, false) orelse continue;
                        const b = walk(m, space, to + k, true) orelse continue;
                        m.far[b] = m.far[a];
                    }
                    i += 7;
                },
                else => return m.wrong("a command not known"),
            }
        }
    }

    fn go(m: *Model) void {
        const v = &m.values;
        if (m.hangs or v.get(.ring) & 1 == 0 or v.get(.f32_cntl) & 1 != 0) return;
        if (!m.was_reset) return m.wrong("not reset");
        if (v.get(.ring) & 0x3e != 10 << 1 or v.get(.ring) & 1 << 12 == 0) return m.wrong("the ring's size");
        if (v.get(.minor) != 0 or v.get(.doorbell) & 1 << 28 != 0 or v.get(.poll) & 4 == 0) return m.wrong("how far it is written");
        if (v.get(.cntl) & 0x4_0022 != 0x4_0022) return m.wrong("the engine's settings");
        if (v.get(.system_first) != base >> 18 or v.get(.system_last) != (base + size - 1) >> 18 or v.get(.tlb) & 0x3879 != 0x1859) return m.wrong("the hub");
        const written: u32 = v.get(.written_low);
        const shadow = m.far_at(m.long(.poll_low, .poll_high), 8);
        if (std.mem.readInt(u64, shadow[0..8], .little) != m.long(.written_low, .written_high)) return m.wrong("two ideas of how far it is written");
        const all = m.far_at(m.long(.ring_low, .ring_high) << 8, ring_len);
        while (m.read_to < written) {
            var w: [8]u32 = @splat(0);
            for (&w, 0..) |*x, i| if (m.read_to + 4 * i + 4 <= ring_len) {
                x.* = std.mem.readInt(u32, all[m.read_to + 4 * i ..][0..4], .little);
            };
            if (w[0] != 0) {
                if (m.stuck == m.packets) return;
                m.packets += 1;
            }
            const count: u32 = switch (w[0]) {
                0 => 1,
                2 => count: {
                    if (w[3] != 0) m.wrong("more than a word");
                    std.mem.writeInt(u32, m.far_at(@as(u64, w[2]) << 32 | w[1], 4)[0..4], w[4], .little);
                    break :count 5;
                },
                1 => count: {
                    const len = w[1] + 1;
                    if (1 << 22 < len or w[2] != 0) m.wrong("a copy that can't be");
                    @memcpy(m.far_at(@as(u64, w[6]) << 32 | w[5], len), m.far_at(@as(u64, w[4]) << 32 | w[3], len));
                    if (m.broken) |at| m.far[place + at] ^= 1;
                    break :count 7;
                },
                0x3_0005 => count: {
                    std.mem.writeInt(u32, m.far_at(@as(u64, w[2]) << 32 | w[1], 4)[0..4], w[3], .little);
                    break :count 4;
                },
                else => count: {
                    if (w[0] & 0xfff0_ffff != 4) return m.wrong("a packet not known");
                    if ((m.read_to / 4 + 6) % 8 != 0 or w[4] != 0 or w[5] != 0) m.wrong("where the commands are");
                    m.indirect(w[0] >> 16, @as(u64, w[2]) << 32 | w[1], w[3]);
                    if (m.hangs) return;
                    break :count 6;
                },
            };
            m.read_to += 4 * count;
            if (written < m.read_to) m.wrong("a packet not all written");
        }
        std.mem.writeInt(u64, m.far_at(m.long(.said_low, .said_high), 8)[0..8], m.read_to, .little);
        v.set(.read_low, m.read_to);
        m.same = false;
    }

    pub fn area(m: *Model, at: u64, len: usize) ![*]align(4096) volatile u8 {
        try testing.expect(at == place or at == place + area_len and m.reach == 2 * area_len);
        try testing.expectEqual(area_len, len);
        return @alignCast(m.near[@intCast(at)..].ptr);
    }

    pub fn say(_: *Model, comptime fmt: []const u8, args: anytype) void {
        std.debug.assert(std.fmt.count(fmt, args) != 0);
    }

    pub fn settle(m: *Model) void {
        m.settled += 1;
    }
};

pub const Run = struct {
    m: Model,
    r: Report = .{},

    pub fn init() !Run {
        var made: discovery.Made = .init(&discovery.navi24);
        var room: [64]discovery.Part = undefined;
        var run: Run = .{ .m = .{
            .near = try testing.allocator.alignedAlloc(u8, .fromByteUnits(4096), Model.size),
            .far = try testing.allocator.alignedAlloc(u8, .fromByteUnits(4096), Model.size),
            .n = try numbers(try discovery.parse(&made.bytes, &room)),
        } };
        @memset(run.m.near, 0x55);
        @memset(run.m.far, 0xaa);
        // Not the usual ones, so that it shows what is kept.
        for ([_]struct { Name, u32 }{
            .{ .tlb, 0xffff_c786 }, .{ .l2, 0xffff_ffff },    .{ .l2_2, 0x100 },           .{ .cntl, 0xc0 },
            .{ .f32_cntl, 0x81 },   .{ .ring, 0x8084_003e },  .{ .utcl1, 0xd000_0fff },    .{ .utcl1_page, 0xff0c_fc01 },
            .{ .reset, 0x10 },      .{ .poll, 0x70 },         .{ .doorbell, 0x3000_0001 }, .{ .doorbell_offset, 0x44 },
            .{ .indirect, 0x100 },  .{ .written_low, 0x700 }, .{ .read_low, 0x700 },
        }) |v| run.m.values.set(v[0], v[1]);
        return run;
    }

    pub fn deinit(x: *Run) void {
        testing.allocator.free(x.m.near);
        testing.allocator.free(x.m.far);
        x.m.trace.deinit(testing.allocator);
    }

    fn go(x: *Run) !void {
        const result = start(&x.m, &x.m.n, .{ .base = Model.base, .end = Model.base + Model.size }, Model.size, Model.place, &x.r, {});
        if (x.m.failure) |f| {
            std.debug.print("the model: {s}\n", .{f});
            return error.TestUnexpectedResult;
        }
        return result;
    }
};

test "the engine is set up in the order that Linux has" {
    var x: Run = try .init();
    defer x.deinit();
    try x.go();
    const F = .{ Name.flush, 0 };
    const I = .{ Name.invalidate, 1 };
    const want = [_]struct { Name, u32 }{
        // the memory filled
        F,                            I,
        // the hub, and its cache
        .{ .agp_base, 0 },            .{ .agp_first, 0xff_ffff },
        .{ .agp_last, 0 },            .{ .system_first, 0x20_0000 },
        .{ .system_last, 0x20_003f }, .{ .tlb, 0xffff_dfdf },
        .{ .l2, 0xfc0b_fefd },        .{ .l2_2, 0x103 },
        .{ .l2_3, 0x8013_0009 },      .{ .l2_4, 0x1 },
        .{ .l2_5, 0x3fe0 },
        // the reset, after which it is halted
                  .{ .reset, 0x80_0010 },
        .{ .reset, 0x10 },            .{ .f32_cntl, 0 },
        .{ .cntl, 0x4_00c0 },
        // the ring
                .{ .semaphore, 0 },
        .{ .ring, 0x8084_0014 },      .{ .read_low, 0 },
        .{ .read_high, 0 },           .{ .written_low, 0 },
        .{ .written_high, 0 },        .{ .poll_low, 0x30_1040 },
        .{ .poll_high, 0x80 },        .{ .poll, 0x74 },
        .{ .said_high, 0x80 },        .{ .said_low, 0x30_1000 },
        .{ .ring_low, 0x8000_3000 },  .{ .ring_high, 0 },
        .{ .minor, 1 },               .{ .written_low, 0 },
        .{ .written_high, 0 },        .{ .doorbell, 0x2000_0001 },
        .{ .doorbell_offset, 0x44 },  .{ .minor, 0 },
        .{ .cntl, 0x4_00e2 },         .{ .utcl1, 0xd000_07d3 },
        .{ .utcl1_page, 0x10c_ec01 }, .{ .f32_cntl, 0 },
        .{ .ring, 0x8084_1015 },      .{ .indirect, 0x101 },
        // the word
        F,                            .{ .written_low, 64 },
        .{ .written_high, 0 },        I,
        I,                            I,
        I,
        // the copies; after each, all is compared
                                   F,
        .{ .written_low, 128 },       .{ .written_high, 0 },
        I,                            I,
        I,                            I,
        I,                            F,
        .{ .written_low, 192 },       .{ .written_high, 0 },
        I,                            I,
        I,                            I,
        I,
        // the end
                                   I,
        .{ .ring, 0x8084_1014 },      .{ .indirect, 0x100 },
        .{ .f32_cntl, 1 },
    };
    try testing.expectEqualSlices(struct { Name, u32 }, &want, @ptrCast(x.m.trace.items));
}

test "what is copied" {
    var x: Run = try .init();
    defer x.deinit();
    try x.go();
    try testing.expectEqualStrings("all done", x.r.stage);
    try testing.expectEqual(@as(?u32, 3), x.r.word);
    try testing.expectEqual([2]?u32{ 3, 3 }, x.r.copied);
    try testing.expectEqual(2, x.r.fence);
    try testing.expectEqual(192, x.r.read);
    try testing.expectEqual(192, x.r.read_by_register);
    try testing.expectEqual(192, x.r.written);
    try testing.expectEqual(3 * mib / 4, x.r.compared);
    try testing.expectEqual(0, x.r.wrong);
    try testing.expectEqual(1, x.m.settled);
    // By what is there, not by `expected`.
    const a = x.m.near[Model.place..][0..area_len];
    try testing.expectEqualSlices(u8, a[0x10_0000..0x20_0000], a[0x21_0000..0x31_0000]);
    try testing.expectEqualSlices(u8, a[0x10_2004..0x11_4348], a[0x38_0ffc..0x39_3340]);
    try testing.expect(!std.mem.eql(u8, a[0x10_0000..0x10_1000], a[0x20_0000..0x20_1000]));
    // Nothing outside was touched.
    for ([_][]const u8{ x.m.near[0..Model.place], x.m.near[Model.place + area_len ..] }) |rest| for (rest) |b| try testing.expectEqual(0x55, b);
}

test "an engine that does not do it" {
    for ([_]struct { u32, Error }{
        .{ 0, error.EngineSilent },
        .{ 1, error.CopyUnanswered },
        .{ 2, error.CopyUnanswered },
        .{ 3, error.CopyUnanswered },
        .{ 4, error.CopyUnanswered },
    }) |c| {
        var x: Run = try .init();
        defer x.deinit();
        x.m.stuck = c[0];
        try testing.expectError(c[1], x.go());
        try testing.expectEqual(@as(?u32, if (c[0] == 0) null else 3), x.r.word);
        try testing.expectEqual(@as(?u32, if (c[0] < 3) null else 3), x.r.copied[0]);
        // What it says is from before it is stopped, which is done all the same.
        try testing.expectEqual(0x77, x.r.status[0]);
        try testing.expectEqual(1, x.m.values.get(.f32_cntl) & 1);
        try testing.expectEqual(0, x.m.values.get(.ring) & 1);
    }
}

test "a copy that is not right" {
    // Before the copy, its first and last byte, behind it, in what it was made from, at the area's ends.
    for ([_]usize{ 0x20_ffff, 0x21_0000, 0x30_ffff, 0x31_0000, 0x10_0000, 0x1f_ffff, 0x3f_ffff }) |at| {
        var x: Run = try .init();
        defer x.deinit();
        x.m.broken = at;
        try testing.expectError(error.CopyWrong, x.go());
        try testing.expectEqual(1, x.r.wrong);
        try testing.expectEqual(at & ~@as(usize, 3), x.r.first);
        try testing.expectEqual(null, x.r.copied[1]);
    }
    var y: Run = try .init();
    defer y.deinit();
    y.m.broken_memory = true;
    try testing.expectError(error.MemoryWrong, y.go());
    // Nothing was told to the engine.
    try testing.expectEqual(0x81, y.m.values.get(.f32_cntl));
}

test "where the registers are" {
    var made: discovery.Made = .init(&discovery.navi24);
    var room: [64]discovery.Part = undefined;
    const n = try numbers(try discovery.parse(&made.bytes, &room));
    // By hand, from gc_10_3_0_offset.h, and 0x1260 from the list of the card of `weak-agent`.
    for ([_]struct { Name, u32 }{
        .{ .agp_base, 0x2960 },        .{ .agp_first, 0x295f },  .{ .agp_last, 0x295e },    .{ .system_first, 0x2961 }, .{ .system_last, 0x2962 },
        .{ .tlb, 0x2963 },             .{ .fault, 0x2828 },      .{ .l2, 0x281c },          .{ .l2_2, 0x281d },         .{ .l2_3, 0x281e },
        .{ .l2_4, 0x2834 },            .{ .l2_5, 0x283c },       .{ .context, 0x285c },     .{ .reset, 0x2008 },        .{ .cntl, 0x127c },
        .{ .f32_cntl, 0x128a },        .{ .status, 0x1285 },     .{ .status1, 0x1286 },     .{ .semaphore, 0x1281 },    .{ .utcl1, 0x129c },
        .{ .utcl1_page, 0x12a8 },      .{ .utcl1_read, 0x129e }, .{ .utcl1_write, 0x129f }, .{ .ring, 0x12e0 },         .{ .ring_low, 0x12e1 },
        .{ .ring_high, 0x12e2 },       .{ .read_low, 0x12e3 },   .{ .read_high, 0x12e4 },   .{ .written_low, 0x12e5 },  .{ .written_high, 0x12e6 },
        .{ .poll, 0x12e7 },            .{ .said_high, 0x12e8 },  .{ .said_low, 0x12e9 },    .{ .indirect, 0x12ea },     .{ .doorbell, 0x12f2 },
        .{ .doorbell_offset, 0x130b }, .{ .poll_high, 0x1312 },  .{ .poll_low, 0x1313 },    .{ .minor, 0x1315 },
    }) |c| try testing.expectEqual(c[1], n.get(c[0]));
}

// SPDX-License-Identifier: BSD-2-Clause AND MIT
//
// M18 steps 4 and 5: starting the card's security processor, and by it the card's engines. Its
// boot loader is given AMD's firmware, piece by piece, by way of the card's memory; then its
// system runs, takes commands from a ring, and says how much memory it wants for itself. It
// gets that, and by one command each the firmware of the power controller and the engines;
// the last command has the engines take theirs.
//
// The registers, what is written to them, and the order follow Linux's amdgpu driver, v7.3
// (drivers/gpu/drm/amd/amdgpu: psp_v11_0.c, amdgpu_psp.c, psp_gfx_if.h, amdgpu_ucode.h,
// mmhub_v2_0.c, gfxhub_v2_1.c, gfx_v10_0.c, hdp_v5_0.c, amdgpu_hdp.c, nbio_v2_3.c and
// amdgpu_ttm.c; include/asic_reg: mp_11_0, mmhub_2_0_0, gc_10_3_0, hdp_5_0_0 and nbio_2_3), which has this licence (MIT):
//
// Copyright 2016, 2017, 2018, 2019, 2020, 2023 Advanced Micro Devices, Inc.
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
// Differences from Linux: the firmware is handed over in the card's own memory, where Linux
// by default has the card fetch it from the machine's (it can do it this way too). So what
// was written has to be flushed first, and no page tables are needed. And the memory's second
// training is here, but no real card is given it: see main.zig.
//
// Everything reaches the card through an Io, a type with
//     fn read(self, register: u32) u32
//     fn write(self, register: u32, v: u32) !void
//     fn area(self, at: u64, len: usize) ![*]align(4096) volatile u8     the card's memory
//     fn wait(self) void                                              about a millisecond
//     fn say(self, comptime fmt, args) void                           a line for the screen
//     fn settle(self) void                                            time to read it
// Every wait has an end. Has host tests, with a model of a card.

const std = @import("std");
const card = @import("card.zig");
const discovery = @import("discovery.zig");
const firmware = @import("firmware.zig");
const state = @import("state.zig");
const vbios = @import("vbios.zig");

const mib = 1 << 20;

const Name = enum {
    /// The boot loader's: a command, and bit 31 when it is ready for one (C2PMSG_35); where
    /// in the card's addresses, in MiB (36); not 0 once the system runs (81).
    boot,
    boot_place,
    alive,
    /// The system's: a command about rings, bit 31 as above (64); how far the ring is
    /// written, in words (67); the ring's address and size (69 to 71).
    ring,
    ring_written,
    ring_low,
    ring_high,
    ring_size,
    /// The hub by which it reaches the card's memory.
    agp_base,
    agp_first,
    agp_last,
    system_first,
    system_last,
    tlb,
    fault,
    /// The same of the hub by which the engines reach it; and where that memory is in the
    /// machine's own addresses, in pieces of 16 MiB.
    gc_agp_base,
    gc_agp_first,
    gc_agp_last,
    gc_system_first,
    gc_system_last,
    gc_tlb,
    gc_fault,
    gc_offset,
    /// Not 0: the graphics engine is busy. And bit 31: the engines have their firmware.
    cp_busy,
    booted,
    /// The way from BAR 0 to the card's memory: written, what was written before is there;
    /// written, what is read after is fresh.
    flush,
    invalidate,
    hdp,
    enabled,
};

const nbif = 108;
const hdp = 41;

const registers = std.EnumArray(Name, state.Register).init(.{
    .boot = .{ .part = state.mp0, .base = 0, .number = 0x63 },
    .boot_place = .{ .part = state.mp0, .base = 0, .number = 0x64 },
    .alive = .{ .part = state.mp0, .base = 0, .number = 0x91 },
    .ring = .{ .part = state.mp0, .base = 0, .number = 0x80 },
    .ring_written = .{ .part = state.mp0, .base = 0, .number = 0x83 },
    .ring_low = .{ .part = state.mp0, .base = 0, .number = 0x85 },
    .ring_high = .{ .part = state.mp0, .base = 0, .number = 0x86 },
    .ring_size = .{ .part = state.mp0, .base = 0, .number = 0x87 },
    .agp_base = .{ .part = state.mmhub, .base = 0, .number = 0x870 },
    .agp_first = .{ .part = state.mmhub, .base = 0, .number = 0x86f },
    .agp_last = .{ .part = state.mmhub, .base = 0, .number = 0x86e },
    .system_first = .{ .part = state.mmhub, .base = 0, .number = 0x871 },
    .system_last = .{ .part = state.mmhub, .base = 0, .number = 0x872 },
    .tlb = .{ .part = state.mmhub, .base = 0, .number = 0x873 },
    .fault = .{ .part = state.mmhub, .base = 0, .number = 0x68c },
    .gc_agp_base = .{ .part = discovery.gc, .base = 0, .number = 0x1700 },
    .gc_agp_first = .{ .part = discovery.gc, .base = 0, .number = 0x16ff },
    .gc_agp_last = .{ .part = discovery.gc, .base = 0, .number = 0x16fe },
    .gc_system_first = .{ .part = discovery.gc, .base = 0, .number = 0x1701 },
    .gc_system_last = .{ .part = discovery.gc, .base = 0, .number = 0x1702 },
    .gc_tlb = .{ .part = discovery.gc, .base = 0, .number = 0x1703 },
    .gc_fault = .{ .part = discovery.gc, .base = 0, .number = 0x15c8 },
    .gc_offset = .{ .part = discovery.gc, .base = 0, .number = 0x16e7 },
    .cp_busy = .{ .part = discovery.gc, .base = 0, .number = 0xf40 },
    .booted = .{ .part = discovery.gc, .base = 1, .number = 0x4e8d },
    .flush = .{ .part = nbif, .base = 2, .number = 0xf7 },
    .invalidate = .{ .part = hdp, .base = 0, .number = 0xd1 },
    .hdp = .{ .part = hdp, .base = 0, .number = 0xd3 },
    .enabled = .{ .part = nbif, .base = 2, .number = 0xff },
});

pub const Numbers = std.EnumArray(Name, u32);

pub fn numbers(parts: []const discovery.Part) state.Error!Numbers {
    var n: Numbers = .initUndefined();
    for (std.enums.values(Name)) |name| n.set(name, try state.numberOf(parts, registers.get(name)));
    return n;
}

/// The pieces, in the order they are handed over.
pub const Pieces = struct {
    kdb: []const u8,
    spl: []const u8,
    sys: []const u8,
    sos: []const u8,
    /// Not started: what the first command is about.
    toc: []const u8,
    /// The power controller's.
    smc: []const u8,
    /// The engines', as in `engines`.
    engines: []const []const u8,
};

pub const Engine = struct { file: firmware.Kind, name: firmware.Name, type: u32 };

const type_smc = 18;

/// What the engines need, by the security processor's number for it, in Linux's order. Not here:
/// the tables of `mec` and `mec2`, which Linux leaves out too for this card; and what is for
/// video and the display's processor.
pub const engines = [_]Engine{
    .{ .file = .sdma, .name = .sdma, .type = 9 },
    .{ .file = .ce, .name = .ce, .type = 3 },
    .{ .file = .pfp, .name = .pfp, .type = 2 },
    .{ .file = .me, .name = .me, .type = 1 },
    .{ .file = .mec, .name = .mec, .type = 4 },
    .{ .file = .mec2, .name = .mec2, .type = 4 },
    .{ .file = .rlc, .name = .tap_delays, .type = 27 },
    .{ .file = .rlc, .name = .tap_delays_se0, .type = 28 },
    .{ .file = .rlc, .name = .rlc_list_cntl, .type = 22 },
    .{ .file = .rlc, .name = .rlc_list_gpm, .type = 20 },
    .{ .file = .rlc, .name = .rlc_list_srm, .type = 21 },
    .{ .file = .rlc, .name = .rlc_iram, .type = 26 },
    .{ .file = .rlc, .name = .rlc_dram, .type = 48 },
    .{ .file = .rlc, .name = .rlc, .type = 8 },
};

const Command = enum(u32) {
    kdb = 0x80000,
    spl = 0x1000_0000,
    sys = 0x10000,
    sos = 0x20000,
    train = 0x100000,
};

/// By the ring.
const Request = enum(u32) {
    protect = 0x5,
    load = 0x6,
    contents = 0x20,
    start_engines = 0x21,
};

/// Where things are in the card's memory, from its start.
pub const Plan = struct {
    /// The memory's.
    size: u64,
    /// What the training overwrites, at the memory's start; the screen is in it.
    trampled: usize,
    /// For the firmware, 1 MiB; then a page each for the ring, the fence, and the command.
    work: u64,
    /// For the training's result, if it is to be done.
    training: ?u64,
    /// The training's own mark, from which one sees that it was done.
    mark: u64,
    /// For the security processor's system alone, once it is given it; it ends before `top`.
    protected: u64,
    top: u64,

    pub const work_len = 2 * mib;
    pub const usual_trampled = 32 * mib;
    pub const usual_tail = 32 * mib;

    /// `size` is the memory's. `tail`: how far before its end the protected part starts. The usual
    /// one gives the place that Linux takes on the card of `weak-agent`.
    pub fn of(size: u64, n: vbios.Needs, trampled: usize, tail: usize) error{NoRoom}!Plan {
        // Linux keeps at least this for the firmware.
        const reserved = @max(n.reserved, 64 << 10);
        const work = size / 2 & ~@as(u64, mib - 1);
        if (work < trampled or size < reserved + 2 * mib) return error.NoRoom;
        const training = std.mem.alignForward(u64, size - reserved - mib, mib);
        if (training < work + work_len or size < training + 0x1000 + reserved) return error.NoRoom;
        if (size < tail) return error.NoRoom;
        const protected = (size - tail) & ~@as(u64, mib - 1);
        if (protected < work + work_len or training <= protected) return error.NoRoom;
        return .{ .size = size, .trampled = trampled, .work = work, .training = if (n.training) training else null, .mark = size - 0x8000, .protected = protected, .top = training };
    }
};

pub const Error = error{
    /// Its system runs already: only a reset helps.
    RunsAlready,
    BootLoaderNotReady,
    /// The card's memory does not hold what is written to it.
    MemoryWrong,
    TrainingUnanswered,
    /// The boot loader did not say that it took the piece.
    PieceRefused,
    PieceTooLong,
    SystemSilent,
    RingRefused,
    CommandUnanswered,
    CommandFailed,
    /// The system wants more memory than there is for it, or an odd size.
    WantsTooMuch,
    /// The engines did not take their firmware.
    EnginesSilent,
};

/// What came of it, to be printed last, whatever happened.
pub const Report = struct {
    /// The last thing begun.
    stage: []const u8 = "nothing",
    trained: ?u32 = null,
    /// What the boot loader said after each piece, and how many of them it took.
    said: [4]u32 = @splat(0),
    taken: usize = 0,
    alive: u32 = 0,
    ring: u32 = 0,
    fence: u32 = 0,
    status: u32 = 0,
    /// How much memory the system wants for the rest of the firmware.
    wants: u32 = 0,
    fault: u32 = 0,
    /// Commands by the ring; pieces of firmware given by them, and how many of these got a status
    /// that is not 0.
    sent: u32 = 0,
    loaded: usize = 0,
    complaints: usize = 0,
    /// After how many milliseconds the engines had theirs, and the registers that say so.
    engines: ?u32 = null,
    busy: u32 = 0,
    booted: u32 = 0,
    gc_fault: u32 = 0,
};

const mask_all = 0x8000_ffff;
const ready = 0x8000_0000;

const Words = [*]align(4096) volatile u64;

fn Session(comptime Io: type) type {
    return struct {
        io: Io,
        n: *const Numbers,
        plan: Plan,
        /// Where the card's memory is in its own addresses.
        memory: state.Memory,
        work: [*]align(4096) volatile u8,
        r: *Report,

        const Self = @This();

        fn get(s: Self, name: Name) u32 {
            return s.io.read(s.n.get(name));
        }

        fn set(s: Self, name: Name, v: u32) !void {
            try s.io.write(s.n.get(name), v);
        }

        fn begin(s: Self, stage: []const u8) void {
            s.r.stage = stage;
            s.io.say("{s}\n", .{stage});
        }

        /// What was written to the card's memory is there for the card.
        fn flush(s: Self) !void {
            try s.set(.flush, 0);
            // Any read, so that the write has arrived.
            _ = s.io.read(card.register.memory_size);
        }

        /// What is read next is what the card has there.
        fn invalidate(s: Self) !void {
            try s.set(.invalidate, 1);
            _ = s.get(.invalidate);
        }

        /// Until the register is `want` in the bits of `mask`; null: not in time.
        fn until(s: Self, name: Name, mask: u32, want: u32, ms: u32) ?u32 {
            var waited: u32 = 0;
            while (true) : (waited += 1) {
                if (s.get(name) & mask == want) return waited;
                if (waited == ms) return null;
                s.io.wait();
            }
        }

        /// Like Linux: there might be an issue with the handshake that needs it.
        fn delay(s: Self) void {
            for (0..20) |_| s.io.wait();
        }

        fn addressOf(s: Self, at: u64) u64 {
            return s.memory.base + s.plan.work + at;
        }

        /// The first MiB: the piece, and zeros behind it.
        fn put(s: Self, bytes: []const u8) !void {
            if (bytes.len == 0 or mib < bytes.len) return error.PieceTooLong;
            const to: Words = @ptrCast(s.work);
            for (0..mib / 8) |i| {
                var w: [8]u8 = @splat(0);
                const at = 8 * i;
                if (at < bytes.len) {
                    const part = bytes[at..@min(at + 8, bytes.len)];
                    @memcpy(w[0..part.len], part);
                }
                to[i] = @bitCast(w);
            }
            try s.flush();
        }

        fn hub(s: Self) !void {
            const names = [_]Name{
                .agp_base,    .agp_first,    .agp_last,    .system_first,    .system_last,    .tlb,    .hdp,      .enabled,   .fault,
                .gc_agp_base, .gc_agp_first, .gc_agp_last, .gc_system_first, .gc_system_last, .gc_tlb, .gc_fault, .gc_offset, .cp_busy,
                .booted,
            };
            for ([_][]const Name{ names[0..5], names[5..9], names[9..13], names[13..16], names[16..] }) |line| {
                for (line) |name| s.io.say(" {s} {x:0>8}", .{ @tagName(name), s.get(name) });
                s.io.say("\n", .{});
            }
            // The engines' first, as in Linux.
            for ([_][6]Name{
                .{ .gc_agp_base, .gc_agp_first, .gc_agp_last, .gc_system_first, .gc_system_last, .gc_tlb },
                .{ .agp_base, .agp_first, .agp_last, .system_first, .system_last, .tlb },
            }) |r| {
                // Nothing by AGP: its last is before its first.
                try s.set(r[0], 0);
                try s.set(r[1], 0xff_ffff);
                try s.set(r[2], 0);
                // The card's memory, in pieces of 256 KiB, is reached without page tables.
                try s.set(r[3], @intCast(s.memory.base >> 18));
                try s.set(r[4], @intCast((s.memory.base + s.plan.size - 1) >> 18));
                // On; by that range; faults are not passed on; the driver's model; uncached.
                try s.set(r[5], s.get(r[5]) & ~@as(u32, 0x3879) | 0x1 | 3 << 3 | 1 << 6 | 3 << 11);
            }
            try s.set(.hdp, s.get(.hdp) | 1);
            try s.flush();
        }

        /// Whether memory that is to be used holds what is written. It is zeroed.
        fn tryMemory(s: Self, bytes: [*]align(4096) volatile u8, len: usize) !void {
            const p: Words = @ptrCast(bytes);
            const pattern = struct {
                fn of(i: usize) u64 {
                    return (i + 1) *% 0x9e37_79b9_7f4a_7c15;
                }
            };
            for (0..len / 8) |i| p[i] = pattern.of(i);
            try s.flush();
            try s.invalidate();
            for (0..len / 8) |i| if (p[i] != pattern.of(i)) return error.MemoryWrong;
            for (0..len / 8) |i| p[i] = 0;
            try s.flush();
        }

        fn mark(s: Self) ![4]u32 {
            try s.invalidate();
            const p: [*]align(4096) volatile u32 = @ptrCast(try s.io.area(s.plan.mark, 4096));
            return .{ p[0], p[1], p[2], p[3] };
        }

        /// The memory's second stage of training. It overwrites the memory's start, which is
        /// kept in `saved` meanwhile.
        fn train(s: Self, at: u64, saved: []align(32) u8) !void {
            const before = try s.mark();
            s.io.say("the training's mark: {x:0>8} {x:0>8} {x:0>8} {x:0>8}\n", .{ before[0], before[1], before[2], before[3] });
            s.io.say("the picture may break now, for some seconds\n", .{});
            s.io.settle();
            const Line = @Vector(32, u8);
            const p: [*]align(4096) volatile Line = @ptrCast(try s.io.area(0, s.plan.trampled));
            const kept: []Line = @ptrCast(saved[0..s.plan.trampled]);
            try s.flush();
            try s.invalidate();
            for (kept, 0..) |*k, i| k.* = p[i];
            // This place is counted from the memory's start, not in the card's addresses.
            try s.set(.boot_place, @intCast(at >> 20));
            try s.set(.boot, @backingInt(Command.train));
            const took = s.until(.boot, ready, ready, 3000);
            // Also if it did not answer: the screen is there.
            for (kept, 0..) |k, i| p[i] = k;
            try s.flush();
            s.r.trained = took;
            const after = try s.mark();
            s.io.say("trained: {s}, {d} ms, {x:0>8}; the mark: {x:0>8} {x:0>8} {x:0>8} {x:0>8}\n", .{ if (took == null) "no answer" else "done", took orelse 3000, s.get(.boot), after[0], after[1], after[2], after[3] });
            if (took == null) return error.TrainingUnanswered;
        }

        fn hand(s: Self, comptime what: Command, bytes: []const u8) !void {
            s.begin("handing over " ++ @tagName(what));
            if (s.get(.alive) != 0) return error.RunsAlready;
            _ = s.until(.boot, mask_all, ready, 2000) orelse return error.BootLoaderNotReady;
            try s.put(bytes);
            try s.set(.boot_place, @intCast(s.addressOf(0) >> 20));
            try s.set(.boot, @backingInt(what));
            if (what == .sos) {
                s.delay();
                var ms: u32 = 20;
                while (true) : (ms += 1) {
                    s.r.alive = s.get(.alive);
                    if (s.r.alive != 0) break;
                    if (ms == 2000) break;
                    s.io.wait();
                }
                s.r.said[s.r.taken] = s.get(.boot);
                s.io.say("  after {d} ms: {x:0>8}, alive {x:0>8}\n", .{ ms, s.r.said[s.r.taken], s.r.alive });
                if (s.r.alive == 0) return error.SystemSilent;
            } else {
                const took = s.until(.boot, mask_all, ready, 2000);
                s.r.said[s.r.taken] = s.get(.boot);
                s.io.say("  after {d} ms: {x:0>8}\n", .{ took orelse 2000, s.r.said[s.r.taken] });
                if (took == null) return error.PieceRefused;
            }
            s.r.taken += 1;
        }

        const ring_at = mib;
        const fence_at = mib + 0x1000;
        const command_at = mib + 0x2000;
        const ring_len = 0x1000;

        fn ring(s: Self) !void {
            s.begin("making the ring");
            const p: Words = @ptrCast(@alignCast(s.work + ring_at));
            for (0..3 * 0x1000 / 8) |i| p[i] = 0;
            try s.flush();
            const before = s.until(.ring, mask_all, ready, 2000);
            s.r.ring = s.get(.ring);
            if (before == null) return error.RingRefused;
            const at = s.addressOf(ring_at);
            try s.set(.ring_low, @truncate(at));
            try s.set(.ring_high, @intCast(at >> 32));
            try s.set(.ring_size, ring_len);
            // The kernel's ring.
            try s.set(.ring, 2 << 16);
            s.delay();
            const took = s.until(.ring, mask_all, ready, 2000);
            s.r.ring = s.get(.ring);
            s.io.say("  after {d} ms: {x:0>8}\n", .{ if (took) |ms| ms + 20 else 2020, s.r.ring });
            if (took == null) return error.RingRefused;
        }

        const Answer = struct { ms: u32, status: u32, at: u64, wants: u32 };

        /// One command by the ring. Its status is for the caller to judge.
        fn send(s: Self, what: Request, words: []const u32) !Answer {
            const command: [*]align(4096) volatile u32 = @ptrCast(@alignCast(s.work + command_at));
            for (0..1024 / 4) |i| command[i] = 0;
            command[2] = @backingInt(what);
            for (words, 7..) |w, i| command[i] = w;

            // A frame of 16 words, where the ring is written next.
            const written = s.get(.ring_written);
            if (ring_len / 4 - 16 < written or written % 16 != 0) return error.RingRefused;
            const frame: [*]volatile u32 = @ptrCast(@alignCast(s.work + ring_at + 4 * @as(usize, written)));
            const value = s.r.sent + 1;
            for ([16]u32{
                @truncate(s.addressOf(command_at)), @intCast(s.addressOf(command_at) >> 32), 0,
                @truncate(s.addressOf(fence_at)),   @intCast(s.addressOf(fence_at) >> 32),   value,
                0,                                  0,                                       0,
                0,                                  0,                                       0,
                0,                                  0,                                       0,
                0,
            }, 0..) |w, i| frame[i] = w;
            try s.flush();
            try s.set(.ring_written, (written + 16) % (ring_len / 4));
            s.r.sent = value;

            const fence: *volatile u32 = @ptrCast(@alignCast(s.work + fence_at));
            var ms: u32 = 0;
            while (true) : (ms += 1) {
                try s.invalidate();
                s.r.fence = fence.*;
                if (s.r.fence == value or ms == 2000) break;
                s.io.wait();
            }
            s.r.status = command[864 / 4];
            const answer: Answer = .{
                .ms = ms,
                .status = s.r.status,
                .at = @as(u64, command[864 / 4 + 3]) << 32 | command[864 / 4 + 2],
                .wants = command[864 / 4 + 4],
            };
            if (s.r.fence != value) {
                s.io.say("  no answer after {d} ms: fence {x}, status {x:0>8}\n", .{ ms, s.r.fence, s.r.status });
                return error.CommandUnanswered;
            }
            return answer;
        }

        /// Have the system read the table of contents, and say how much memory all that is in it
        /// needs. Linux's first command too.
        fn ask(s: Self, toc: []const u8) !void {
            s.begin("asking how much memory the firmware needs");
            try s.put(toc);
            const at = s.addressOf(0);
            const a = try s.send(.contents, &.{ @truncate(at), @intCast(at >> 32), @intCast(toc.len) });
            s.io.say("  after {d} ms: status {x:0>8}, 0x{x} bytes\n", .{ a.ms, a.status, a.wants });
            // Linux only warns of a status that is not 0. Here the size has to be there.
            if (a.status != 0 or a.wants == 0) return error.CommandFailed;
            s.r.wants = a.wants;
        }

        /// Give the system that memory. From then on it is for nobody else.
        fn protect(s: Self) !void {
            s.begin("giving the security processor its memory");
            const len = s.r.wants;
            if (len % 0x1000 != 0 or s.plan.top - s.plan.protected < len) return error.WantsTooMuch;
            try s.tryMemory(try s.io.area(s.plan.protected, len), len);
            const at = s.memory.base + s.plan.protected;
            const physical = (@as(u64, s.get(.gc_offset)) << 24) + s.plan.protected;
            s.io.settle();
            // Bit 1: both addresses are given.
            const a = try s.send(.protect, &.{ @truncate(at), @intCast(at >> 32), len, 1 << 1, @truncate(physical), @intCast(physical >> 32) });
            s.io.say("  0x{x} bytes at 0x{x}, 0x{x}, after {d} ms: status {x:0>8}\n", .{ len, at, physical, a.ms, a.status });
            if (a.status != 0) return error.CommandFailed;
        }

        /// A piece of firmware for something else on the card. Linux goes on if the status is not 0, as
        /// some versions of the system do not write it; so what counts is whether the engines start.
        fn load(s: Self, name: []const u8, kind: u32, bytes: []const u8) !void {
            try s.put(bytes);
            const at = s.addressOf(0);
            const a = try s.send(.load, &.{ @truncate(at), @intCast(at >> 32), @intCast(bytes.len), kind });
            s.r.loaded += 1;
            if (a.status != 0) s.r.complaints += 1;
            s.io.say("  {s}, 0x{x} bytes, after {d} ms: status {x:0>8}, at 0x{x}\n", .{ name, bytes.len, a.ms, a.status, a.at });
        }

        fn startEngines(s: Self) !void {
            s.begin("starting the engines; the picture may go");
            s.io.settle();
            const a = try s.send(.start_engines, &.{});
            if (a.status != 0) s.r.complaints += 1;
            s.io.say("  after {d} ms: status {x:0>8}\n", .{ a.ms, a.status });
            // Linux waits 100 ms, and later.
            var ms: u32 = 0;
            while (true) : (ms += 1) {
                s.r.busy = s.get(.cp_busy);
                s.r.booted = s.get(.booted);
                if (s.r.busy == 0 and s.r.booted & 1 << 31 != 0) break;
                if (ms == 2000) return error.EnginesSilent;
                s.io.wait();
            }
            s.r.engines = ms;
        }
    };
}

/// Start it. `saved` is as long as what the training overwrites, or empty if there is none.
pub fn start(io: anytype, n: *const Numbers, plan: Plan, memory: state.Memory, pieces: Pieces, saved: []align(32) u8, r: *Report) !void {
    var s: Session(@TypeOf(io)) = .{ .io = io, .n = n, .plan = plan, .memory = memory, .work = undefined, .r = r };
    // Nothing is written if it is not as after power-on.
    if (s.get(.alive) != 0) return error.RunsAlready;
    if (s.get(.boot) & mask_all != ready) return error.BootLoaderNotReady;
    std.debug.assert(plan.training == null or plan.trampled <= saved.len);
    s.work = try io.area(plan.work, Plan.work_len);
    defer {
        r.fault = s.get(.fault);
        r.gc_fault = s.get(.gc_fault);
    }
    s.begin("setting up the way to the card's memory");
    try s.hub();
    s.begin("trying the memory for the firmware");
    try s.tryMemory(s.work, Plan.work_len);
    if (plan.training) |at| {
        s.begin("training the memory");
        try s.train(at, saved);
    }
    try s.hand(.kdb, pieces.kdb);
    try s.hand(.spl, pieces.spl);
    try s.hand(.sys, pieces.sys);
    try s.hand(.sos, pieces.sos);
    try s.ring();
    try s.ask(pieces.toc);
    // Linux too: the power controller's before the memory is protected, the others' after.
    s.begin("loading the power controller's firmware; the picture may go");
    s.io.settle();
    try s.load("smc", type_smc, pieces.smc);
    try s.protect();
    s.begin("loading the engines' firmware");
    s.io.settle();
    for (engines, pieces.engines) |e, bytes| try s.load(@tagName(e.name), e.type, bytes);
    try s.startEngines();
    r.stage = "all done";
}

// ---- Host tests ----

const testing = std.testing;

/// The card. It has two views of its memory: `near`, what BAR 0 shows, and `far`, what the card
/// itself has. What is written to one gets to the other only by a flush or an invalidation.
const Model = struct {
    const size = 12 * mib;
    const base = 0x80_0000_0000;
    /// What the system wants, and where it is to get it.
    const wanted = mib;
    const protected = 9 * mib;

    near: []align(4096) u8,
    far: []align(4096) u8,
    n: Numbers,
    values: std.EnumArray(Name, u32) = .initFill(0),
    trace: std.ArrayList(struct { Name, u32 }) = .empty,
    /// How often it is asked before the last command is done.
    busy: u32 = 0,
    delay: u32 = 3,
    /// What it says then.
    outcome: u32 = ready,
    waits: u32 = 0,
    settled: u32 = 0,
    want: Pieces,
    taken: u32 = 0,
    trained: u32 = 0,
    failure: ?[]const u8 = null,

    // Faults to be put in.
    /// The command, counted from 0, that is not answered, or badly.
    mute: ?u32 = null,
    bad: ?u32 = null,
    commands: u32 = 0,
    no_ring: bool = false,
    /// The one by the ring that gets no answer, or this status.
    silent: ?u32 = null,
    sour: ?u32 = null,
    status: u32 = 0,
    wants: u32 = wanted,
    no_engines: bool = false,
    stays_busy: bool = false,
    broken_memory: bool = false,
    broken_protected: bool = false,
    sent: u32 = 0,
    loaded: usize = 0,
    is_protected: bool = false,
    started: bool = false,
    /// How long the graphics engine is busy then.
    starting: u32 = 0,
    /// Nothing has changed since the last invalidation, so that another copies nothing: a wait has many.
    quiet: bool = false,

    fn init(parts: []const discovery.Part, want: Pieces) !*Model {
        const a = testing.allocator;
        const m = try a.create(Model);
        m.* = .{ .near = try a.alignedAlloc(u8, .fromByteUnits(4096), size), .far = try a.alignedAlloc(u8, .fromByteUnits(4096), size), .n = try numbers(parts), .want = want };
        for (m.near, 0..) |*b, i| b.* = @truncate(i *% 31 >> 3);
        @memcpy(m.far, m.near);
        m.values.set(.boot, ready);
        m.values.set(.tlb, 0xffff_c786);
        m.values.set(.gc_tlb, 0xffff_c786);
        m.values.set(.gc_offset, 0x12);
        m.values.set(.cp_busy, 0x8000);
        m.values.set(.hdp, 0x20);
        return m;
    }

    fn deinit(m: *Model) void {
        const a = testing.allocator;
        m.trace.deinit(a);
        a.free(m.near);
        a.free(m.far);
        a.destroy(m);
    }

    fn wrong(m: *Model, what: []const u8) void {
        if (m.failure == null) m.failure = what;
    }

    fn nameOf(m: *Model, register: u32) ?Name {
        for (std.enums.values(Name)) |name| if (m.n.get(name) == register) return name;
        return null;
    }

    pub fn read(m: *Model, register: u32) u32 {
        const name = m.nameOf(register) orelse {
            if (register != card.register.memory_size) m.wrong("another register read");
            return size / mib;
        };
        return m.values.get(name);
    }

    pub fn write(m: *Model, register: u32, v: u32) !void {
        const name = m.nameOf(register) orelse return error.TestUnexpectedResult;
        try m.trace.append(testing.allocator, .{ name, v });
        switch (name) {
            .flush => {
                m.quiet = false;
                return @memcpy(m.far, m.near);
            },
            .invalidate => {
                if (m.broken_memory) m.far[@intCast(size / 2 + 5)] ^= 1;
                if (m.broken_protected) m.far[protected + wanted - 1] ^= 1;
                if (!m.quiet) @memcpy(m.near, m.far);
                m.quiet = true;
                return;
            },
            .boot => {
                if (m.values.get(.boot) & mask_all != ready) m.wrong("a command while busy");
                if (m.values.get(.alive) != 0) m.wrong("a command for the boot loader after its end");
            },
            .ring => if (m.values.get(.ring) & mask_all != ready) m.wrong("a ring while busy"),
            else => {},
        }
        m.values.set(name, v);
        switch (name) {
            .boot, .ring => {
                m.outcome = if (m.bad == m.commands) ready | 7 else ready;
                m.busy = if (m.mute == m.commands) std.math.maxInt(u32) else m.delay;
                m.commands += 1;
            },
            .ring_written => {
                m.busy = if (m.silent == m.sent) std.math.maxInt(u32) else m.delay;
            },
            else => {},
        }
        if (name == .boot) m.boot(v);
    }

    fn at(m: *Model, address: u64, len: usize) []u8 {
        m.quiet = false;
        if (address < base or base + size < address + len) {
            m.wrong("an address that is not in the memory");
            return m.far[0..len];
        }
        return m.far[@intCast(address - base)..][0..len];
    }

    fn boot(m: *Model, v: u32) void {
        const place = @as(u64, m.values.get(.boot_place)) << 20;
        m.quiet = false;
        if (v == @backingInt(Command.train)) {
            if (place != 10 * mib) m.wrong("another place for the training");
            m.trained += 1;
            // Gone in both views, so that no flush brings it back.
            @memset(m.far[0..mib], 0xee);
            @memset(m.near[0..mib], 0xee);
            std.mem.writeInt(u32, m.far[size - 0x8000 ..][0..4], 0x5453_4942, .little);
            return;
        }
        const wants = [_]struct { u32, []const u8 }{ .{ 0x80000, m.want.kdb }, .{ 0x1000_0000, m.want.spl }, .{ 0x10000, m.want.sys }, .{ 0x20000, m.want.sos } };
        if (m.taken == wants.len or wants[m.taken][0] != v) return m.wrong("another command");
        const got = m.at(place, mib);
        const want = wants[m.taken][1];
        if (!std.mem.eql(u8, got[0..want.len], want)) m.wrong("another piece");
        if (!std.mem.allEqual(u8, got[want.len..], 0)) m.wrong("something behind the piece");
        m.taken += 1;
    }

    fn done(m: *Model) void {
        const last = m.trace.items;
        var i = last.len;
        while (0 < i) {
            i -= 1;
            switch (last[i][0]) {
                .boot => {
                    if (last[i][1] == @backingInt(Command.sos)) {
                        m.values.set(.alive, 0x1234);
                        if (!m.no_ring) m.values.set(.ring, ready);
                    } else m.values.set(.boot, m.outcome);
                    return;
                },
                .ring => return m.values.set(.ring, m.outcome),
                .ring_written => return m.command(),
                else => {},
            }
        }
    }

    fn command(m: *Model) void {
        const get = struct {
            fn word(b: []const u8, i: usize) u32 {
                return std.mem.readInt(u32, b[4 * i ..][0..4], .little);
            }
            fn long(b: []const u8, i: usize) u64 {
                return @as(u64, word(b, i + 1)) << 32 | word(b, i);
            }
        };
        const k = m.sent;
        m.sent += 1;
        if (m.values.get(.ring_size) != 0x1000 or m.values.get(.ring_written) != 16 * m.sent % 1024) m.wrong("another ring");
        const all = m.at(@as(u64, m.values.get(.ring_high)) << 32 | m.values.get(.ring_low), 0x1000);
        const frame = all[64 * k ..][0..64];
        if (!std.mem.allEqual(u8, frame[24..], 0) or get.word(frame, 2) != 0) m.wrong("more in the ring");
        if (get.word(frame, 5) != m.sent) m.wrong("another number for the fence");
        const c = m.at(get.long(frame, 0), 1024);
        const words: usize = switch (get.word(c, 2)) {
            0x20 => first: {
                if (k != 0 or get.word(c, 9) != m.want.toc.len) m.wrong("another command in the ring");
                m.same(get.long(c, 7), m.want.toc);
                break :first 3;
            },
            0x6 => load: {
                // The power controller's is the only one before the memory is protected.
                if (m.is_protected != (0 < m.loaded) or m.started) m.wrong("a piece at another time");
                const type_of, const bytes = if (m.loaded == 0) .{ @as(u32, 18), m.want.smc } else if (m.loaded <= m.want.engines.len) .{ engines[m.loaded - 1].type, m.want.engines[m.loaded - 1] } else .{ 0, "" };
                if (get.word(c, 9) != bytes.len or get.word(c, 10) != type_of) m.wrong("another piece in the ring");
                m.same(get.long(c, 7), bytes);
                m.loaded += 1;
                break :load 4;
            },
            0x5 => protect: {
                if (m.loaded != 1 or m.is_protected) m.wrong("the memory protected at another time");
                if (get.long(c, 7) != base + protected or get.word(c, 9) != wanted or get.word(c, 10) != 2) m.wrong("other memory protected");
                if (get.long(c, 11) != 0x1200_0000 + protected) m.wrong("another address of the machine's");
                if (!std.mem.allEqual(u8, m.far[protected..][0..wanted], 0)) m.wrong("something in the protected memory");
                m.is_protected = true;
                break :protect 6;
            },
            0x21 => begin: {
                if (m.loaded != 1 + m.want.engines.len or m.started) m.wrong("the engines started at another time");
                m.started = true;
                if (!m.no_engines) m.values.set(.booted, 0x8000_0001);
                m.starting = 5;
                break :begin 0;
            },
            else => 0,
        };
        for (0..256) |i| if (i != 2 and (i < 7 or 7 + words <= i) and get.word(c, i) != 0) m.wrong("more in the command");
        std.mem.writeInt(u32, c[864..868], if (m.sour == k) m.status else 0, .little);
        std.mem.writeInt(u32, c[880..884], if (k == 0) m.wants else 0, .little);
        const fence = m.at(get.long(frame, 3), 4);
        std.mem.writeInt(u32, fence[0..4], get.word(frame, 5), .little);
    }

    /// That there is `want`, and zeros behind it.
    fn same(m: *Model, address: u64, want: []const u8) void {
        const got = m.at(address, mib);
        if (!std.mem.eql(u8, got[0..want.len], want) or !std.mem.allEqual(u8, got[want.len..], 0)) m.wrong("other bytes for a command");
    }

    pub fn area(m: *Model, from: u64, len: usize) ![*]align(4096) volatile u8 {
        if (size < from + len) return error.TestUnexpectedResult;
        return @alignCast(m.near[@intCast(from)..].ptr);
    }

    pub fn wait(m: *Model) void {
        m.waits += 1;
        if (0 < m.starting and !m.stays_busy) {
            m.starting -= 1;
            if (m.starting == 0) m.values.set(.cp_busy, 0);
        }
        if (m.busy == 0 or m.busy == std.math.maxInt(u32)) return;
        m.busy -= 1;
        if (m.busy == 0) m.done();
    }

    pub fn say(_: *Model, comptime fmt: []const u8, args: anytype) void {
        var buf: [256]u8 = undefined;
        _ = std.fmt.bufPrint(&buf, fmt, args) catch unreachable;
    }

    pub fn settle(m: *Model) void {
        m.settled += 1;
    }
};

const example: Pieces = .{ .kdb = "the keys", .spl = "a table, not a multiple of 8", .sys = &(@as([4097]u8, @splat(3))), .sos = "the system", .toc = "contents", .smc = "the power controller", .engines = &.{ "copies", "constants", "packets", "drawing", "computing", "computing too", "delays", "more delays", "a list", "another", "the last list", "code", "data", "what starts them" } };

const Run = struct {
    m: *Model,
    r: Report = .{},
    saved: []align(32) u8,

    fn init() !Run {
        var made: discovery.Made = .init(&discovery.navi24);
        var room: [64]discovery.Part = undefined;
        const saved = try testing.allocator.alignedAlloc(u8, .@"32", mib);
        errdefer testing.allocator.free(saved);
        return .{ .m = try .init(try discovery.parse(&made.bytes, &room), example), .saved = saved };
    }

    fn deinit(x: *Run) void {
        testing.allocator.free(x.saved);
        x.m.deinit();
    }

    fn go(x: *Run, training: bool) !void {
        const plan: Plan = try .of(Model.size, .{ .training = training, .reserved = mib }, mib, 3 * mib);
        const before = try testing.allocator.dupe(u8, x.m.near);
        defer testing.allocator.free(before);
        const result = start(x.m, &x.m.n, plan, .{ .base = Model.base, .end = Model.base + 2 * Model.size }, x.m.want, x.saved, &x.r);
        try testing.expectEqual(null, x.m.failure);
        // Whatever happens, only what the plan has is changed, for both sides, once it is flushed.
        @memcpy(x.m.far, x.m.near);
        for (x.m.far, before, 0..) |b, a, i| {
            if (plan.work <= i and i < plan.work + Plan.work_len) continue;
            if (plan.mark <= i and i < plan.mark + 16) continue;
            if (plan.protected <= i and i < plan.protected + Model.wanted) continue;
            if (a != b) return error.TestUnexpectedResult;
        }
        return result;
    }
};

test "started, in the order that Linux has" {
    var x: Run = try .init();
    defer x.deinit();
    try x.go(true);
    const place = 0x80000 + 6;
    const F = .{ Name.flush, 0 };
    const I = .{ Name.invalidate, 1 };
    const want = [_]struct { Name, u32 }{
        .{ .gc_agp_base, 0 },             .{ .gc_agp_first, 0xff_ffff },   .{ .gc_agp_last, 0 },
        .{ .gc_system_first, 0x20_0000 }, .{ .gc_system_last, 0x20_002f }, .{ .gc_tlb, 0xffff_dfdf },
        .{ .agp_base, 0 },                .{ .agp_first, 0xff_ffff },      .{ .agp_last, 0 },
        .{ .system_first, 0x20_0000 },    .{ .system_last, 0x20_002f },    .{ .tlb, 0xffff_dfdf },
        .{ .hdp, 0x21 },                  F,
        // the memory tried
                                      F,
        I,                                F,
        // the training
                                      I,
        F,                                I,                               .{ .boot_place, 10 },
        .{ .boot, 0x100000 },             F,                               I,
        F,                                .{ .boot_place, place },         .{ .boot, 0x80000 },
        F,                                .{ .boot_place, place },         .{ .boot, 0x1000_0000 },
        F,                                .{ .boot_place, place },         .{ .boot, 0x10000 },
        F,                                .{ .boot_place, place },         .{ .boot, 0x20000 },
        // the ring
        F,                                .{ .ring_low, 0x70_0000 },       .{ .ring_high, 0x80 },
        .{ .ring_size, 0x1000 },          .{ .ring, 0x20000 },
        // the command: its text, then all of it
                    F,
        F,                                .{ .ring_written, 16 },          I,
        I,                                I,                               I,
        // the power controller's
        F,                                F,                               .{ .ring_written, 32 },
        I,                                I,                               I,
        I,
        // the memory to be protected is tried, and given away
                                       F,                               I,
        F,                                F,                               .{ .ring_written, 48 },
        I,                                I,                               I,
        I,
    };
    const got = x.m.trace.items;
    const n = want.len;
    try testing.expectEqualSlices(struct { Name, u32 }, &want, @ptrCast(got[0..n]));
    // Then the engines': as the power controller's. At the end there is no text.
    for (0..engines.len) |i| {
        const w = [_]struct { Name, u32 }{ F, F, .{ .ring_written, @intCast(16 * (4 + i)) }, I, I, I, I };
        try testing.expectEqualSlices(struct { Name, u32 }, &w, @ptrCast(got[n + 7 * i ..][0..7]));
    }
    const last = [_]struct { Name, u32 }{ F, .{ .ring_written, 16 * (4 + engines.len) }, I, I, I, I };
    try testing.expectEqualSlices(struct { Name, u32 }, &last, @ptrCast(got[n + 7 * engines.len ..]));
}

test "what comes of it" {
    var x: Run = try .init();
    defer x.deinit();
    try x.go(true);
    try testing.expectEqualStrings("all done", x.r.stage);
    try testing.expectEqual(@as(?u32, 3), x.r.trained);
    try testing.expectEqual([4]u32{ ready, ready, ready, 0x20000 }, x.r.said);
    try testing.expectEqual(4, x.r.taken);
    try testing.expectEqual(0x1234, x.r.alive);
    try testing.expectEqual(ready, x.r.ring);
    try testing.expectEqual(3 + engines.len + 1, x.r.fence);
    try testing.expectEqual(x.r.fence, x.r.sent);
    try testing.expectEqual(Model.wanted, x.r.wants);
    try testing.expectEqual(1 + engines.len, x.r.loaded);
    try testing.expectEqual(0, x.r.complaints);
    try testing.expectEqual(@as(?u32, 5), x.r.engines);
    try testing.expectEqual(0x8000_0001, x.r.booted);
    try testing.expectEqual(0, x.r.busy);
    try testing.expect(x.m.started);
    // Before the training, the power controller's, the protection, the engines', and their start.
    try testing.expectEqual(5, x.m.settled);
    try testing.expectEqual(1, x.m.trained);

    var y: Run = try .init();
    defer y.deinit();
    try y.go(false);
    try testing.expectEqual(null, y.r.trained);
    try testing.expectEqual(0, y.m.trained);
    try testing.expectEqual(4, y.m.taken);
}

test "nothing is written if it is not as after power-on" {
    for ([_]struct { Name, u32, Error }{
        .{ .alive, 1, error.RunsAlready },
        .{ .boot, 0, error.BootLoaderNotReady },
        .{ .boot, 0x8000_0001, error.BootLoaderNotReady },
    }) |c| {
        var x: Run = try .init();
        defer x.deinit();
        x.m.values.set(c[0], c[1]);
        try testing.expectError(c[2], x.go(true));
        try testing.expectEqual(0, x.m.trace.items.len);
    }
}

test "every answer that does not come, or is not right" {
    // The commands: training, four pieces, the ring.
    for ([_]struct { u32, Error, usize }{
        .{ 0, error.TrainingUnanswered, 0 },
        .{ 1, error.PieceRefused, 0 },
        .{ 2, error.PieceRefused, 1 },
        .{ 3, error.PieceRefused, 2 },
        .{ 4, error.SystemSilent, 3 },
        .{ 5, error.RingRefused, 4 },
    }) |c| {
        var x: Run = try .init();
        defer x.deinit();
        x.m.mute = c[0];
        try testing.expectError(c[1], x.go(true));
        try testing.expectEqual(c[2], x.r.taken);
        try testing.expectEqual(c[0] + 1, x.m.commands);
        // It ends soon.
        try testing.expect(x.m.waits < 3100);
        // Slow, but in time.
        var y: Run = try .init();
        defer y.deinit();
        y.m.delay = 1900;
        try y.go(true);
    }
    // Bad news for a piece or the ring. The training's answer has only its bit; the next
    // command then finds that the boot loader is not ready.
    for ([_]struct { u32, Error, usize }{
        .{ 0, error.BootLoaderNotReady, 0 },
        .{ 1, error.PieceRefused, 0 },
        .{ 3, error.PieceRefused, 2 },
        .{ 5, error.RingRefused, 4 },
    }) |c| {
        var x: Run = try .init();
        defer x.deinit();
        x.m.bad = c[0];
        try testing.expectError(c[1], x.go(true));
        try testing.expectEqual(c[2], x.r.taken);
        if (c[0] != 0) try testing.expectEqual(ready | 7, if (c[0] == 5) x.r.ring else x.r.said[c[2]]);
    }
}

test "the ring and its command" {
    const Case = struct { []const u8, Error };
    for ([_]Case{
        .{ "no_ring", error.RingRefused },
        .{ "status", error.CommandFailed },
        .{ "broken_memory", error.MemoryWrong },
        .{ "broken_protected", error.MemoryWrong },
        .{ "no_engines", error.EnginesSilent },
        .{ "stays_busy", error.EnginesSilent },
    }) |c| {
        var x: Run = try .init();
        defer x.deinit();
        inline for (.{ "no_ring", "broken_memory", "broken_protected", "no_engines", "stays_busy" }) |f| if (std.mem.eql(u8, f, c[0])) {
            @field(x.m, f) = true;
        };
        if (std.mem.eql(u8, c[0], "status")) {
            x.m.sour = 0;
            x.m.status = 0xffff_000a;
        }
        try testing.expectError(c[1], x.go(false));
        if (c[1] == error.EnginesSilent) try testing.expectEqual(null, x.r.engines);
    }
    // Nothing, more than there is, a size that is none.
    for ([_]struct { u32, Error }{
        .{ 0, error.CommandFailed },
        .{ Model.wanted + 0x1000, error.WantsTooMuch },
        .{ 0xffff_f000, error.WantsTooMuch },
        .{ Model.wanted - 1, error.WantsTooMuch },
    }) |c| {
        var x: Run = try .init();
        defer x.deinit();
        x.m.wants = c[0];
        try testing.expectError(c[1], x.go(false));
        try testing.expect(!x.m.is_protected);
    }
    // No answer to any of the commands: the last one that was sent is that one.
    for (0..3 + engines.len + 1) |k| {
        var x: Run = try .init();
        defer x.deinit();
        x.m.silent = @intCast(k);
        try testing.expectError(error.CommandUnanswered, x.go(false));
        try testing.expectEqual(k + 1, x.r.sent);
        try testing.expectEqual(k, x.r.fence);
    }
    // A status ends it for the first and for the protection only, as Linux does not mind for the others.
    for (0..3 + engines.len + 1) |k| {
        var x: Run = try .init();
        defer x.deinit();
        x.m.sour = @intCast(k);
        x.m.status = 0xffff_000a;
        if (k == 0 or k == 2) {
            try testing.expectError(error.CommandFailed, x.go(false));
        } else {
            try x.go(false);
            try testing.expectEqual(1, x.r.complaints);
        }
    }
    // Where the ring is said to be written is not believed.
    for ([_]u32{ 8, 1024, 0xffff_fff0 }) |v| {
        var x: Run = try .init();
        defer x.deinit();
        x.m.values.set(.ring_written, v);
        try testing.expectError(error.RingRefused, x.go(false));
    }
}

test "pieces that can't be handed over" {
    const long = try testing.allocator.alloc(u8, mib + 1);
    defer testing.allocator.free(long);
    @memset(long, 9);
    for ([_]usize{ 0, mib + 1 }) |len| {
        var x: Run = try .init();
        defer x.deinit();
        x.m.want.spl = long[0..len];
        try testing.expectError(error.PieceTooLong, x.go(false));
        try testing.expectEqual(1, x.m.taken);
    }
    var x: Run = try .init();
    defer x.deinit();
    x.m.want.spl = long[0..mib];
    try x.go(false);
}

test "where things are put" {
    // The card of `weak-agent`.
    const p: Plan = try .of(4080 << 20, .{ .training = true, .reserved = 3 << 20 }, Plan.usual_trampled, Plan.usual_tail);
    // Where Linux puts it there.
    try testing.expectEqual(0xfd00_0000, p.protected);
    try testing.expectEqual(4076 << 20, p.top);
    try testing.expectEqual(2040 << 20, p.work);
    try testing.expectEqual(4076 << 20, p.training);
    try testing.expectEqual(0xfeff_8000, p.mark);
    try testing.expectEqual(4080 << 20, p.size);
    try testing.expectEqual(null, (try Plan.of(4080 << 20, .{ .training = false, .reserved = 3 << 20 }, Plan.usual_trampled, Plan.usual_tail)).training);
    // At least 64 KiB are the firmware's.
    try testing.expectEqual(4079 << 20, (try Plan.of(4080 << 20, .{ .training = true, .reserved = 0 }, 0, Plan.usual_tail)).training);
    // Too small for all of it, or too much of it taken.
    try testing.expectError(error.NoRoom, Plan.of(62 << 20, .{ .training = true, .reserved = 0 }, Plan.usual_trampled, 8 << 20));
    try testing.expectError(error.NoRoom, Plan.of(4080 << 20, .{ .training = true, .reserved = 2039 << 20 }, Plan.usual_trampled, Plan.usual_tail));
    try testing.expectError(error.NoRoom, Plan.of(4080 << 20, .{ .training = true, .reserved = 1 << 40 }, Plan.usual_trampled, Plan.usual_tail));
    // The protected part behind what the BIOS keeps, in what is worked with, or before the start.
    for ([_]usize{ 3 << 20, 2039 << 20, 4081 << 20 }) |tail| {
        try testing.expectError(error.NoRoom, Plan.of(4080 << 20, .{ .training = false, .reserved = 3 << 20 }, Plan.usual_trampled, tail));
    }
    _ = try Plan.of(4080 << 20, .{ .training = false, .reserved = 3 << 20 }, Plan.usual_trampled, 2038 << 20);
}

test "what the engines get" {
    // By hand from Linux: the order from enum AMDGPU_UCODE_ID, the numbers from enum psp_gfx_fw_type.
    const want = "sdma 9, ce 3, pfp 2, me 1, mec 4, mec2 4, tap_delays 27, tap_delays_se0 28, rlc_list_cntl 22, " ++
        "rlc_list_gpm 20, rlc_list_srm 21, rlc_iram 26, rlc_dram 48, rlc 8, ";
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    for (engines) |e| try w.print("{t} {d}, ", .{ e.name, e.type });
    try testing.expectEqualStrings(want, w.buffered());
}

test "where the registers are" {
    var made: discovery.Made = .init(&discovery.navi24);
    var room: [64]discovery.Part = undefined;
    const n = try numbers(try discovery.parse(&made.bytes, &room));
    // By hand, from the bases in the list of the card of `weak-agent`.
    for ([_]struct { Name, u32 }{
        .{ .boot, 0x16063 },          .{ .boot_place, 0x16064 },  .{ .alive, 0x16091 },      .{ .ring, 0x16080 },
        .{ .ring_written, 0x16083 },  .{ .ring_low, 0x16085 },    .{ .ring_high, 0x16086 },  .{ .ring_size, 0x16087 },
        .{ .agp_base, 0x1a870 },      .{ .agp_first, 0x1a86f },   .{ .agp_last, 0x1a86e },   .{ .system_first, 0x1a871 },
        .{ .system_last, 0x1a872 },   .{ .tlb, 0x1a873 },         .{ .fault, 0x1a68c },      .{ .flush, 0xe17 },
        .{ .gc_agp_base, 0x2960 },    .{ .gc_agp_first, 0x295f }, .{ .gc_agp_last, 0x295e }, .{ .gc_system_first, 0x2961 },
        .{ .gc_system_last, 0x2962 }, .{ .gc_tlb, 0x2963 },       .{ .gc_fault, 0x2828 },    .{ .gc_offset, 0x2947 },
        .{ .cp_busy, 0x21a0 },        .{ .booted, 0xee8d },       .{ .enabled, 0xe1f },      .{ .invalidate, 0xf20 + 0xd1 },
        .{ .hdp, 0xf20 + 0xd3 },
    }) |w| try testing.expectEqual(w[1], n.get(w[0]));
}

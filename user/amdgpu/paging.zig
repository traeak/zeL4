// SPDX-License-Identifier: BSD-2-Clause AND MIT
//
// M19 step 1: the card's page tables. The card gets a space of its own, whose tables lie in its memory,
// and the copy engine (sdma.zig) works in it: on pages that are scattered, on one whose place changes,
// and on two that it may not write to, which has to be reported and to change nothing.
//
// The registers, their order, and the entries follow Linux's amdgpu driver, v7.3
// (drivers/gpu/drm/amd/amdgpu: gfxhub_v2_1.c, gmc_v10_0.c, amdgpu_vm.h and amdgpu_vm_pt.c; include/asic_reg:
// gc_10_3_0), which has this licence (MIT):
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
// Unlike there, one space is used of the sixteen, and what goes wrong ends in the card's memory, not
// in the machine's. Has host tests.

const std = @import("std");
const discovery = @import("discovery.zig");
const sdma = @import("sdma.zig");
const state = @import("state.zig");

const mib = 1 << 20;
const page_len = 4096;

const Name = enum {
    /// The hub's cache; as in sdma.zig.
    l2,
    /// Where an access goes that has no other place: in general, and after a fault.
    nowhere_low,
    nowhere_high,
    spare_low,
    spare_high,
    /// Bit 0 clears what the next three say.
    fault_cntl,
    fault_cntl2,
    fault,
    fault_low,
    fault_high,
    /// Addresses that space 1 would take as they are: from, to, and what is added.
    same_from_low,
    same_from_high,
    same_to_low,
    same_to_high,
    same_offset_low,
    same_offset_high,
    /// Space 1: its settings, its first table, and its first and last page.
    context,
    base_low,
    base_high,
    start_low,
    start_high,
    end_low,
    end_high,
    /// To forget old entries: of which addresses, the request, and which spaces it was done for.
    range_low,
    range_high,
    forget,
    forgot,
};

fn gc(number: u32) state.Register {
    return .{ .part = discovery.gc, .base = 0, .number = number };
}

const registers = std.EnumArray(Name, state.Register).init(.{
    .l2 = gc(0x15bc),
    .nowhere_low = gc(0x16e8),
    .nowhere_high = gc(0x16e9),
    .spare_low = gc(0x15cb),
    .spare_high = gc(0x15cc),
    .fault_cntl = gc(0x15c4),
    .fault_cntl2 = gc(0x15c5),
    .fault = gc(0x15c8),
    .fault_low = gc(0x15c9),
    .fault_high = gc(0x15ca),
    .same_from_low = gc(0x15ce),
    .same_from_high = gc(0x15cf),
    .same_to_low = gc(0x15d0),
    .same_to_high = gc(0x15d1),
    .same_offset_low = gc(0x15d2),
    .same_offset_high = gc(0x15d3),
    .context = gc(0x15fd),
    .base_low = gc(0x1669),
    .base_high = gc(0x166a),
    .start_low = gc(0x1689),
    .start_high = gc(0x168a),
    .end_low = gc(0x16a9),
    .end_high = gc(0x16aa),
    .range_low = gc(0x1665),
    .range_high = gc(0x1666),
    .forget = gc(0x1630),
    .forgot = gc(0x1642),
});

pub const Numbers = std.EnumArray(Name, u32);

pub fn numbers(parts: []const discovery.Part) state.Error!Numbers {
    var n: Numbers = .initUndefined();
    for (std.enums.values(Name)) |name| n.set(name, try state.numberOf(parts, registers.get(name)));
    return n;
}

/// An entry: these, and the address of a table or a page in the card's memory, from its start.
pub const Entry = struct {
    pub const valid = 1 << 0;
    pub const executable = 1 << 4;
    pub const readable = 1 << 5;
    pub const writable = 1 << 6;
    /// It does not stay in the card's caches.
    pub const uncached = 3 << 48;
    const address = 0xffff_ffff_f000;
};

/// Tables of four levels with 512 entries each, for addresses of 48 bits. The first one is the first page.
pub const Tables = struct {
    entries: [*]volatile u64,
    /// Where they are, from the start of the card's memory, and for how many there is room.
    at: u64,
    room: usize,
    used: usize = 0,

    pub const Bad = error{ TablesFull, TablesWrong };

    pub fn init(entries: [*]volatile u64, at: u64, room: usize) Tables {
        for (0..512 * room) |i| entries[i] = 0;
        return .{ .entries = entries, .at = at, .room = room, .used = 1 };
    }

    /// The entry for the page at `va`; tables on the way to it are made.
    pub fn entry(t: *Tables, va: u64) Bad!*volatile u64 {
        var table: usize = 0;
        for ([_]u6{ 39, 30, 21 }) |shift| {
            const e = &t.entries[512 * table + (va >> shift & 511)];
            if (e.* == 0) {
                if (t.used == t.room) return error.TablesFull;
                // Linux has this bit in entries for no page, because of the order in which faults are found.
                if (shift == 21) for (0..512) |i| {
                    t.entries[512 * t.used + i] = Entry.executable;
                };
                e.* = t.at + page_len * t.used | Entry.valid;
                t.used += 1;
            }
            const to = e.* & Entry.address;
            if (to < t.at + page_len or t.at + page_len * t.used <= to) return error.TablesWrong;
            table = @intCast((to - t.at) / page_len);
        }
        return &t.entries[512 * table + (va >> 12 & 511)];
    }

    pub fn map(t: *Tables, va: u64, to: u64, flags: u64) Bad!void {
        (try t.entry(va)).* = to | flags | Entry.valid;
    }
};

pub const Error = Tables.Bad || error{
    MemoryWrong,
    /// The card did not say that it forgot the old entries.
    ForgetUnanswered,
    /// The engine did not get through commands that do nothing, by the tables.
    CommandsUnanswered,
    CopyUnanswered,
    /// A copy is not what it was made from, or something else was written.
    CopyWrong,
    /// A page was written to that must not be, and the card did not say so.
    FaultUnreported,
    /// It said so of another space or address.
    FaultWrong,
    /// That changed something.
    FaultHarmful,
};

pub const Fault = struct {
    tried: bool = false,
    /// How long the engine took for the commands; null: it did not get over them.
    ms: ?u32 = null,
    status: u32 = 0,
    at: u64 = 0,
    /// Reported only with the interrupts on.
    late: bool = false,
};

pub const Report = struct {
    stage: []const u8 = "nothing",
    tables: usize = 0,
    /// The tables, if the space is still on.
    open: ?Tables = null,
    /// How long commands took that do nothing.
    nothing: ?u32 = null,
    copied: [ops.len]?u32 = @splat(null),
    faults: [2]Fault = @splat(.{}),
    /// Words of the page for what goes nowhere that changed.
    spare: usize = 0,
    /// As in sdma.zig.
    compared: usize = 0,
    wrong: usize = 0,
    first: usize = 0,
};

/// What it needs of the card's memory.
pub const area_len = 4 * mib;

const tables_at = 0;
const tables_room = 32;
const commands_at = 0x2_0000;
const spare_at = 0x2_1000;
const data_at = mib;
/// All of these are compared.
const frames = (area_len - data_at) / page_len;

const space = 1;

/// Pages have a number each, and lie scattered: number `n` is in this frame.
fn frameOf(n: usize) usize {
    return n * 269 % frames;
}

const back = back: {
    @setEvalBranchQuota(10_000);
    for (0..frames) |x| if (269 * x % frames == 1) break :back x;
    unreachable;
};

fn numberAt(frame: usize) usize {
    return frame * back % frames;
}

fn frameAt(n: usize) usize {
    return data_at + page_len * frameOf(n);
}

/// Both ranges go over an end: of what a table of the third level has, and of the second.
const source_va = 0x1234_4000_0000 - 128 * page_len;
const target_va = 0x2100_0000_0000 - 128 * page_len;
const commands_va = 0x1234_4010_0000;
const read_only_va = 0x1234_4011_0000;
const missing_va = 0x1234_4012_0000;
const moving_va = 0x1234_4013_0000;

/// The numbers of their pages.
const source = 0;
const target = 256;
const read_only = 512;
const moving = [_]usize{ 513, 514 };

const Op = struct {
    from_va: u64,
    to_va: u64,
    len: usize,
    /// The same, counted in bytes by the pages' numbers.
    from: usize,
    to: usize,
};

const ops = [_]Op{
    .{ .from_va = source_va, .to_va = target_va, .len = 256 * page_len, .from = source, .to = target * page_len },
    // Not of whole pages, nor at the start of any.
    .{ .from_va = source_va + 0x7_0004, .to_va = target_va + 0x7_8ffc, .len = 0x1_2344, .from = 0x7_0004, .to = target * page_len + 0x7_8ffc },
    // To one address, which is another page the second time.
    .{ .from_va = source_va, .to_va = moving_va, .len = page_len, .from = source, .to = moving[0] * page_len },
    .{ .from_va = source_va + page_len, .to_va = moving_va, .len = page_len, .from = page_len, .to = moving[1] * page_len },
};

fn pattern(at: usize) u32 {
    return @truncate((at / 4 + 1) *% 0xd1b5_4a32_d192_ed03 >> 24);
}

/// What is to be at the byte `at`, counted by the pages' numbers, after the first `done` copies.
fn expected(at: usize, done: usize) u32 {
    var i = done;
    while (0 < i) {
        i -= 1;
        if (ops[i].to <= at and at < ops[i].to + ops[i].len) return expected(at - ops[i].to + ops[i].from, i);
    }
    return pattern(at);
}

/// For sdma.start, which runs it with the engine on.
pub fn Paging(comptime Io: type) type {
    return struct {
        io: Io,
        n: *const Numbers,
        /// Where the area is, from the start of the card's memory.
        at: u64,
        r: *Report,
        /// If all is well the space stays on for others, until `close`.
        keep: bool = false,

        const Self = @This();
        const Engine = sdma.Session(Io);

        fn get(p: Self, name: Name) u32 {
            return p.io.read(p.n.get(name));
        }

        fn set(p: Self, name: Name, v: u32) !void {
            try p.io.write(p.n.get(name), v);
        }

        fn change(p: Self, name: Name, mask: u32, v: u32) !void {
            try p.set(name, (p.get(name) & ~mask) | v);
        }

        fn setLong(p: Self, low: Name, high: Name, v: u64) !void {
            try p.set(low, @truncate(v));
            try p.set(high, @intCast(v >> 32));
        }

        fn begin(p: Self, stage: []const u8) void {
            p.r.stage = stage;
            p.io.say("{s}\n", .{stage});
        }

        fn show(p: Self) void {
            const names = std.enums.values(Name);
            for (names, 1..) |name, i| {
                p.io.say(" {s} {x:0>8}", .{ @tagName(name), p.get(name) });
                if (i % 5 == 0 or i == names.len) p.io.say("\n", .{});
            }
        }

        /// In Linux's order.
        fn hub(p: Self) !void {
            const spare = (p.at + spare_at) >> 12;
            // What goes wrong stays in the card's memory. Linux has it go to the machine's.
            try p.change(.l2, 1 << 11, 0);
            try p.setLong(.nowhere_low, .nowhere_high, spare);
            try p.setLong(.spare_low, .spare_high, spare);
            try p.change(.fault_cntl2, 0, 1 << 18);
            // No address is taken as it is: from is after to.
            try p.setLong(.same_from_low, .same_from_high, 0xf_ffff_ffff);
            try p.setLong(.same_to_low, .same_to_high, 0);
            try p.setLong(.same_offset_low, .same_offset_high, 0);
            // On; four levels, of the usual size; no second try after a fault; and each kind of
            // fault goes to the spare page, without an interrupt.
            try p.change(.context, 0x7f_ffff, 0x1 | 3 << 1 | 0x55_5400);
            try p.setLong(.start_low, .start_high, 0);
            try p.setLong(.end_low, .end_high, 0xf_ffff_ffff);
            try p.setLong(.base_low, .base_high, p.at + tables_at | Entry.valid);
            try p.setLong(.range_low, .range_high, 0x1f_ffff_ffff);
            // For all spaces: to the spare page, and the hub does not stop.
            try p.change(.fault_cntl, 0xc000_1ffc, 0x1ffc);
        }

        /// Old entries of the space are not used any more.
        fn forget(p: Self, engine: Engine) !void {
            try engine.flush();
            try p.forgetNow();
        }

        /// The tables have got to the card's memory.
        fn forgetNow(p: Self) !void {
            try p.set(.forget, 1 << space | 0xf8_0000);
            var ms: u32 = 0;
            while (p.get(.forgot) & 1 << space == 0) : (ms += 1) {
                if (ms == 100) return error.ForgetUnanswered;
                p.io.wait();
            }
        }

        fn words(area: [*]align(4096) volatile u8) [*]volatile u32 {
            return @ptrCast(area);
        }

        fn compare(p: Self, engine: Engine, area: [*]align(4096) volatile u8, done: usize) !void {
            try engine.invalidate();
            p.r.compared = 0;
            p.r.wrong = 0;
            for (0..frames) |f| {
                const number = numberAt(f);
                for (0..page_len / 4) |i| {
                    const at = data_at + page_len * f + 4 * i;
                    p.r.compared += 1;
                    if (words(area)[at / 4] == expected(page_len * number + 4 * i, done)) continue;
                    if (p.r.wrong == 0) p.r.first = at;
                    p.r.wrong += 1;
                }
            }
        }

        /// Have the engine copy in the space; `i` counts commands, of which 0 is for nothing.
        fn copy(engine: Engine, area: [*]align(4096) volatile u8, i: usize, from: u64, to: u64, len: usize) !?u32 {
            return command(engine, area, i, .{ 1, @intCast(len - 1), 0, @truncate(from), @intCast(from >> 32), @truncate(to), @intCast(to >> 32), 0 });
        }

        fn command(engine: Engine, area: [*]align(4096) volatile u8, i: usize, all: [8]u32) !?u32 {
            // Each in a place of its own, so that none is an old one.
            const at = commands_at + 64 * i;
            for (all, 0..) |w, j| words(area)[at / 4 + j] = w;
            return engine.inSpace(space, commands_va + 64 * i, all.len, @intCast(0x100 + i));
        }

        fn one(p: Self, engine: Engine, area: [*]align(4096) volatile u8, i: usize) !void {
            const o = ops[i];
            p.r.copied[i] = try copy(engine, area, 1 + i, o.from_va, o.to_va, o.len);
            if (p.r.copied[i] == null) return error.CopyUnanswered;
            try p.compare(engine, area, i + 1);
            p.io.say("  0x{x} bytes from 0x{x} to 0x{x}, after {d} ms; {d} of {d} words wrong\n", .{ o.len, o.from_va, o.to_va, p.r.copied[i].?, p.r.wrong, p.r.compared });
            if (p.r.wrong != 0) return error.CopyWrong;
        }

        /// Write to `va`, which must not work.
        fn refused(p: Self, engine: Engine, area: [*]align(4096) volatile u8, i: usize, va: u64) !void {
            const f = &p.r.faults[i];
            for (0..2) |try_no| {
                f.tried = true;
                f.late = try_no == 1;
                // Linux has the interrupts on; nobody listens to them here.
                if (f.late) try p.change(.context, 0, 0x2a_aa00);
                try p.change(.fault_cntl, 0, 1);
                f.ms = try copy(engine, area, 1 + ops.len + 2 * i + try_no, source_va, va, page_len);
                f.status = p.get(.fault);
                f.at = (@as(u64, p.get(.fault_high)) << 32 | p.get(.fault_low)) << 12;
                if (f.ms) |ms| p.io.say("  after {d} ms", .{ms}) else p.io.say("  the engine did not get over it", .{});
                p.io.say("; the card says {x:0>8} at 0x{x}\n", .{ f.status, f.at });
                if (f.ms == null) try engine.restart();
                if (f.status != 0) break;
            }
            // The one that comes next is to be seen too, and by itself.
            try p.change(.fault_cntl, 0, 1);
            if (f.late) try p.change(.context, 0x2a_aa00, 0);
            try p.compare(engine, area, ops.len);
            if (p.r.wrong != 0) return error.FaultHarmful;
            if (f.status == 0) return error.FaultUnreported;
            if (f.status >> 20 & 0xf != space or f.at != va) return error.FaultWrong;
        }

        pub fn run(p: Self, engine: Engine) !void {
            p.begin("trying the memory for the page tables");
            const area = try p.io.area(p.at, area_len);
            for (0..data_at / 4) |i| words(area)[i] = 0;
            for (0..frames) |n| for (0..page_len / 4) |i| {
                words(area)[frameAt(n) / 4 + i] = pattern(page_len * n + 4 * i);
            };
            try engine.flush();
            try p.compare(engine, area, 0);
            if (p.r.wrong != 0) return error.MemoryWrong;

            p.begin("giving the card page tables; the picture may go");
            p.show();
            p.io.settle();
            var t: Tables = .init(@ptrCast(area + tables_at), p.at + tables_at, tables_room);
            // All but one, as Linux has its own pages in a space.
            const usual = Entry.readable | Entry.writable | Entry.executable;
            for (0..256) |i| {
                try t.map(source_va + page_len * i, p.at + frameAt(source + i), usual);
                try t.map(target_va + page_len * i, p.at + frameAt(target + i), usual);
            }
            try t.map(commands_va, p.at + commands_at, usual);
            try t.map(read_only_va, p.at + frameAt(read_only), Entry.readable);
            try t.map(moving_va, p.at + frameAt(moving[0]), usual);
            p.r.tables = t.used;
            try p.hub();
            try p.forget(engine);

            const result = p.use(engine, area, &t);
            p.r.spare = 0;
            for (0..page_len / 4) |i| p.r.spare += @intFromBool(words(area)[spare_at / 4 + i] != 0);
            if (std.meta.isError(result)) p.show();
            if (std.meta.isError(result) or !p.keep) try p.close() else p.r.open = t;
            try result;
            p.r.stage = "all done";
        }

        /// Off again.
        pub fn close(p: Self) !void {
            p.r.open = null;
            try p.change(.context, 1, 0);
        }

        /// For others who have pages in the space while it is on.
        pub const Space = struct {
            p: Self,

            pub fn map(x: Space, va: u64, to: u64, flags: u64) !void {
                try x.p.r.open.?.map(va, to, flags);
            }

            pub fn forget(x: Space) !void {
                try x.p.forgetNow();
            }
        };

        fn use(p: Self, engine: Engine, area: [*]align(4096) volatile u8, t: *Tables) !void {
            // Only the way to the commands is tried.
            p.begin("having the engine read commands by them, which do nothing");
            p.r.nothing = try command(engine, area, 0, @splat(0));
            if (p.r.nothing == null) return error.CommandsUnanswered;
            p.io.say("  after {d} ms\n", .{p.r.nothing.?});
            p.begin("having it copy by them");
            for (0..3) |i| try p.one(engine, area, i);
            p.begin("moving a page");
            try t.map(moving_va, p.at + frameAt(moving[1]), Entry.readable | Entry.writable | Entry.executable);
            try p.forget(engine);
            try p.one(engine, area, 3);
            p.begin("writing where no page is");
            try p.refused(engine, area, 0, missing_va);
            p.begin("writing to a page that is only for reading");
            try p.refused(engine, area, 1, read_only_va);
        }
    };
}

// ---- Host tests ----

const testing = std.testing;

/// The card with its copy engine, as in sdma.zig, and what paging adds. It walks the tables with code of its own.
const Model = struct {
    e: sdma.Run,
    n: Numbers,
    values: std.EnumArray(Name, u32) = .initFill(0),
    trace: std.ArrayList(struct { Name, u32 }) = .empty,
    /// The entries that it has seen, until it is told to forget them.
    seen: std.AutoHashMapUnmanaged(u64, u64) = .empty,
    /// Of accesses, what was wrong with them, for the one that is told.
    faults: usize = 0,

    // Faults to be put in.
    hangs: bool = false,
    needs_interrupts: bool = false,
    silent: bool = false,
    deaf: bool = false,
    /// One byte of a copy is not written.
    loses: bool = false,
    /// The engine doesn't get to the commands.
    lost: bool = false,
    /// A fault's access is done all the same.
    lets: bool = false,
    says_space: u32 = space,
    says_off: u32 = 0,

    const place = sdma.Model.place + sdma.area_len;

    fn init() !*Model {
        const m = try testing.allocator.create(Model);
        var made: discovery.Made = .init(&discovery.navi24);
        var room: [64]discovery.Part = undefined;
        m.* = .{ .e = try .init(), .n = try numbers(try discovery.parse(&made.bytes, &room)) };
        m.e.m.reach = 2 * area_len;
        m.e.m.walk = &walk;
        for ([_]struct { Name, u32 }{
            .{ .l2, 0xffff_ffff },     .{ .context, 0xff80_0080 },   .{ .fault_cntl, 0xffff_e000 },
            .{ .fault_cntl2, 0x1000 }, .{ .same_offset_low, 0x123 }, .{ .start_low, 0x77 },
        }) |v| m.values.set(v[0], v[1]);
        return m;
    }

    fn deinit(m: *Model) void {
        m.e.deinit();
        m.trace.deinit(testing.allocator);
        m.seen.deinit(testing.allocator);
        testing.allocator.destroy(m);
    }

    pub fn read(m: *Model, register: u32) u32 {
        for (std.enums.values(Name)) |name| if (m.n.get(name) == register and name != .l2) return m.values.get(name);
        return m.e.m.read(register);
    }

    pub fn write(m: *Model, register: u32, v: u32) !void {
        const name = for (std.enums.values(Name)) |name| {
            if (m.n.get(name) == register) break name;
        } else return m.e.m.write(register, v);
        try m.trace.append(testing.allocator, .{ name, v });
        m.values.set(name, v);
        switch (name) {
            .l2 => try m.e.m.write(register, v),
            .forget => {
                m.values.set(.forgot, 0);
                if (v != 0xf8_0002) m.e.m.wrong("what is to be forgotten");
                const tables = Model.place + tables_at;
                if (!std.mem.eql(u8, m.e.m.near[tables..][0 .. tables_room * page_len], m.e.m.far[tables..][0 .. tables_room * page_len])) m.e.m.wrong("tables that the card does not have yet");
                if (m.deaf) return;
                m.seen.clearRetainingCapacity();
                m.values.set(.forgot, 2);
            },
            .fault_cntl => if (v & 1 != 0) {
                m.values.set(name, v & ~@as(u32, 1));
                for ([_]Name{ .fault, .fault_low, .fault_high }) |x| m.values.set(x, 0);
            },
            else => {},
        }
    }

    pub fn wait(m: *Model) void {
        m.e.m.wait();
    }

    pub fn area(m: *Model, at: u64, len: usize) ![*]align(4096) volatile u8 {
        return m.e.m.area(at, len);
    }

    pub fn say(m: *Model, comptime fmt: []const u8, args: anytype) void {
        m.e.m.say(fmt, args);
    }

    pub fn settle(m: *Model) void {
        m.e.m.settle();
    }

    fn fault(m: *Model, va: u64, writing: bool) ?usize {
        m.faults += 1;
        const v = &m.values;
        if (v.get(.context) & 0x55_5400 != 0x55_5400 or v.get(.fault_cntl) & 0xc000_1ffc != 0x1ffc) m.e.m.wrong("a fault that stops the hub");
        if (v.get(.l2) & 1 << 11 != 0) m.e.m.wrong("a fault that goes to the machine's memory");
        const told = !m.silent and (!m.needs_interrupts or v.get(.context) & 0x2a_aa00 == 0x2a_aa00);
        if (told and v.get(.fault) == 0) {
            v.set(.fault, m.says_space << 20 | @as(u32, @intFromBool(writing)) << 18 | 13 << 9 | 0x10);
            v.set(.fault_low, @truncate((va >> 12) + m.says_off));
            v.set(.fault_high, @intCast(va >> 44));
        }
        if (m.hangs) {
            m.e.m.hangs = true;
            return null;
        }
        const spare = (@as(usize, v.get(.spare_high)) << 32 | v.get(.spare_low)) << 12;
        if (spare != place + spare_at) m.e.m.wrong("where a fault goes");
        return spare + @as(usize, @intCast(va & 0xfff));
    }

    fn walk(e: *sdma.Model, which: u32, va: u64, writing: bool) ?usize {
        const run_of: *sdma.Run = @alignCast(@fieldParentPtr("m", e));
        const m: *Model = @alignCast(@fieldParentPtr("e", run_of));
        const v = &m.values;
        if (m.lost) {
            e.hangs = true;
            return place;
        }
        if (m.loses and writing and va == target_va + 0x1_2345) return null;
        if (which != 1 or v.get(.context) & 0xff != 0x7) {
            e.wrong("a space that is not on");
            return null;
        }
        const last = @as(u64, v.get(.end_high)) << 32 | v.get(.end_low);
        if (v.get(.start_low) != 0 or v.get(.start_high) != 0 or last < va >> 12) return m.fault(va, writing);
        const from = @as(u64, v.get(.same_from_high)) << 32 | v.get(.same_from_low);
        const to = @as(u64, v.get(.same_to_high)) << 32 | v.get(.same_to_low);
        if (from <= to) e.wrong("addresses that are taken as they are");
        const leaf = m.seen.get(va / 4096) orelse leaf: {
            var a: u64 = @as(u64, v.get(.base_high)) << 32 | v.get(.base_low);
            var div: u64 = 1 << 39;
            while (div != 1 << 3) : (div /= 512) {
                // Tables: valid, and nothing else.
                if (a & 0xfff != 1) return m.fault(va, writing);
                const at = a - 1 + va / div % 512 * 8;
                if (at < place or place + 0x2_0000 <= at) {
                    e.wrong("a table outside");
                    return null;
                }
                a = std.mem.readInt(u64, e.far[@intCast(at)..][0..8], .little);
            }
            m.seen.put(testing.allocator, va / 4096, a) catch unreachable;
            break :leaf a;
        };
        const ok = leaf & 1 != 0 and leaf & @as(u64, if (writing) 0x40 else 0x20) != 0;
        if (!ok and !(m.lets and leaf & 1 != 0)) return m.fault(va, writing);
        const at: usize = @intCast((leaf & 0xffff_ffff_f000) + va % 4096);
        if (at < place or place + area_len <= at) {
            e.wrong("a page outside");
            return null;
        }
        return at;
    }

    fn go(m: *Model, r: *Report) !void {
        const p: Paging(*Model) = .{ .io = m, .n = &m.n, .at = place, .r = r };
        const result = sdma.start(m, &m.e.m.n, .{ .base = sdma.Model.base, .end = sdma.Model.base + sdma.Model.size }, sdma.Model.size, sdma.Model.place, &m.e.r, p);
        if (m.e.m.failure) |f| {
            std.debug.print("the model: {s}\n", .{f});
            return error.TestUnexpectedResult;
        }
        return result;
    }
};

test "the space is set up in the order that Linux has" {
    var m: *Model = try .init();
    defer m.deinit();
    var r: Report = .{};
    try m.go(&r);
    // The spare page is at 0x721000.
    const want = [_]struct { Name, u32 }{
        // sdma.zig's
        .{ .l2, 0xfc0b_fefd },
        .{ .l2, 0xfc0b_f6fd },
        .{ .nowhere_low, 0x721 },
        .{ .nowhere_high, 0 },
        .{ .spare_low, 0x721 },
        .{ .spare_high, 0 },
        .{ .fault_cntl2, 0x4_1000 },
        .{ .same_from_low, 0xffff_ffff },
        .{ .same_from_high, 0xf },
        .{ .same_to_low, 0 },
        .{ .same_to_high, 0 },
        .{ .same_offset_low, 0 },
        .{ .same_offset_high, 0 },
        .{ .context, 0xffd5_5407 },
        .{ .start_low, 0 },
        .{ .start_high, 0 },
        .{ .end_low, 0xffff_ffff },
        .{ .end_high, 0xf },
        .{ .base_low, 0x70_0001 },
        .{ .base_high, 0 },
        .{ .range_low, 0xffff_ffff },
        .{ .range_high, 0x1f },
        .{ .fault_cntl, 0x3fff_fffc },
        .{ .forget, 0xf8_0002 },
        // a page moved
        .{ .forget, 0xf8_0002 },
        // the two faults: cleared before and after each
        .{ .fault_cntl, 0x3fff_fffd },
        .{ .fault_cntl, 0x3fff_fffd },
        .{ .fault_cntl, 0x3fff_fffd },
        .{ .fault_cntl, 0x3fff_fffd },
        .{ .context, 0xffd5_5406 },
    };
    try testing.expectEqualSlices(struct { Name, u32 }, &want, @ptrCast(m.trace.items));
}

test "what is copied, by the tables" {
    var m: *Model = try .init();
    defer m.deinit();
    var r: Report = .{};
    try m.go(&r);
    try testing.expectEqualStrings("all done", r.stage);
    try testing.expect(m.e.r.done);
    try testing.expectEqual(3, r.nothing);
    try testing.expectEqual([4]?u32{ 3, 3, 3, 3 }, r.copied);
    // What every page of the usual kind allows, by hand: the commands', and the first of the source.
    const tables = std.mem.bytesAsSlice(u64, m.e.m.near[Model.place..][0 .. 16 * page_len]);
    var usual: usize = 0;
    var only_read: usize = 0;
    for (tables) |e| {
        usual += @intFromBool(e & 0xfff == 0x71);
        only_read += @intFromBool(e & 0xfff == 0x21);
    }
    try testing.expectEqual(514, usual);
    try testing.expectEqual(1, only_read);
    try testing.expectEqual(12, r.tables);
    try testing.expectEqual(3 * mib / 4, r.compared);
    try testing.expectEqual(0, r.wrong);
    try testing.expectEqual(2 * page_len, m.faults);
    try testing.expectEqual(page_len / 4, r.spare);
    for (r.faults, [_]u64{ 0x1234_4012_0000, 0x1234_4011_0000 }) |f, va| {
        try testing.expectEqual(Fault{ .tried = true, .ms = 3, .status = 0x14_1a10, .at = va }, f);
    }
    // By what is there, not by `expected`; the frames by hand. Page 5 of the source is in frame 577, that of
    // the target in 321; what moved is in 525 and 26, from frames 0 and 269.
    const a = m.e.m.near[Model.place..][0..area_len];
    for ([_][2]usize{ .{ 0x34_1000, 0x24_1000 }, .{ 0x10_0000, 0x30_d000 }, .{ 0x20_d000, 0x11_a000 } }) |c| {
        try testing.expectEqualSlices(u8, a[c[0]..][0..page_len], a[c[1]..][0..page_len]);
    }
    try testing.expect(!std.mem.eql(u8, a[0x34_1000..][0..page_len], a[0x34_2000..][0..page_len]));
}

test "entries, against a list written by hand" {
    var room: [4 * 512]u64 align(4096) = @splat(0xaa);
    var t: Tables = .init(&room, 0x7f_0000_0000, 4);
    // 0x1234_4013_5000: 36, 209, 0, 309.
    try t.map(0x1234_4013_5000, 0x12_3456_7000, Entry.readable | Entry.writable);
    try testing.expectEqual(0x7f_0000_1001, room[36]);
    try testing.expectEqual(0x7f_0000_2001, room[512 + 209]);
    try testing.expectEqual(0x7f_0000_3001, room[1024 + 0]);
    try testing.expectEqual(0x12_3456_7061, room[1536 + 309]);
    try testing.expectEqual(0x10, room[1536 + 308]);
    var others: usize = 0;
    for (room[0..1536]) |e| others += @intFromBool(e != 0);
    try testing.expectEqual(3, others);
    // The next page needs no table; another part of the space does.
    try t.map(0x1234_4013_6000, 0x1000, Entry.readable);
    try testing.expectEqual(0x1021, room[1536 + 310]);
    try testing.expectError(error.TablesFull, t.map(0x1234_4033_5000, 0, 0));
    room[36] = 0x5000_0001;
    try testing.expectError(error.TablesWrong, t.map(0x1234_4013_5000, 0, 0));
}

test "a space that stays on, for others" {
    var m: *Model = try .init();
    defer m.deinit();
    var r: Report = .{};
    const p: Paging(*Model) = .{ .io = m, .n = &m.n, .at = Model.place, .r = &r, .keep = true };
    try sdma.start(m, &m.e.m.n, .{ .base = sdma.Model.base, .end = sdma.Model.base + sdma.Model.size }, sdma.Model.size, sdma.Model.place, &m.e.r, p);
    try testing.expectEqual(1, m.values.get(.context) & 1);
    const x: Paging(*Model).Space = .{ .p = p };
    // In a part that has no table yet; and the card is told, when the tables have got there.
    try x.map(0x1234_5000_8000, 0x12_3000, Entry.readable | Entry.uncached);
    try testing.expectEqual(13, r.open.?.used);
    try testing.expectEqual(0x3_0000_0012_3021, (try r.open.?.entry(0x1234_5000_8000)).*);
    try m.e.m.write(m.e.m.n.get(.flush), 0);
    const asked = m.trace.items.len;
    try x.forget();
    try testing.expectEqual(asked + 1, m.trace.items.len);
    try testing.expectEqual(.forget, m.trace.items[asked][0]);
    try p.close();
    try testing.expectEqual(0, m.values.get(.context) & 1);
    try testing.expectEqual(null, r.open);
    // Not after something went wrong.
    var n: *Model = try .init();
    defer n.deinit();
    n.loses = true;
    var q: Report = .{};
    const bad: Paging(*Model) = .{ .io = n, .n = &n.n, .at = Model.place, .r = &q, .keep = true };
    try testing.expectError(error.CopyWrong, sdma.start(n, &n.e.m.n, .{ .base = sdma.Model.base, .end = sdma.Model.base + sdma.Model.size }, sdma.Model.size, sdma.Model.place, &n.e.r, bad));
    try testing.expectEqual(0, n.values.get(.context) & 1);
    try testing.expectEqual(null, q.open);
}

test "a card that does something else" {
    const Change = struct { []const u8, ?anyerror };
    for ([_]Change{
        .{ "hangs", null },
        .{ "needs_interrupts", null },
        .{ "silent", error.FaultUnreported },
        .{ "deaf", error.ForgetUnanswered },
        .{ "loses", error.CopyWrong },
        .{ "lost", error.CommandsUnanswered },
        .{ "lets", error.FaultHarmful },
        .{ "says_space", error.FaultWrong },
        .{ "says_off", error.FaultWrong },
    }) |c| {
        var m: *Model = try .init();
        defer m.deinit();
        inline for (.{ "hangs", "needs_interrupts", "silent", "deaf", "loses", "lost", "lets" }) |f| if (std.mem.eql(u8, f, c[0])) {
            @field(m, f) = true;
        };
        if (std.mem.eql(u8, c[0], "says_space")) m.says_space = 2;
        if (std.mem.eql(u8, c[0], "says_off")) m.says_off = 1;
        var r: Report = .{};
        if (c[1]) |e| try testing.expectError(e, m.go(&r)) else try m.go(&r);
        for (r.faults) |f| {
            if (m.hangs) try testing.expectEqual(null, f.ms);
            if (c[1] == null) try testing.expectEqual(m.needs_interrupts, f.late);
        }
        // The space is off afterwards, but if it never was on.
        try testing.expectEqual(0, m.values.get(.context) & 1 & @intFromBool(!m.deaf));
        try testing.expectEqual(1, m.e.m.read(m.e.m.n.get(.f32_cntl)) & 1);
    }
}

test "where the registers of the space are" {
    var made: discovery.Made = .init(&discovery.navi24);
    var room: [64]discovery.Part = undefined;
    const n = try numbers(try discovery.parse(&made.bytes, &room));
    // By hand, from gc_10_3_0_offset.h, and 0x1260 from the list of the card of `weak-agent`.
    for ([_]struct { Name, u32 }{
        .{ .l2, 0x281c },               .{ .nowhere_low, 0x2948 },    .{ .nowhere_high, 0x2949 }, .{ .spare_low, 0x282b },    .{ .spare_high, 0x282c },
        .{ .fault_cntl, 0x2824 },       .{ .fault_cntl2, 0x2825 },    .{ .fault, 0x2828 },        .{ .fault_low, 0x2829 },    .{ .fault_high, 0x282a },
        .{ .same_from_low, 0x282e },    .{ .same_from_high, 0x282f }, .{ .same_to_low, 0x2830 },  .{ .same_to_high, 0x2831 }, .{ .same_offset_low, 0x2832 },
        .{ .same_offset_high, 0x2833 }, .{ .context, 0x285d },        .{ .base_low, 0x28c9 },     .{ .base_high, 0x28ca },    .{ .start_low, 0x28e9 },
        .{ .start_high, 0x28ea },       .{ .end_low, 0x2909 },        .{ .end_high, 0x290a },     .{ .range_low, 0x28c5 },    .{ .range_high, 0x28c6 },
        .{ .forget, 0x2890 },           .{ .forgot, 0x28a2 },
    }) |c| try testing.expectEqual(c[1], n.get(c[0]));
}

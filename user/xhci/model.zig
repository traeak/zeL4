// SPDX-License-Identifier: BSD-2-Clause
//
// For the host tests: an xHCI controller that is a few registers and a
// memory. It does what xhci.zig needs of one, and holds what is written
// against what the real ones ask for; `wrong` has the first thing that was
// not right. What it can be told to do wrong itself, `Fault` lists.

const std = @import("std");
const ring = @import("ring.zig");
const xhci = @import("xhci.zig");

const Trb = ring.Trb;
const page = xhci.page;

const Fault = enum {
    none,
    never_stops,
    never_resets,
    never_starts,
    never_answers,
    /// It is gone as soon as it runs.
    vanishes,
    /// It says that it has failed, with the first command.
    fails,
    /// By an event.
    fails_by_event,
    /// Its answers are for the entry behind the one that was done.
    other_entry,
    /// Events without an end, and no answer.
    chatters,
};

const Model = struct {
    fault: Fault = .none,
    memory: []align(page) u8 = &.{},
    /// Where it finds that.
    base: u64 = 0x1_2345_6000,

    version: u16 = 0x110,
    operational: usize = 0x20,
    slots: u8 = 64,
    ports: u8 = 10,
    scratch: u10 = 0,
    wide_contexts: bool = false,
    wide_addresses: bool = true,
    page_size: u32 = 1,
    /// The registers' length, and where some of them are.
    length: usize = 0x4000,
    runtime: u32 = 0x1000,
    doorbells: u32 = 0x2000,
    /// Words of its lists, from 0x3000 on.
    lists: []const u32 = &.{},
    /// Milliseconds until the firmware lets go, or null: never.
    firmware: ?u32 = 20,
    /// Events beside the answers: before each, one that a port changed and one unknown.
    between: bool = false,

    now_us: u64 = 0,
    command: u32 = 1, // the firmware left it on
    status: u32 = 0,
    ready_at: u64 = 0,
    stopped_at: ?u64 = null,
    asked_at: ?u64 = null,
    was_reset: bool = false,
    config: u32 = 0,
    contexts: u64 = 0,
    commands: u64 = 0,
    table_size: u32 = 0,
    table: u64 = 0,
    next: u64 = 0,
    port: [32]u32 = @splat(0x2a0),
    port_write: usize = 0,

    /// The rings from its side.
    from: u64 = 0,
    from_cycle: u32 = 1,
    to: u64 = 0,
    to_end: u64 = 0,
    to_start: u64 = 0,
    to_cycle: u32 = 1,
    answered: usize = 0,
    lost: usize = 0,

    wrong: ?[]const u8 = null,

    fn blame(m: *Model, what: []const u8) void {
        if (m.wrong == null) m.wrong = what;
    }

    fn word(m: *Model, address: u64) *u32 {
        if (address < m.base or m.base + m.memory.len < address + 4 or address % 4 != 0) {
            m.blame("an address outside the memory");
            return &m.config;
        }
        return @ptrCast(@alignCast(&m.memory[@intCast(address - m.base)]));
    }

    fn long(m: *Model, address: u64) u64 {
        return @as(u64, m.word(address + 4).*) << 32 | m.word(address).*;
    }

    pub fn len(m: *Model) usize {
        return m.length;
    }

    pub fn us(m: *Model, n: u64) void {
        m.now_us += n;
    }

    pub fn ms(m: *Model, n: u64) void {
        m.now_us += 1000 * n;
    }

    fn passed(m: *Model, since: ?u64, wait_ms: u64) bool {
        return if (since) |s| s + 1000 * wait_ms <= m.now_us else false;
    }

    fn running(m: *Model) bool {
        return m.command & 1 != 0;
    }

    fn firmwareHas(m: *Model) bool {
        return m.lists.len != 0 and m.lists[0] & 0xff == 1 and m.lists[0] >> 16 & 1 != 0 and
            !(m.firmware != null and m.passed(m.asked_at, m.firmware.?));
    }

    pub fn read8(m: *Model, at: usize) u8 {
        return switch (at) {
            0x3002 => @intFromBool(m.firmwareHas()),
            0x3003 => @intFromBool(m.asked_at != null),
            else => {
                m.blame("a byte read from elsewhere");
                return 0;
            },
        };
    }

    pub fn write8(m: *Model, at: usize, v: u8) void {
        if (at != 0x3003 or v != 1) return m.blame("a byte written elsewhere");
        m.asked_at = m.now_us;
    }

    pub fn read(m: *Model, at: usize) u32 {
        if (m.length < at + 4 or at % 4 != 0) {
            m.blame("a register behind the last");
            return 0;
        }
        const gone = m.fault == .vanishes and m.was_reset and m.running();
        if (gone) return 0xffff_ffff;
        if (0x3000 <= at and at < 0x3000 + 4 * m.lists.len) return m.lists[(at - 0x3000) / 4];
        if (at == m.runtime + 0x28) return m.table_size;
        const o = m.operational;
        if (o + 0x400 <= at and at < o + 0x400 + 16 * @as(usize, m.ports)) return m.port[(at - o - 0x400) / 16];
        if (at == o + 0) {
            // The reset's bit goes first, and some time later it is ready.
            if (m.ready_at <= m.now_us +| 2000) m.command &= ~@as(u32, 2);
            return m.command;
        }
        if (at == o + 4) {
            const halted = !m.running() and m.passed(m.stopped_at, 5) and m.fault != .never_stops or m.running() and (m.fault == .never_starts and m.was_reset);
            const busy = m.now_us < m.ready_at;
            if (!busy and m.stopped_at != null and m.ready_at != 0) m.was_reset = true;
            return m.status | @intFromBool(halted) | if (busy) @as(u32, 1 << 11) else 0;
        }
        if (at == o + 8) return m.page_size;
        return switch (at) {
            0x00 => @as(u32, m.version) << 16 | @as(u32, @intCast(o)),
            0x04 => @as(u32, m.ports) << 24 | 16 << 8 | m.slots,
            0x08 => @as(u32, m.scratch & 0x1f) << 27 | @as(u32, m.scratch >> 5) << 21,
            0x10 => (if (m.lists.len != 0) @as(u32, 0x3000 / 4) << 16 else 0) | @as(u32, @intFromBool(m.wide_contexts)) << 2 | @intFromBool(m.wide_addresses),
            0x14 => m.doorbells,
            0x18 => m.runtime,
            else => {
                m.blame("a register read that is none");
                return 0;
            },
        };
    }

    pub fn write(m: *Model, at: usize, v: u32) void {
        if (m.firmwareHas() and m.firmware != null) return m.blame("written before the firmware let go");
        const o = m.operational;
        if (at == m.doorbells) {
            if (v != 0) return m.blame("a doorbell for something else");
            if (!m.running()) return m.blame("a doorbell while it is stopped");
            return m.work();
        }
        if (at < o) return m.blame("a register written that is not to be");
        if (at == o + 0) {
            if (v & 2 != 0) {
                if (m.running() or !m.passed(m.stopped_at, 5)) m.blame("a reset before it stopped");
                m.command = 2;
                m.ready_at = if (m.fault == .never_resets) std.math.maxInt(u64) else m.now_us + 3000;
                return;
            }
            if (v & 1 != 0) m.begin() else m.stopped_at = m.now_us;
            m.command = v;
            return;
        }
        if (!m.was_reset) return m.blame("written before the reset was done");
        if (o + 0x400 <= at and at < o + 0x400 + 16 * @as(usize, m.ports)) {
            const p = &m.port[(at - o - 0x400) / 16];
            if (v & 0x80ff_01ff != 0) m.blame("a port told more than to be on");
            m.port_write += 1;
            p.* |= v & 1 << 9;
            return;
        }
        if (at == o + 4) {
            m.status &= ~v;
            return;
        }
        if (at == @as(usize, m.runtime) + 0x38) {
            m.next = m.next & ~@as(u64, 0xffff_ffff) | v & ~@as(u32, 8);
            return;
        }
        if (at == @as(usize, m.runtime) + 0x3c) {
            m.next = m.next & 0xffff_ffff | @as(u64, v) << 32;
            if (m.fault == .chatters and m.running()) m.post(.{ 0, 0, 0, ring.control(.port_change) });
            return;
        }
        if (m.running()) return m.blame("written while it runs");
        if (at == o + 0x14) return;
        if (at == o + 0x18) m.commands = v;
        if (at == o + 0x1c) m.commands |= @as(u64, v) << 32;
        if (at == o + 0x30) m.contexts = v;
        if (at == o + 0x34) m.contexts |= @as(u64, v) << 32;
        if (at == o + 0x38) m.config = v;
        if (at == @as(usize, m.runtime) + 0x28) m.table_size = v;
        if (at == @as(usize, m.runtime) + 0x30) m.table = v;
        if (at == @as(usize, m.runtime) + 0x34) {
            m.table |= @as(u64, v) << 32;
            // It reads the table now.
            m.to_start = m.long(m.table);
            m.to = m.to_start;
            m.to_end = m.to + 16 * m.long(m.table + 8);
        }
    }

    /// It is started: is all there that it needs?
    fn begin(m: *Model) void {
        if (m.config == 0 or m.slots < m.config) m.blame("the number of slots");
        if (m.contexts % 64 != 0 or m.contexts == 0) m.blame("where the contexts are");
        if (m.table_size != 1 or m.table % 64 != 0) m.blame("the events' table");
        if (m.to % 64 != 0 or m.to_end - m.to < 16 * 16 or m.to >> 16 != (m.to_end - 1) >> 16) m.blame("the events' ring");
        if (m.next != m.to) m.blame("the next event is not the first");
        if (m.commands & 0x3f != 1) m.blame("the commands' cycle bit");
        m.from = m.commands & ~@as(u64, 0x3f);
        const list = m.long(m.contexts);
        if (m.scratch == 0) {
            if (list != 0) m.blame("pages it did not ask for");
            return;
        }
        if (list % 64 != 0) m.blame("where the list of its pages is");
        for (0..m.scratch) |i| {
            const p = m.long(list + 8 * i);
            if (p % page != 0) m.blame("a page of its own that is none");
            for (0..i) |j| if (m.long(list + 8 * j) == p) m.blame("a page of its own twice");
            // It writes to all of it, which nobody else may notice.
            for (0..page / 4) |w| m.word(p + 4 * w).* = 0xffff_ffff;
        }
    }

    fn post(m: *Model, trb: Trb) void {
        const after = if (m.to + 16 == m.to_end) m.to_start else m.to + 16;
        if (after == m.next) {
            m.lost += 1;
            return;
        }
        for (0..3) |i| m.word(m.to + 4 * i).* = trb[i];
        m.word(m.to + 12).* = trb[3] & ~@as(u32, 1) | m.to_cycle;
        if (after == m.to_start) m.to_cycle ^= 1;
        m.to = after;
    }

    fn work(m: *Model) void {
        if (m.fault == .never_answers) return;
        if (m.fault == .fails) {
            m.status |= 1 << 2;
            return;
        }
        if (m.fault == .fails_by_event) return m.post(.{ 0, 0, 21 << 24, ring.control(.controller_event) });
        // The next when that one is read (write).
        if (m.fault == .chatters) return m.post(.{ 0, 0, 0, ring.control(.port_change) });
        for (0..10_000) |_| {
            const kind = m.word(m.from + 12).*;
            if (kind & 1 != m.from_cycle) return;
            if (kind >> 10 & 0x3f == 0x06) {
                const to = m.long(m.from);
                if (to % 16 != 0) m.blame("a link to no entry");
                m.from = to;
                if (kind & 2 != 0) m.from_cycle ^= 1;
                continue;
            }
            if (m.between) {
                m.post(.{ 3 << 24, 0, 1 << 24, ring.control(.port_change) });
                m.post(.{ 0, 0, 0, 0x27 << 10 });
            }
            const code: u32 = if (kind >> 10 & 0x3f == 0x17) 1 else 5;
            const of = if (m.fault == .other_entry) m.from + 16 else m.from;
            m.post(.{ @truncate(of), @intCast(of >> 32), code << 24, ring.control(.command_done) });
            m.answered += 1;
            m.from += 16;
        }
        m.blame("commands without an end");
    }
};

const testing = std.testing;
const Controller = xhci.Controller(*Model);

/// All of it, as user/keyboard does.
fn start(m: *Model) !Controller {
    const about: xhci.About = try .read(m);
    m.memory = try testing.allocator.alignedAlloc(u8, .fromByteUnits(page), about.bytes() + page);
    @memset(m.memory, 0xa5);
    _ = try xhci.takeOver(m, about);
    try xhci.reset(m, about);
    return .init(m, about, m.memory[0..about.bytes()], m.base);
}

fn end(m: *Model) !void {
    // Nobody wrote behind it.
    if (m.memory.len != 0) try testing.expect(std.mem.allEqual(u8, m.memory[m.memory.len - page ..], 0xa5));
    testing.allocator.free(m.memory);
    if (m.wrong) |w| {
        std.debug.print("the controller: {s}\n", .{w});
        return error.Wrong;
    }
    try testing.expectEqual(0, m.lost);
}

fn commands(c: *Controller, count: usize, at_once: usize) !void {
    var left = count;
    while (left != 0) {
        const n = @min(left, at_once);
        for (0..n) |_| try c.add(xhci.nothing);
        c.go();
        for (0..n) |_| try testing.expectEqual(1, (try c.answer(100)).code);
        left -= n;
    }
}

test "what it says about itself" {
    var m: Model = .{ .scratch = 0x2a5, .wide_contexts = true, .slots = 255 };
    const a: xhci.About = try .read(&m);
    try testing.expectEqual(0x2a5, a.scratch);
    try testing.expectEqual(true, a.wide_contexts);
    try testing.expectEqual(64, a.address_bits);
    try testing.expectEqual(16, a.interrupters);
    try testing.expectEqual(0x20, a.operational);
    try testing.expectEqual(0, a.lists);
    // Registers that would be behind the end.
    for ([_]Model{
        .{ .doorbells = 0x3f00 },
        .{ .runtime = 0x3fe0 },
        .{ .length = 0x18 },
        .{ .length = 0x2000 },
        .{ .operational = 0x10 },
        .{ .operational = 0x21 },
        .{ .slots = 0 },
        .{ .ports = 0 },
    }) |bad| {
        var x = bad;
        try testing.expectError(error.BadRegisters, xhci.About.read(&x));
        try testing.expectEqual(null, x.wrong);
    }
    // Exactly to the end is right.
    m = .{ .doorbells = 0x4000 - 65 * 4 };
    _ = try xhci.About.read(&m);
    m = .{ .runtime = 0x3fc0 };
    _ = try xhci.About.read(&m);
}

test "its lists" {
    // The first says where the next is; the last says 0.
    var m: Model = .{ .lists = &.{ 0x0401, 0, 0, 0, 0x0210_0202, 0, 0x0300_0002 } };
    const a: xhci.About = try .read(&m);
    var it = xhci.lists(&m, a);
    for ([_][2]usize{ .{ 1, 0x3000 }, .{ 2, 0x3010 }, .{ 2, 0x3018 } }) |want| {
        const e = (try it.next()).?;
        try testing.expectEqual(want[0], e.id);
        try testing.expectEqual(want[1], e.at);
    }
    try testing.expectEqual(null, try it.next());
    try testing.expectEqual(null, try it.next());
    // One that leads out of the registers.
    m = .{ .length = 0x3010, .lists = &.{ 0x0401, 0, 0, 0 } };
    it = xhci.lists(&m, try .read(&m));
    _ = try it.next();
    try testing.expectError(error.BadRegisters, it.next());
    try testing.expectEqual(null, m.wrong);
    m = .{ .lists = &.{0xffff_ffff} };
    it = xhci.lists(&m, try .read(&m));
    try testing.expectError(error.NotThere, it.next());
}

test "the firmware" {
    const with = [_]u32{ 0x0001_0001, 0, 0, 0 };
    var m: Model = .{};
    try testing.expectEqual(.none, try xhci.takeOver(&m, try .read(&m)));
    m = .{ .lists = &.{ 1, 0 } };
    try testing.expectEqual(.without, try xhci.takeOver(&m, try .read(&m)));
    try testing.expectEqual(null, m.asked_at);
    m = .{ .lists = &with };
    try testing.expectEqual(.gave_it_up, try xhci.takeOver(&m, try .read(&m)));
    m = .{ .lists = &with, .firmware = 4900 };
    try testing.expectEqual(.gave_it_up, try xhci.takeOver(&m, try .read(&m)));
    m = .{ .lists = &with, .firmware = null };
    try testing.expectEqual(.kept_it, try xhci.takeOver(&m, try .read(&m)));
    try testing.expectEqual(5_000_000, m.now_us);
    // It is started all the same.
    m = .{ .lists = &with, .firmware = null };
    var c = try start(&m);
    try commands(&c, 3, 1);
    try end(&m);
}

test "started, and commands" {
    for ([_]Model{
        .{},
        .{ .lists = &.{ 0x0001_0001, 0, 0, 0 } },
        .{ .scratch = 1 },
        .{ .scratch = 256, .wide_contexts = true },
        .{ .base = 0x7fff_0000, .wide_addresses = false },
        .{ .between = true },
        .{ .slots = 3, .operational = 0x80 },
    }) |kind| {
        var m = kind;
        var c = try start(&m);
        // Both rings go round, one of them with an odd number each time.
        try commands(&c, 700, 1);
        try commands(&c, 700, 13);
        try commands(&c, 3000, c.commands.room());
        try testing.expectEqual(4400, m.answered);
        try testing.expectEqual(@as(usize, if (m.between) 4400 else 0), c.port_changes);
        try testing.expectEqual(@as(usize, if (m.between) 4400 else 0), c.other_events);
        try testing.expectEqual(@min(m.slots, 16), m.config);
        // One it does not know.
        try c.add(.{ 0, 0, 0, 0x3f << 10 });
        c.go();
        try testing.expectEqual(5, (try c.answer(1)).code);
        for (0..c.commands.room()) |_| try c.add(xhci.nothing);
        try testing.expectError(error.Full, c.add(xhci.nothing));
        // And again from the start.
        try xhci.stop(&m, c.about);
        try end(&m);
    }
}

test "memory that will not do" {
    for ([_]struct { Model, u64, usize, anyerror }{
        .{ .{ .scratch = 257 }, 0x1000, 0, error.TooMuchScratch },
        .{ .{ .page_size = 2 }, 0x1000, 0, error.PageSize },
        .{ .{}, 0x1800, 0, error.BadMemory },
        .{ .{ .scratch = 2 }, 0x1000, page, error.BadMemory },
        .{ .{ .wide_addresses = false }, 0xffff_e000, 0, error.BadMemory },
        .{ .{}, 0xffff_ffff_ffff_e000, 0, error.BadMemory },
    }) |case| {
        var m, const address, const less, const want = case;
        const about: xhci.About = try .read(&m);
        const memory = try testing.allocator.alignedAlloc(u8, .fromByteUnits(page), about.bytes());
        defer testing.allocator.free(memory);
        try testing.expectError(want, Controller.init(&m, about, memory[0 .. memory.len - less], address));
        try testing.expectEqual(null, m.wrong);
    }
}

test "one that does not do as it is told" {
    for ([_]struct { Fault, anyerror }{
        .{ .never_stops, error.DoesNotStop },
        .{ .never_resets, error.DoesNotReset },
        .{ .never_starts, error.DoesNotStart },
        .{ .vanishes, error.NotThere },
    }) |case| {
        var m: Model = .{ .fault = case[0] };
        try testing.expectError(case[1], start(&m));
        try end(&m);
    }
    for ([_]struct { Fault, anyerror }{
        .{ .never_answers, error.NoAnswer },
        .{ .fails, error.Failed },
        .{ .fails_by_event, error.Failed },
        .{ .other_entry, error.OtherEntry },
        .{ .chatters, error.TooManyEvents },
    }) |case| {
        var m: Model = .{ .fault = case[0] };
        var c = try start(&m);
        try c.add(xhci.nothing);
        c.go();
        const before = m.now_us;
        try testing.expectError(case[1], c.answer(250));
        if (case[0] == .never_answers) try testing.expectEqual(250_000, m.now_us - before);
        try end(&m);
    }
}

test "ports" {
    var m: Model = .{ .ports = 6 };
    m.port[0] = 0x2a0;
    m.port[3] = 0x0002_0ae1; // on, a device of 1.5 Mb/s, and that it came
    m.port[4] = 0x0000_00a0; // off
    m.port[5] = 0x0020_1203; // on and enabled, 5 Gb/s
    var c = try start(&m);
    try c.settle();
    try testing.expectEqual(1, m.port_write);
    try testing.expectEqual(true, (try c.port(5)).powered());
    const p = try c.port(4);
    try testing.expectEqual(.low, p.speed());
    try testing.expectEqual(true, p.hasDevice() and p.powered() and !p.enabled());
    try testing.expectEqual(.super, (try c.port(6)).speed());
    try testing.expectEqual(true, (try c.port(6)).enabled());
    try testing.expectEqual(false, (try c.port(1)).hasDevice());
    m.port[1] = 0xffff_ffff;
    try testing.expectError(error.NotThere, c.settle());
    try end(&m);
}

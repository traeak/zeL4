// SPDX-License-Identifier: BSD-2-Clause
//
// For the host tests: an xHCI controller that is a few registers and a
// memory. It does what xhci.zig needs of one, and holds what is written
// against what the real ones ask for; `wrong` has the first thing that was
// not right. What it can be told to do wrong itself, `Fault` lists.

const std = @import("std");
const ring = @import("ring.zig");
const xhci = @import("xhci.zig");
const usb = @import("usb.zig");
const keys = @import("keys.zig");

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

/// A device for one of its ports. It holds the driver to the pauses that the
/// standard asks for, and to sizes that it can work with.
const Gadget = struct {
    speed: usb.Speed = .low,
    /// What the port says before its reset.
    speed_before: usb.Speed = .low,
    device: []const u8 = &usb.hp.device,
    configuration: []const u8 = &usb.hp.configuration,
    /// How long the port's reset takes, or null: it does not end.
    reset_ms: ?u32 = 50,
    /// The port does not say that its reset is over.
    quiet_reset: bool = false,
    /// It is on after its reset.
    enabled: bool = true,
    /// Requests that it does not know.
    stalls: []const u8 = &.{},
    /// So many times it does not answer the first request.
    silent: usize = 0,
    /// So many times it takes no address.
    deaf: usize = 0,
    /// It takes no address until so long after its first reset.
    wakes_ms: u32 = 0,
    first_reset: ?u64 = null,
    /// It is pulled out during the reset, so many times.
    loose: usize = 0,
    /// A device of USB 3 that came in the port for the slower speeds: the reset
    /// makes it try its own, where it is so much later.
    moves: ?struct { to: usize, ms: u64 } = null,
    /// The controller sets its endpoint up without starting it.
    endpoint_off: bool = false,
    /// It answers with so many bytes less than it has.
    less: usize = 0,

    resets: usize = 0,
    reset_done: ?u64 = null,
    ready_at: u64 = 0,
    addressed_at: ?u64 = null,
    configured: u8 = 0,
    boot: bool = false,
    idle: bool = false,
    requests: usize = 0,

    /// Reports that it has yet to send, from the first on.
    queue: std.ArrayList([]const u8) = .empty,
    /// So many of its reports come to this instead.
    troubles: usize = 0,
    trouble: u32 = 6,
    /// Its endpoint has stopped, and it was not told to go on.
    halted: bool = false,

    fn packet(g: *const Gadget) u16 {
        return g.device[7];
    }
};

/// What it knows of a slot.
const Slot = struct {
    on: bool = false,
    port: u8 = 0,
    packet: u16 = 0,
    from: u64 = 0,
    cycle: u32 = 1,
    halted: bool = false,
    /// Behind endpoint 0.
    endpoint: u5 = 0,
    period: u32 = 0,
    reports: u64 = 0,
    reports_cycle: u32 = 1,
    reports_state: enum { off, runs, halted, stopped } = .off,
};

const Model = struct {
    gadgets: [32]?*Gadget = @splat(null),
    slot: [17]Slot = @splat(.{}),
    /// It has no slot to give.
    no_slots: bool = false,
    /// It takes none back.
    keeps_slots: bool = false,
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
    /// A device on its way to another port.
    coming: ?struct { g: *Gadget, to: usize, at_us: u64 } = null,

    /// The rings from its side.
    from: u64 = 0,
    from_cycle: u32 = 1,
    to: u64 = 0,
    to_end: u64 = 0,
    to_start: u64 = 0,
    to_cycle: u32 = 1,
    answered: usize = 0,
    lost: usize = 0,

    management: u32 = 0,
    /// An event was told of, and not all are read.
    told: bool = false,
    /// Interrupts that nobody has seen yet.
    signals: usize = 0,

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
        if (at == m.runtime + 0x20) return m.management;
        const o = m.operational;
        if (o + 0x400 <= at and at < o + 0x400 + 16 * @as(usize, m.ports)) {
            if (m.coming) |x| if (x.at_us <= m.now_us) {
                x.g.speed = .super;
                m.put(x.to, x.g);
                m.coming = null;
            };
            m.portNow((at - o - 0x400) / 16);
            return m.port[(at - o - 0x400) / 16];
        }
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
        if (m.doorbells < at and at <= m.doorbells + 4 * @as(usize, m.slots)) {
            const n = (at - m.doorbells) / 4;
            if (v == 1) return m.control(n);
            const s = &m.slot[n];
            if (v != s.endpoint or s.reports_state == .off or s.reports_state == .halted) return m.blame("a doorbell for an endpoint that is off");
            s.reports_state = .runs;
            if (m.word(s.reports + 12).* & 1 != s.reports_cycle) m.blame("a doorbell before its entry");
            return m.send(n);
        }
        if (at < o) return m.blame("a register written that is not to be");
        if (at == o + 0) {
            if (v & 2 != 0) {
                if (m.running() or !m.passed(m.stopped_at, 5)) m.blame("a reset before it stopped");
                m.command = 2;
                m.ready_at = if (m.fault == .never_resets) std.math.maxInt(u64) else m.now_us + 3000;
                return;
            }
            if (m.was_reset and m.running() and v == 5) {
                if (m.management & 2 == 0) m.blame("interrupts that the interrupter does not give");
                m.command = v;
                return;
            }
            if (v & 1 != 0) m.begin() else m.stopped_at = m.now_us;
            m.command = v;
            return;
        }
        if (!m.was_reset) return m.blame("written before the reset was done");
        if (o + 0x400 <= at and at < o + 0x400 + 16 * @as(usize, m.ports)) {
            const i = (at - o - 0x400) / 16;
            const p = &m.port[i];
            m.portNow(i);
            // To switch it off is one of them.
            if (v & 0x80dd_01ef != 0) m.blame("a port told more than to be on, to be reset, and that it was heard");
            if (v & 1 << 9 == 0) m.blame("a port switched off");
            m.port_write += 1;
            p.* |= v & 1 << 9;
            p.* &= ~(v & 0x22_0000);
            if (v & 1 << 4 != 0) {
                const g = m.gadgets[i] orelse return m.blame("a port reset that has no device");
                if (p.* & 0x22_0000 != 0) m.blame("a reset with something left over");
                if (g.speed == .super) m.blame("a reset of a port that needs none");
                g.resets += 1;
                if (g.first_reset == null) g.first_reset = m.now_us;
                g.addressed_at = null;
                g.configured = 0;
                g.boot = false;
                g.reset_done = if (g.reset_ms) |n| m.now_us + 1000 * n else null;
                p.* = p.* & ~@as(u32, 0x3c02) | 1 << 4;
                if (g.moves) |to| {
                    m.coming = .{ .g = g, .to = to.to, .at_us = m.now_us + 1000 * to.ms };
                    g.moves = null;
                    m.gadgets[i] = null;
                    p.* = 0x0002_02a0;
                    return;
                }
                if (g.loose != 0) {
                    g.loose -= 1;
                    p.* |= 1 << 17;
                }
            }
            return;
        }
        if (at == @as(usize, m.runtime) + 0x20) {
            m.management = (v & 2) | (m.management & ~v & 1);
            return;
        }
        if (at == o + 4) {
            if (m.running() and v & ~@as(u32, 0x18) != 0) m.blame("more heard than was said");
            m.status &= ~v;
            return;
        }
        if (at == @as(usize, m.runtime) + 0x38) {
            m.next = m.next & ~@as(u64, 0xffff_ffff) | v & ~@as(u32, 8);
            return;
        }
        if (at == @as(usize, m.runtime) + 0x3c) {
            m.next = m.next & 0xffff_ffff | @as(u64, v) << 32;
            if (m.running()) {
                m.told = false;
                // There is more: that is told too.
                if (m.next != m.to) m.tell();
            }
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

    /// Port i (from 0), after the time that has passed.
    fn portNow(m: *Model, i: usize) void {
        const g = m.gadgets[i] orelse return;
        const p = &m.port[i];
        if (p.* & 1 << 4 == 0 or g.reset_done == null or m.now_us < g.reset_done.?) return;
        p.* = p.* & ~@as(u32, 1 << 4) | if (g.enabled) @as(u32, 2) | @as(u32, @backingInt(g.speed)) << 10 else 0;
        if (!g.quiet_reset) p.* |= 1 << 21;
        g.ready_at = g.reset_done.? + 10_000;
    }

    fn put(m: *Model, i: usize, g: *Gadget) void {
        m.gadgets[i] = g;
        // On, and it has come. One of 5 Gb/s needs no reset.
        m.port[i] = if (g.speed == .super) 0x0002_1203 else 0x0002_02e1 | @as(u32, @backingInt(g.speed_before)) << 10;
    }

    fn width(m: *Model) u64 {
        return if (m.wide_contexts) 64 else 32;
    }

    /// Word w of context n of those at that address.
    fn part(m: *Model, base: u64, n: u64, w: u64) *u32 {
        return m.word(base + n * m.width() + 4 * w);
    }

    fn obey(m: *Model, trb: Trb) struct { u32, u32 } {
        const kind = trb[3] >> 10 & 0x3f;
        if (kind == 0x17) return .{ 1, 0 };
        const n = trb[3] >> 24;
        if (kind == 0x09) {
            if (m.no_slots) return .{ 9, 0 };
            for (1..m.config + 1) |i| if (!m.slot[i].on) {
                m.slot[i] = .{ .on = true };
                return .{ 1, @intCast(i) };
            };
            return .{ 9, 0 };
        }
        switch (kind) {
            0x0a...0x0e, 0x10 => {},
            else => return .{ 5, 0 },
        }
        if (n == 0 or m.config < n or !m.slot[n].on) {
            m.blame("a command for a slot that is off");
            return .{ 11, n };
        }
        const s = &m.slot[n];
        const mine = m.long(m.contexts + 8 * n);
        if (kind == 0x0a) {
            if (m.keeps_slots) return .{ 19, n };
            s.* = .{};
            return .{ 1, n };
        }
        if (mine == 0 or mine % 64 != 0) m.blame("no contexts for the slot");
        const at: u64 = @as(u64, trb[1]) << 32 | trb[0];
        if (kind == 0x0e or kind == 0x10) {
            if (trb[3] >> 16 & 0x1f == s.endpoint and s.endpoint != 0) {
                if (kind == 0x0e) {
                    if (s.reports_state != .halted) m.blame("a reset of the reports, which come");
                    s.reports_state = .stopped;
                    return .{ 1, n };
                }
                if (s.reports_state != .stopped) m.blame("the reports' ring moved under way");
                s.reports = at & ~@as(u64, 0xf);
                s.reports_cycle = @intCast(at & 1);
                return .{ 1, n };
            }
            if (trb[3] >> 16 & 0x1f != 1 or !s.halted) m.blame("an endpoint reset that runs");
            if (kind == 0x10) {
                s.from = at & ~@as(u64, 0xf);
                s.cycle = @intCast(at & 1);
                s.halted = false;
            } else m.part(mine, 1, 0).* = 3;
            return .{ 1, n };
        }
        // The others have contexts for input.
        if (at % 64 != 0) m.blame("where the contexts for input are");
        const drop = m.part(at, 0, 0).*;
        const add = m.part(at, 0, 1).*;
        const last = m.part(at, 1, 0).* >> 27;
        if (last == 0 or add >> @intCast(last) != 1) m.blame("the last context is not the last");
        if (add & 1 == 0) m.blame("the device's own context left out");
        for (0..last + 1) |i| if (i != 0 and add >> @intCast(i) & 1 != 0 or i == 0) {
            if (m.part(at, i + 1, 3).* >> 27 != 0 and i == 0) m.blame("a state for input");
        };
        const port = m.part(at, 1, 1).* >> 16 & 0xff;
        if (port == 0 or m.ports < port) {
            m.blame("a port that is none");
            return .{ 17, n };
        }
        const g = m.gadgets[port - 1] orelse {
            m.blame("a port without a device");
            return .{ 17, n };
        };
        if (m.part(at, 1, 0).* & 0x7ff_ffff != @as(u32, @backingInt(g.speed)) << 20) m.blame("the device's speed or way");
        const e = [_]u32{ m.part(at, last + 1, 0).*, m.part(at, last + 1, 1).*, m.part(at, last + 1, 2).*, m.part(at, last + 1, 3).*, m.part(at, last + 1, 4).* };
        const packet = e[1] >> 16;
        const next = @as(u64, e[3]) << 32 | e[2];
        if (next & 0xf != 1 and kind != 0x0d or e[1] & 0xff06 != 6) m.blame("an endpoint's ring or errors");
        switch (kind) {
            0x0b => {
                if (add != 3 or drop != 0 or e[0] != 0 or e[1] >> 3 & 7 != 4 or e[4] != 8) m.blame("endpoint 0 is not what it should be");
                if (packet != @as(u32, if (g.speed == .high) 64 else 8)) m.blame("a packet nobody has agreed on");
                if (g.resets == 0) m.blame("an address before a reset");
                if (m.now_us < g.ready_at) m.blame("an address before it has recovered");
                if (g.deaf != 0 or m.now_us < g.first_reset.? + 1000 * @as(u64, g.wakes_ms)) {
                    g.deaf -|= 1;
                    return .{ 4, n };
                }
                g.addressed_at = m.now_us;
                s.port = @intCast(port);
                s.packet = @intCast(packet);
                s.from = next & ~@as(u64, 0xf);
                s.cycle = 1;
                m.part(mine, 0, 3).* = 2 << 27 | n;
                m.part(mine, 1, 0).* = 1;
            },
            0x0d => {
                if (add != 3 or drop != 0 or e[1] >> 3 & 7 != 4) m.blame("more than endpoint 0 told anew");
                s.packet = @intCast(packet);
            },
            0x0c => {
                if (g.configured == 0) m.blame("endpoints before the configuration");
                if (last < 3 or last % 2 == 0 or drop != add & ~@as(u32, 1) or e[1] >> 3 & 7 != 7) m.blame("not one endpoint in");
                if (e[4] != packet << 16 | packet) m.blame("how much comes in a period");
                s.endpoint = @intCast(last);
                s.period = e[0] >> 16;
                s.reports = next & ~@as(u64, 0xf);
                s.reports_cycle = 1;
                s.reports_state = if (g.endpoint_off) .off else .stopped;
                if (!g.endpoint_off) m.part(mine, last, 0).* = 1;
            },
            else => unreachable,
        }
        return .{ 1, n };
    }

    /// Endpoint 0 of that slot has something to do.
    fn control(m: *Model, n: usize) void {
        const s = &m.slot[n];
        if (!m.running() or !s.on or s.halted) return m.blame("a request to a slot that is off or stopped");
        const g = m.gadgets[s.port - 1].?;
        var trbs: [3]Trb = undefined;
        var where: [3]u64 = undefined;
        var count: usize = 0;
        while (count < 3) {
            const t: Trb = .{ m.word(s.from).*, m.word(s.from + 4).*, m.word(s.from + 8).*, m.word(s.from + 12).* };
            if (t[3] & 1 != s.cycle) return m.blame("a request without its end");
            if (t[3] >> 10 & 0x3f == 6) {
                s.from = @as(u64, t[1]) << 32 | t[0];
                if (t[3] & 2 != 0) s.cycle ^= 1;
                continue;
            }
            trbs[count] = t;
            where[count] = s.from;
            s.from += 16;
            count += 1;
            if (t[3] >> 10 & 0x3f == 4) break;
        }
        const first = trbs[0];
        const asked = first[1] >> 16;
        const in = first[0] & 0x80 != 0;
        if (first[3] >> 10 & 0x3f != 2 or first[2] != 8 or first[3] & 1 << 6 == 0) m.blame("a request that does not begin");
        if (first[3] >> 16 & 3 != @as(u32, if (asked == 0) 0 else if (in) 3 else 2)) m.blame("a request that says nothing of its data");
        if (count != @as(usize, if (asked == 0) 2 else 3)) return m.blame("a request with too few parts");
        const end_ = trbs[count - 1];
        if (end_[3] & 1 << 5 == 0 or (end_[3] >> 16 & 1 != 0) != (asked == 0)) m.blame("a request's end");
        const since = g.addressed_at orelse return m.blame("a request without an address");
        if (m.now_us < since + 2000) m.blame("a request before it has its address");
        const last: u32 = @as(u32, @intCast(n)) << 24 | 1 << 16 | 0x20 << 10;
        g.requests += 1;
        // Of another device, and of another endpoint of this one.
        if (m.between) for ([_]u32{ last ^ 3 << 24, last | 3 << 16 }) |x| m.post(.{ @truncate(where[0]), @intCast(where[0] >> 32), 4 << 24, x });
        if (g.silent != 0) {
            g.silent -= 1;
            return;
        }
        const what: u8 = @truncate(first[0] >> 8);
        const value: u8 = @truncate(first[0] >> 16);
        const answer: ?[]const u8 = if (std.mem.indexOfScalar(u8, g.stalls, what) != null) null else switch (@as(u16, @truncate(first[0]))) {
            0x0680 => switch (first[0] >> 24) {
                1 => g.device,
                2 => g.configuration,
                else => null,
            },
            0x0900 => blk: {
                if (value != g.configuration[5]) break :blk null;
                g.configured = value;
                break :blk "";
            },
            0x0b21, 0x0a21 => blk: {
                if (g.configured == 0) m.blame("a keyboard told something before its configuration");
                if (first[1] & 0xffff != 0) break :blk null;
                if (what == 0x0b) g.boot = value == 0 else g.idle = first[0] >> 16 == 0;
                break :blk "";
            },
            // To go on, for the endpoint that is in the index.
            0x0102 => blk: {
                if (value != 0 or first[1] & 0xffff != 0x80 | @as(u32, s.endpoint) / 2) break :blk null;
                g.halted = false;
                break :blk "";
            },
            else => null,
        };
        const bytes = answer orelse {
            s.halted = true;
            m.part(m.long(m.contexts + 8 * n), 1, 0).* = 2;
            const at = where[if (asked == 0) count - 1 else 1];
            return m.post(.{ @truncate(at), @intCast(at >> 32), 6 << 24 | asked, last });
        };
        if (asked != 0) {
            const data = trbs[1];
            if (data[3] >> 10 & 0x3f != 3 or data[2] != asked or data[3] & 1 << 16 == 0) m.blame("where the data goes");
            const came = @min(asked, bytes.len - @min(bytes.len, g.less));
            // Larger ones than were agreed on are lost.
            if (s.packet != g.packet() and @min(s.packet, g.packet()) < came) {
                m.blame("packets of another size than the device's");
            }
            const to = @as(u64, data[1]) << 32 | data[0];
            if (to < m.base or m.base + m.memory.len < to + came) return m.blame("data outside the memory");
            @memcpy(m.memory[@intCast(to - m.base)..][0..came], bytes[0..came]);
            if (came < asked and data[3] & 4 != 0) m.post(.{ @truncate(where[1]), @intCast(where[1] >> 32), 13 << 24 | (asked - @as(u32, @intCast(came))), last });
        }
        const at = where[count - 1];
        m.post(.{ @truncate(at), @intCast(at >> 32), 1 << 24, last });
    }

    /// The device's reports, as far as somebody waits for them.
    fn send(m: *Model, n: usize) void {
        const s = &m.slot[n];
        const g = m.gadgets[s.port - 1].?;
        while (s.reports_state == .runs and g.queue.items.len != 0) {
            const t: Trb = .{ m.word(s.reports).*, m.word(s.reports + 4).*, m.word(s.reports + 8).*, m.word(s.reports + 12).* };
            if (t[3] & 1 != s.reports_cycle) return;
            if (t[3] >> 10 & 0x3f == 6) {
                s.reports = @as(u64, t[1]) << 32 | t[0];
                if (t[3] & 2 != 0) s.reports_cycle ^= 1;
                continue;
            }
            if (t[3] & 0xfc7e != 1 << 10 | 1 << 5 | 1 << 2) m.blame("not what a report comes by");
            if (g.halted) m.blame("reports from one that was not told to go on");
            if (!g.boot) m.blame("reports of another form");
            const last: u32 = @as(u32, @intCast(n)) << 24 | @as(u32, s.endpoint) << 16 | 0x20 << 10;
            const whole = t[2] & 0x1_ffff;
            if (whole < 8 or whole < g.configuration[31]) m.blame("a report that does not fit");
            const where = s.reports;
            s.reports += 16;
            if (g.troubles != 0) {
                g.troubles -= 1;
                g.halted = true;
                s.reports_state = .halted;
                return m.post(.{ @truncate(where), @intCast(where >> 32), g.trouble << 24 | whole, last });
            }
            const r = g.queue.orderedRemove(0);
            const to = @as(u64, t[1]) << 32 | t[0];
            if (to < m.base or m.base + m.memory.len < to + whole) return m.blame("a report outside the memory");
            @memcpy(m.memory[@intCast(to - m.base)..][0..r.len], r);
            const missing = whole - @as(u32, @intCast(r.len));
            m.post(.{ @truncate(where), @intCast(where >> 32), @as(u32, if (missing == 0) 1 else 13) << 24 | missing, last });
        }
    }

    /// Something happens on the keyboard in that port.
    fn press(m: *Model, i: usize, r: []const u8) !void {
        try m.gadgets[i].?.queue.append(testing.allocator, r);
        for (&m.slot, 0..) |*s, n| if (s.on and s.port == i + 1 and s.reports_state == .runs) m.send(n);
    }

    fn tell(m: *Model) void {
        m.told = true;
        m.status |= 8;
        // While one is pending there is no other.
        if (m.command & 4 != 0 and m.management & 3 == 2) m.signals += 1;
        m.management |= 1;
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
        if (!m.told) m.tell();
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
            const code, const slot = m.obey(.{ m.word(m.from).*, m.word(m.from + 4).*, m.word(m.from + 8).*, kind });
            const of = if (m.fault == .other_entry) m.from + 16 else m.from;
            m.post(.{ @truncate(of), @intCast(of >> 32), code << 24, slot << 24 | ring.control(.command_done) });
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

const Device = xhci.Device(Controller);

/// One that is no keyboard: the test machine's Bluetooth radio has such packets.
const other = struct {
    const device = [_]u8{ 0x12, 0x01, 0x01, 0x02, 0xe0, 0x01, 0x01, 0x40, 0x87, 0x80, 0x2a, 0x0a, 0x01, 0, 0, 0, 0, 1 };
    const configuration = [_]u8{ 9, 2, 25, 0, 1, 1, 0, 0xe0, 50, 9, 4, 0, 0, 1, 0xe0, 1, 1, 0, 7, 5, 0x81, 3, 16, 0, 1 };
};

fn keyboardIs(m: *Model, d: *Device, g: *const Gadget) !void {
    const k = usb.findKeyboard(d.descriptors(), d.speed).?;
    try d.setUp(k);
    try testing.expectEqual(1, g.configured);
    try testing.expect(g.boot);
    const s = m.slot[d.slot];
    try testing.expectEqual(3, s.endpoint);
    try testing.expectEqual(k.period(d.speed), s.period);
    try testing.expectEqual(d.reports.address, s.reports);
}

test "a keyboard" {
    // As in QEMU, as in the test machine, and one whose port says nothing before.
    for ([_]Model{ .{}, .{ .wide_contexts = true, .scratch = 2 }, .{ .wide_contexts = true, .between = true } }) |kind| {
        for ([_]Gadget{ .{}, .{ .speed_before = .none }, .{ .speed = .full, .speed_before = .none }, .{ .quiet_reset = true }, .{ .reset_ms = 900 } }) |what| {
            var m = kind;
            var g = what;
            var c = try start(&m);
            m.put(1, &g);
            try c.settle();
            var d: Device = try .open(&c, 2, 0);
            try testing.expectEqual(g.speed, d.speed);
            try testing.expectEqual(0x0d62, d.about.vendor);
            try testing.expectEqualSlices(u8, &usb.hp.configuration, d.descriptors());
            try keyboardIs(&m, &d, &g);
            try testing.expect(g.idle);
            try testing.expectEqual(1, g.resets);
            // Its ring goes round, and an odd number of times past the link.
            for (0..500) |_| _ = try d.request(usb.getDescriptor(.device, 18));
            // What it does not know, more often than its ring has room for.
            for (0..200) |_| try testing.expectError(error.Stalled, d.request(usb.getDescriptor(.endpoint, 7)));
            _ = try d.request(usb.setConfiguration(1));
            d.close();
            try testing.expectEqual(false, m.slot[1].on);
            try end(&m);
        }
    }
}

test "packets of another size, and two devices" {
    var m: Model = .{ .wide_contexts = true };
    var g: Gadget = .{ .speed = .full, .device = &other.device, .configuration = &other.configuration };
    var h: Gadget = .{};
    var c = try start(&m);
    m.put(7, &g);
    m.put(1, &h);
    try c.settle();
    var k: Device = try .open(&c, 2, 0);
    for (0..20) |_| {
        var d: Device = try .open(&c, 8, 1);
        try testing.expectEqual(64, m.slot[d.slot].packet);
        try testing.expectEqual(0x8087, d.about.vendor);
        try testing.expectEqual(null, usb.findKeyboard(d.descriptors(), d.speed));
        d.close();
    }
    // The first is still as it was.
    try testing.expectEqual(@as(u32, 2 << 27) | k.slot, m.part(m.long(m.contexts + 8 * @as(u64, k.slot)), 0, 3).*);
    _ = try k.request(usb.getDescriptor(.device, 18));
    try testing.expectEqual(0x3f41, k.about.product);
    try keyboardIs(&m, &k, &h);
    try end(&m);
}

test "one of 480 Mb/s" {
    var m: Model = .{};
    var device = usb.hp.device;
    device[7] = 64;
    var g: Gadget = .{ .speed = .high, .speed_before = .full, .device = &device };
    var c = try start(&m);
    m.put(0, &g);
    var d: Device = try .open(&c, 1, 0);
    try keyboardIs(&m, &d, &g);
    try testing.expectEqual(9, m.slot[1].period);
    try end(&m);
}

test "a device that does not do as it should" {
    const long = usb.hp.configuration ++ @as([2000]u8, @splat(3));
    var big = long;
    big[2] = 0xff;
    big[3] = 0xff;
    var no_such = usb.hp.device;
    no_such[7] = 9;
    var short = usb.hp.configuration;
    short[2] = 8;
    for ([_]struct { Gadget, ?anyerror, usize }{
        .{ .{ .reset_ms = null }, error.PortNotReset, 2 },
        .{ .{ .enabled = false }, error.PortNotReset, 2 },
        .{ .{ .loose = 1 }, null, 2 },
        .{ .{ .loose = 2 }, error.Gone, 2 },
        .{ .{ .deaf = 1 }, null, 2 },
        .{ .{ .deaf = 2 }, error.Refused, 2 },
        .{ .{ .wakes_ms = 400 }, null, 2 },
        .{ .{ .silent = 1 }, null, 2 },
        .{ .{ .silent = 2 }, error.NoAnswer, 2 },
        .{ .{ .stalls = &.{6} }, error.Stalled, 2 },
        // The keyboard may not know this one, but has to know that.
        .{ .{ .stalls = &.{0x0a} }, null, 1 },
        .{ .{ .stalls = &.{0x0b} }, error.Stalled, 1 },
        .{ .{ .stalls = &.{9} }, error.Stalled, 1 },
        .{ .{ .endpoint_off = true }, error.EndpointOff, 1 },
        .{ .{ .device = &no_such }, error.BadDescriptor, 2 },
        .{ .{ .device = usb.hp.device[0..12] }, error.BadDescriptor, 2 },
        .{ .{ .configuration = &short }, error.BadDescriptor, 2 },
        .{ .{ .configuration = usb.hp.configuration[0..8] }, error.BadDescriptor, 2 },
        .{ .{ .less = 20 }, error.BadDescriptor, 2 },
        .{ .{ .configuration = &big }, null, 1 },
        .{ .{ .speed = @fromBackingInt(5) }, error.OtherSpeed, 1 },
    }) |case| {
        var m: Model = .{ .wide_contexts = true };
        var g, const want, const resets = case;
        var c = try start(&m);
        m.put(4, &g);
        const came: anyerror!void = blk: {
            var d = Device.open(&c, 5, 1) catch |e| break :blk e;
            defer d.close();
            if (g.configuration.ptr == &big) try testing.expectEqual(1024, d.descriptors().len);
            const k = usb.findKeyboard(d.descriptors(), d.speed) orelse break :blk error.NoKeyboard;
            d.setUp(k) catch |e| break :blk e;
        };
        if (want) |e| try testing.expectError(e, came) else try came;
        try testing.expectEqual(resets, g.resets);
        // Nothing of it is left, and the next one is not worse off.
        for (m.slot) |s| try testing.expectEqual(false, s.on);
        try testing.expectEqual(0, m.long(m.contexts + 8));
        var next: Gadget = .{};
        m.put(2, &next);
        var d: Device = try .open(&c, 3, 1);
        try keyboardIs(&m, &d, &next);
        try end(&m);
    }
}

test "no device, no slot, and a controller that is gone" {
    var m: Model = .{};
    var c = try start(&m);
    try testing.expectError(error.Gone, Device.open(&c, 1, 0));
    var g: Gadget = .{};
    m.put(0, &g);
    m.no_slots = true;
    try testing.expectError(error.Refused, Device.open(&c, 1, 0));
    try testing.expectEqual(9, c.code);
    m.no_slots = false;
    var d: Device = try .open(&c, 1, 0);
    // If it does not hear that the device is to go, the memory stays the controller's.
    m.fault = .never_answers;
    d.close();
    try testing.expect(c.broken);
    m.fault = .none;
    try testing.expectError(error.Failed, Device.open(&c, 1, 1));
    try end(&m);
    // It hears, and does not let go of it.
    m = .{ .keeps_slots = true };
    c = try start(&m);
    g = .{};
    m.put(0, &g);
    d = try .open(&c, 1, 0);
    c.code = 0;
    d.close();
    try testing.expectError(error.Failed, Device.open(&c, 1, 0));
    // What was wrong before is what is told.
    try testing.expectEqual(0, c.code);
    try end(&m);
    // The same with the first command for a device.
    m = .{};
    c = try start(&m);
    g = .{};
    m.put(0, &g);
    m.fault = .never_answers;
    try testing.expectError(error.NoAnswer, Device.open(&c, 1, 0));
    m.fault = .none;
    try testing.expectError(error.Failed, Device.open(&c, 1, 0));
    try testing.expectEqual(1, g.resets);
    try end(&m);
}

/// What the keyboard says, found by its interrupts alone.
const Heard = struct {
    reports: usize = 0,
    sum: usize = 0,
    short: usize = 0,
    restarted: usize = 0,
    others: usize = 0,

    fn hear(h: *Heard, m: *Model, c: *Controller, d: *Device) !void {
        while (m.signals != 0) {
            m.signals = 0;
            try c.heard();
            try testing.expectEqual(0, m.management & 1);
            try testing.expectEqual(0, m.status & 8);
            while (try c.next()) |e| switch (try d.arrived(e) orelse {
                h.others += 1;
                continue;
            }) {
                .report => |r| {
                    h.reports += 1;
                    h.sum += r[2];
                    try testing.expectEqual(r[2] ^ 0xff, r[7]);
                },
                .short => |n| {
                    try testing.expectEqual(5, n);
                    h.short += 1;
                },
                .restarted => h.restarted += 1,
            };
        }
        try testing.expectEqual(m.next, m.to);
    }
};

fn reportOf(comptime n: u8) *const [8]u8 {
    return &.{ 0, 0, n, 0, 0, 0, 0, n ^ 0xff };
}

test "reports, by interrupt" {
    for ([_]Model{ .{}, .{ .wide_contexts = true, .scratch = 2 }, .{ .between = true } }) |kind| {
        for ([_]Gadget{ .{}, .{ .speed = .full } }) |what| {
            var m = kind;
            var g = what;
            defer g.queue.deinit(testing.allocator);
            var c = try start(&m);
            m.put(1, &g);
            var d: Device = try .open(&c, 2, 0);
            try d.setUp(usb.findKeyboard(d.descriptors(), d.speed).?);
            var h: Heard = .{};
            // One that is there before anybody listens is not lost.
            try m.press(1, reportOf(9));
            try c.interrupts();
            try d.listen();
            try h.hear(&m, &c, &d);
            try testing.expectEqual(1, h.reports);
            // One at a time, and more than wait for them: all rings go round.
            for (0..700) |_| {
                try m.press(1, reportOf(1));
                try h.hear(&m, &c, &d);
            }
            for (0..200) |_| {
                for (0..11) |_| try m.press(1, reportOf(3));
                try h.hear(&m, &c, &d);
            }
            try testing.expectEqual(1 + 700 + 2200, h.reports);
            try testing.expectEqual(9 + 700 + 6600, h.sum);
            // Too short; and an event of another's.
            try m.press(1, &.{ 0, 0, 4, 0, 0 });
            m.post(.{ 0, 0, 1 << 24, 7 << 24 | 3 << 16 | 0x20 << 10 });
            m.post(.{ 0, 0, 1 << 24, ring.control(.port_change) });
            try h.hear(&m, &c, &d);
            try testing.expectEqual(1, h.short);
            try testing.expectEqual(2, h.others);
            try testing.expectEqual(0, h.restarted);
            d.close();
            try end(&m);
        }
    }
}

test "a keyboard whose reports stop" {
    for ([_]u32{ 6, 4, 3 }) |trouble| for (1..5) |count| {
        var m: Model = .{ .wide_contexts = true };
        var g: Gadget = .{ .trouble = trouble };
        defer g.queue.deinit(testing.allocator);
        var c = try start(&m);
        m.put(1, &g);
        var d: Device = try .open(&c, 2, 0);
        try d.setUp(usb.findKeyboard(d.descriptors(), d.speed).?);
        try c.interrupts();
        try d.listen();
        var h: Heard = .{};
        // At every place in its ring.
        for (0..70) |i| {
            for (0..3) |_| try m.press(1, reportOf(2));
            try h.hear(&m, &c, &d);
            g.troubles = count;
            try m.press(1, reportOf(5));
            if (3 < count) {
                try testing.expectError(error.TransferFailed, h.hear(&m, &c, &d));
                try testing.expectEqual(trouble, c.code);
                break;
            }
            try h.hear(&m, &c, &d);
            try testing.expectEqual(4 * (i + 1), h.reports);
            try testing.expectEqual(count * (i + 1), h.restarted);
        }
        try end(&m);
    };
    // It was pulled out.
    var m: Model = .{};
    var g: Gadget = .{ .troubles = 1, .trouble = 4 };
    defer g.queue.deinit(testing.allocator);
    var c = try start(&m);
    m.put(1, &g);
    var d: Device = try .open(&c, 2, 0);
    try d.setUp(usb.findKeyboard(d.descriptors(), d.speed).?);
    try c.interrupts();
    try d.listen();
    m.port[1] = 0x0002_02a0;
    try m.press(1, reportOf(5));
    var h: Heard = .{};
    try testing.expectError(error.Gone, h.hear(&m, &c, &d));
    try end(&m);
}

test "events that nobody waits for" {
    var m: Model = .{};
    var g: Gadget = .{};
    defer g.queue.deinit(testing.allocator);
    var c = try start(&m);
    m.put(1, &g);
    var d: Device = try .open(&c, 2, 0);
    try d.setUp(usb.findKeyboard(d.descriptors(), d.speed).?);
    try d.listen();
    try testing.expectEqual(null, try c.next());
    const of: u32 = @as(u32, d.slot) << 24 | 3 << 16 | 0x20 << 10;
    // Of an entry that is not the next; and with more missing than there was.
    const first = m.slot[d.slot].reports;
    m.post(.{ @truncate(first + 16), @intCast(first >> 32), 1 << 24, of });
    try testing.expectError(error.OtherEntry, d.arrived((try c.next()).?));
    m.post(.{ @truncate(first), @intCast(first >> 32), 13 << 24 | 9, of });
    try testing.expectError(error.TransferFailed, d.arrived((try c.next()).?));
    m.post(.{ 0, 0, 1 << 24, ring.control(.command_done) });
    try testing.expectError(error.OtherEntry, c.next());
    m.post(.{ 0, 0, 21 << 24, ring.control(.controller_event) });
    try testing.expectError(error.Failed, c.next());
    m.status |= 1 << 12;
    try testing.expectError(error.Failed, c.next());
    try testing.expectError(error.Failed, c.heard());
    try end(&m);
}

const Search = xhci.Search(Controller);
const Keyboards = xhci.Keyboards(Controller);

test "a stick that changes its port" {
    // At once, while it is tried again, and while the last ports are looked at.
    for ([_]u64{ 1, 20, 300, 520, 790 }) |ms| {
        var m: Model = .{ .ports = 8 };
        var board: Gadget = .{};
        var stick: Gadget = .{ .speed = .high, .speed_before = .full, .moves = .{ .to = 7, .ms = ms } };
        var late: Gadget = .{ .speed = .high, .speed_before = .full, .moves = .{ .to = 0, .ms = ms } };
        var c = try start(&m);
        m.put(1, &board);
        m.put(3, &stick);
        try c.settle();
        var s: Search = .{ .c = &c };
        try testing.expectEqual(2, try s.next());
        var d: Device = try .open(&c, 2, 0);
        try testing.expectEqual(4, try s.next());
        try testing.expectError(error.Gone, Device.open(&c, 4, 1));
        try testing.expectEqual(true, try s.left(4));
        try testing.expectEqual(1, s.count());
        try testing.expectEqual(8, try s.next());
        try testing.expectEqual(.super, (try c.port(8)).speed());
        // One to a port that was passed already.
        m.put(4, &late);
        try testing.expectEqual(5, try s.next());
        try testing.expectError(error.Gone, Device.open(&c, 5, 1));
        try testing.expectEqual(true, try s.left(5));
        try testing.expectEqual(1, try s.next());
        try testing.expectEqual(null, try s.next());
        try testing.expectEqual(3, s.count());
        // The keyboard has noticed nothing.
        try testing.expectEqual(1, board.resets);
        try keyboardIs(&m, &d, &board);
        try end(&m);
    }
}

test "devices that go" {
    // Pulled out, for good.
    var m: Model = .{ .ports = 4 };
    var g: Gadget = .{ .moves = .{ .to = 0, .ms = 1 << 40 } };
    var c = try start(&m);
    m.put(2, &g);
    var s: Search = .{ .c = &c };
    try testing.expectEqual(3, try s.next());
    try testing.expectError(error.Gone, Device.open(&c, 3, 0));
    try testing.expectEqual(true, try s.left(3));
    try testing.expectEqual(null, try s.next());
    try testing.expectEqual(0, s.count());
    // One that loses its connection in each reset, and is there: that is no device that left.
    var h: Gadget = .{ .loose = 2 };
    m.put(1, &h);
    s = .{ .c = &c };
    try testing.expectEqual(2, try s.next());
    try testing.expectError(error.Gone, Device.open(&c, 2, 0));
    try testing.expectEqual(false, try s.left(2));
    try testing.expectEqual(null, try s.next());
    try testing.expectEqual(1, s.count());
    // One that comes and goes without an end.
    s = .{ .c = &c, .told = s.told };
    for (0..Search.most_rounds) |_| {
        m.put(3, &g);
        try testing.expectEqual(4, try s.next());
        m.port[3] = 0x0002_02a0;
        try testing.expectEqual(true, try s.left(4));
    }
    try testing.expectError(error.Unsteady, s.next());
    try end(&m);
}

/// Some keyboards of one controller, and what came of each.
const Several = struct {
    m: *Model,
    c: *Controller,
    k: *Keyboards,
    now_ms: u64 = 1,
    downs: [xhci.most_keyboards]usize = @splat(0),
    ups: [xhci.most_keyboards]usize = @splat(0),
    restarted: usize = 0,
    gone: usize = 0,
    failed: usize = 0,

    fn hear(h: *Several) !void {
        var room: [xhci.keys.most_changes]xhci.keys.Change = undefined;
        while (h.m.signals != 0) {
            h.m.signals = 0;
            try h.c.heard();
            while (try h.c.next()) |e| {
                const came = try h.k.event(e, h.now_ms, &room);
                switch (came.what) {
                    .report, .other, .short => {},
                    .restarted => h.restarted += 1,
                    .gone => h.gone += 1,
                    .failed => h.failed += 1,
                }
                for (came.changes) |x| {
                    // Each has a key of its own.
                    try testing.expectEqual(4 + came.which, x.key);
                    (if (x.what == .down) &h.downs else &h.ups)[came.which] += 1;
                }
            }
        }
    }

    fn tap(h: *Several, i: usize) !void {
        try h.m.press(i, down[i]);
        try h.m.press(i, up);
    }

    const up: *const [8]u8 = &@splat(0);
    const down = [_]*const [8]u8{ &.{ 0, 0, 4, 0, 0, 0, 0, 0 }, &.{ 0, 0, 5, 0, 0, 0, 0, 0 }, &.{ 0, 0, 6, 0, 0, 0, 0, 0 }, &.{ 0, 0, 7, 0, 0, 0, 0, 0 } };
};

test "all keyboards are heard" {
    for ([_]Model{ .{}, .{ .wide_contexts = true, .scratch = 2 }, .{ .between = true } }) |kind| {
        var m = kind;
        var g: [xhci.most_keyboards]Gadget = @splat(.{});
        defer for (&g) |*x| x.queue.deinit(testing.allocator);
        // One that is asked while the others are kept.
        var radio: Gadget = .{ .speed = .full, .device = &other.device, .configuration = &other.configuration };
        var c = try start(&m);
        for (&g, 0..) |*x, i| m.put(i, x);
        m.put(g.len, &radio);
        var k: Keyboards = .{ .c = &c };
        var s: Search = .{ .c = &c };
        while (try s.next()) |n| {
            var d: Device = try .open(&c, n, k.len);
            if (usb.findKeyboard(d.descriptors(), d.speed)) |x| {
                try d.setUp(x);
                k.add(d);
            } else d.close();
        }
        try testing.expect(k.isFull());
        try c.interrupts();
        try k.listen();
        var h: Several = .{ .m = &m, .c = &c, .k = &k };
        for (0..100) |_| {
            for (0..g.len) |i| try h.tap(i);
            try h.hear();
            try h.tap(3);
            try h.hear();
        }
        try testing.expectEqual([_]usize{ 100, 100, 100, 200 }, h.downs);
        try testing.expectEqual(h.downs, h.ups);
        try testing.expect(!k.anyDown());

        // One stops, at each place of its ring, and is started again with reports of
        // all others under way, more than wait for them: none is lost, and they stay in order.
        for (0..70) |i| {
            const bad = i % g.len;
            g[bad].troubles = 1 + i % 3;
            try m.press(bad, Several.down[bad]);
            for (0..g.len) |j| if (j != bad) for (0..6) |_| try h.tap(j);
            try m.press(bad, Several.up);
            try h.hear();
            try testing.expect(!k.anyDown());
        }
        const each = [_]usize{ 100, 100, 100, 200 };
        for (each, h.downs, h.ups, 0..) |before, x, y, i| {
            const own: usize = 70 / 4 + @as(usize, @intFromBool(i < 70 % 4));
            try testing.expectEqual(before + own + 6 * (70 - own), x);
            try testing.expectEqual(x, y);
        }
        try testing.expectEqual(0, h.gone + h.failed);

        // A key is told again, whosever it is.
        try m.press(2, Several.down[2]);
        try h.hear();
        try testing.expectEqual(null, k.repeat(h.now_ms + 499));
        try testing.expectEqual(6, k.repeat(h.now_ms + 500).?.key);

        // One is pulled out with a key down: it goes up, and the others go on.
        m.port[2] = 0x0002_02a0;
        m.post(.{ 0, 0, 1 << 24, ring.control(.port_change) });
        try h.hear();
        try testing.expectEqual(1, h.gone);
        try testing.expectEqual(h.downs[2], h.ups[2]);
        try testing.expectEqual(null, k.repeat(h.now_ms + 10_000));
        // What still comes from it is nobody's.
        m.post(.{ 0, 0, 1 << 24, @as(u32, k.list[2].d.slot) << 24 | 3 << 16 | 0x20 << 10 });
        try h.hear();
        try testing.expectEqual(1, h.gone);
        // Another one fails for good.
        g[0].troubles = 4;
        try h.tap(0);
        try h.hear();
        try testing.expectEqual(1, h.failed);
        const was = h.downs[1];
        try h.tap(1);
        try h.hear();
        try testing.expectEqual(was + 1, h.downs[1]);
        try testing.expect(k.anyHere());
        m.port[1] = 0x0002_02a0;
        // Of one only its reports say so.
        g[1].troubles = 1;
        try m.press(1, Several.down[1]);
        try h.hear();
        try testing.expectEqual(2, h.gone);
        m.port[3] = 0x0002_02a0;
        m.post(.{ 0, 0, 1 << 24, ring.control(.port_change) });
        try h.hear();
        try testing.expectEqual(3, h.gone);
        try testing.expectEqual(3, h.gone);
        try testing.expect(!k.anyHere());
        try end(&m);
    }
}

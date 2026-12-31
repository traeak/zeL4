// SPDX-License-Identifier: BSD-2-Clause
//
// A USB controller of the xHCI kind (M20): taken over from the firmware,
// stopped, reset and started again, commands, and what is in its ports. The
// caller fetches the answers. Single-threaded.
//
// Its registers are reached through `regs`, which has
//   len() usize, read(offset) u32, write(offset, u32), read8, write8,
//   us(n) and ms(n), which return after so many micro- and milliseconds,
// so that the host tests can put a model in their place (model.zig). What the
// controller says about itself is checked: nothing outside `len()` is touched.
//
// Follows FreeBSD's driver (sys/dev/usb/controller/xhci.c, xhci_pci.c and
// xhcireg.h), whose notice this is:
//
// Copyright (c) 2010-2022 Hans Petter Selasky
// Copyright (c) 2010 Hans Petter Selasky. All rights reserved. (xhcireg.h)
//
// Redistribution and use in source and binary forms, with or without
// modification, are permitted provided that the following conditions
// are met:
// 1. Redistributions of source code must retain the above copyright
//    notice, this list of conditions and the following disclaimer.
// 2. Redistributions in binary form must reproduce the above copyright
//    notice, this list of conditions and the following disclaimer in the
//    documentation and/or other materials provided with the distribution.
//
// THIS SOFTWARE IS PROVIDED BY THE AUTHOR AND CONTRIBUTORS ``AS IS'' AND
// ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
// IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE
// ARE DISCLAIMED.  IN NO EVENT SHALL THE AUTHOR OR CONTRIBUTORS BE LIABLE
// FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
// DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS
// OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION)
// HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT
// LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY
// OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF
// SUCH DAMAGE.

const std = @import("std");
const ring = @import("ring.zig");

pub const Trb = ring.Trb;
pub const page = 4096;
/// PCI class, subclass and programming interface.
pub const class = 0x0c0330;

/// What a controller says about itself.
const reg = struct {
    const length = 0x00;
    const structure_1 = 0x04;
    const structure_2 = 0x08;
    const abilities = 0x10;
    const doorbells = 0x14;
    const runtime = 0x18;
    const end = 0x1c;
};

/// Behind `About.operational`.
const oper = struct {
    const command = 0x00;
    const status = 0x04;
    const page_size = 0x08;
    const notifications = 0x14;
    const commands = 0x18;
    const contexts = 0x30;
    const slots = 0x38;
    /// Of port n, the first being 1, at 16 n from here.
    const port = 0x3f0;
};

/// Behind `About.runtime`: of the first interrupter.
const event = struct {
    const moderation = 0x24;
    const table_size = 0x28;
    const table = 0x30;
    const next = 0x38;
    const end = 0x40;
};

const command_run = 1 << 0;
const command_reset = 1 << 1;
const status_halted = 1 << 0;
/// An access to memory failed, or it has failed itself.
const status_failed = 1 << 2 | 1 << 12;
const status_not_ready = 1 << 11;
/// It had an event that nobody has seen.
const event_busy = 1 << 3;
/// 125 us between interrupts, in units of 250 ns.
const moderation = 500;

const port_power = 1 << 9;
/// The bits of a port that do something when written as they were read.
const port_actions = 0x80ff_01ff;

const list_legacy = 1;

pub const Error = ring.Error || error{
    /// All ones: there is no such device any more.
    NotThere,
    /// What it says of its registers can't be.
    BadRegisters,
    /// It can't have pages of 4 KiB.
    PageSize,
    /// It wants more memory for itself than there is a list for.
    TooMuchScratch,
    /// Less memory than it takes, or at a wrong address.
    BadMemory,
    DoesNotStop,
    DoesNotReset,
    DoesNotStart,
    /// To a command, in the time given.
    NoAnswer,
    /// It says that it has failed.
    Failed,
    /// So many events that no answer came between them.
    TooManyEvents,
};

const most_scratch = 256;
/// Slots for devices, of which it may have up to 255.
const most_slots = 16;

/// Of the memory: a page with the list of the devices' contexts and, in its
/// second half, that of the pages that the controller wants for itself; one with
/// the commands and, in its second half, where the events are; the events; and
/// then those pages.
const pages = struct {
    const contexts = 0;
    const commands = 1;
    const events = 2;
    const scratch = 3;
};
const half = page / 2;
pub const commands_len = 32;
pub const events_len = page / ring.trb_bytes;

pub const About = struct {
    /// 0x100 is 1.0.
    version: u16,
    operational: usize,
    runtime: usize,
    doorbells: usize,
    slots: u8,
    interrupters: u10,
    ports: u8,
    /// Pages it wants for itself.
    scratch: u16,
    /// Contexts of 64 bytes, not 32.
    wide_contexts: bool,
    address_bits: u7,
    /// Where its lists begin, or 0.
    lists: usize,

    pub fn read(regs: anytype) Error!About {
        if (regs.len() < reg.end) return error.BadRegisters;
        const first = regs.read(reg.length);
        if (first == 0xffff_ffff) return error.NotThere;
        const s1 = regs.read(reg.structure_1);
        const s2 = regs.read(reg.structure_2);
        const abilities = regs.read(reg.abilities);
        const a: About = .{
            .version = @intCast(first >> 16),
            .operational = first & 0xff,
            .runtime = regs.read(reg.runtime) & ~@as(u32, 0x1f),
            .doorbells = regs.read(reg.doorbells) & ~@as(u32, 3),
            .slots = @truncate(s1),
            .interrupters = @truncate(s1 >> 8),
            .ports = @intCast(s1 >> 24),
            .scratch = @intCast(s2 >> 16 & 0x3e0 | s2 >> 27),
            .wide_contexts = abilities & 1 << 2 != 0,
            .address_bits = if (abilities & 1 != 0) 64 else 32,
            .lists = (abilities >> 16) * 4,
        };
        if (a.slots == 0 or a.ports == 0) return error.BadRegisters;
        if (a.operational < reg.end or a.operational % 4 != 0) return error.BadRegisters;
        const ends = [_]usize{
            a.operational + oper.port + 16 * (@as(usize, a.ports) + 1),
            a.runtime + event.end,
            a.doorbells + 4 * (@as(usize, a.slots) + 1),
        };
        for (ends) |end| if (regs.len() < end) return error.BadRegisters;
        return a;
    }

    /// How much memory `Controller.init` takes.
    pub fn bytes(a: About) usize {
        return (pages.scratch + @as(usize, a.scratch)) * page;
    }
};

/// What else it can do, a word or more each.
pub fn Lists(comptime Regs: type) type {
    return struct {
        regs: Regs,
        at: usize,

        pub const Entry = struct { id: u8, at: usize, word: u32 };

        pub fn next(l: *@This()) Error!?Entry {
            if (l.at == 0) return null;
            if (l.regs.len() < l.at + 4) return error.BadRegisters;
            const word = l.regs.read(l.at);
            if (word == 0xffff_ffff) return error.NotThere;
            const e: Entry = .{ .id = @truncate(word), .at = l.at, .word = word };
            // It only goes up, so it ends.
            const step = (word >> 8 & 0xff) * 4;
            l.at = if (step == 0) 0 else l.at + step;
            return e;
        }
    };
}

pub fn lists(regs: anytype, about: About) Lists(@TypeOf(regs)) {
    return .{ .regs = regs, .at = about.lists };
}

pub const Firmware = enum {
    /// It has no say in this controller.
    none,
    /// It could have it, and does not.
    without,
    gave_it_up,
    /// It was asked, and still has it after five seconds.
    kept_it,
};

/// Have the firmware let go of it: it may use a keyboard there. Nothing else
/// may be written before.
pub fn takeOver(regs: anytype, about: About) Error!Firmware {
    var it = lists(regs, about);
    var found: Firmware = .none;
    while (try it.next()) |e| {
        if (e.id != list_legacy) continue;
        // A byte each for who has it, the firmware and we.
        if (regs.read8(e.at + 2) == 0) {
            if (found == .none) found = .without;
            continue;
        }
        regs.write8(e.at + 3, 1);
        found = for (0..500) |_| {
            if (regs.read8(e.at + 2) == 0) break .gave_it_up;
            regs.ms(10);
        } else return .kept_it;
    }
    return found;
}

/// Stop it, and have it forget everything. It reaches no memory from then on.
pub fn reset(regs: anytype, about: About) Error!void {
    const o = about.operational;
    try stop(regs, about);
    regs.write(o + oper.command, command_reset);
    for (0..1000) |_| {
        // Some do not like to be read right after.
        regs.ms(1);
        const status = regs.read(o + oper.status);
        if (status == 0xffff_ffff) return error.NotThere;
        if (regs.read(o + oper.command) & command_reset == 0 and status & status_not_ready == 0) return;
    }
    return error.DoesNotReset;
}

pub fn stop(regs: anytype, about: About) Error!void {
    regs.write(about.operational + oper.command, 0);
    if (!try waitHalted(regs, about, true)) return error.DoesNotStop;
}

fn waitHalted(regs: anytype, about: About, halted: bool) Error!bool {
    for (0..1000) |_| {
        const status = regs.read(about.operational + oper.status);
        if (status == 0xffff_ffff) return error.NotThere;
        if ((status & status_halted != 0) == halted) return true;
        regs.ms(1);
    }
    return false;
}

/// How fast a device is. One of 480 Mb/s may say 12 until its port is reset.
pub const Speed = enum(u4) {
    none = 0,
    full = 1,
    low = 2,
    high = 3,
    super = 4,
    _,

    pub fn text(s: Speed) []const u8 {
        return switch (s) {
            .none => "no speed",
            .full => "12 Mb/s",
            .low => "1.5 Mb/s",
            .high => "480 Mb/s",
            .super => "5 Gb/s",
            _ => "faster",
        };
    }
};

pub const Port = struct {
    raw: u32,

    pub fn hasDevice(p: Port) bool {
        return p.raw & 1 != 0;
    }
    pub fn enabled(p: Port) bool {
        return p.raw & 2 != 0;
    }
    pub fn powered(p: Port) bool {
        return p.raw & port_power != 0;
    }
    pub fn speed(p: Port) Speed {
        return @fromBackingInt(@as(u4, @truncate(p.raw >> 10)));
    }
};

/// What a command came to. 1 is success.
pub const Done = struct { code: u8, slot: u8 };

pub fn Controller(comptime Regs: type) type {
    return struct {
        const Self = @This();

        regs: Regs,
        about: About,
        commands: ring.Producer,
        events: ring.Consumer,
        /// Events seen on the way: that a port changed, and others.
        port_changes: usize = 0,
        other_events: usize = 0,

        /// Start it. It was reset, may be a bus master, and finds the memory at
        /// that address.
        pub fn init(regs: Regs, about: About, memory: []align(page) volatile u8, address: u64) Error!Self {
            const o = about.operational;
            const r = about.runtime;
            if (most_scratch < about.scratch) return error.TooMuchScratch;
            if (memory.len < about.bytes() or address % page != 0) return error.BadMemory;
            const last = std.math.add(u64, address, about.bytes() - 1) catch return error.BadMemory;
            if (about.address_bits < 64 and last >> @intCast(about.address_bits) != 0) return error.BadMemory;
            if (regs.read(o + oper.page_size) & 1 == 0) return error.PageSize;

            @memset(memory[0..about.bytes()], 0);
            const contexts: [*]volatile u64 = @ptrCast(@alignCast(memory[pages.contexts * page ..].ptr));
            const list = contexts + half / 8;
            for (0..about.scratch) |i| list[i] = address + (pages.scratch + i) * page;
            // In the place of a device 0.
            if (about.scratch != 0) contexts[0] = address + pages.contexts * page + half;
            const table: *volatile [2]u64 = @ptrCast(@alignCast(memory[pages.commands * page + half ..].ptr));
            table.* = .{ address + pages.events * page, events_len };
            const commands: *volatile [commands_len]Trb = @ptrCast(@alignCast(memory[pages.commands * page ..].ptr));
            const events: *const volatile [events_len]Trb = @ptrCast(@alignCast(memory[pages.events * page ..].ptr));
            var c: Self = .{
                .regs = regs,
                .about = about,
                .commands = .init(commands, address + pages.commands * page),
                .events = .init(events, address + pages.events * page),
            };

            regs.write(o + oper.slots, @min(about.slots, most_slots));
            // Those bits that are set are cleared by that.
            regs.write(o + oper.status, regs.read(o + oper.status));
            regs.write(o + oper.notifications, 0);
            c.write64(o + oper.contexts, address + pages.contexts * page);
            regs.write(r + event.table_size, 1);
            regs.write(r + event.moderation, moderation);
            c.write64(r + event.next, c.events.next());
            // With this it reads the table.
            c.write64(r + event.table, address + pages.commands * page + half);
            // The cycle bit it begins with is 1.
            c.write64(o + oper.commands, c.commands.address | 1);

            // No interrupts: the caller asks.
            regs.write(o + oper.command, command_run);
            if (!try waitHalted(regs, about, false)) {
                regs.write(o + oper.command, 0);
                return error.DoesNotStart;
            }
            return c;
        }

        /// Its registers of 64 bits, the upper half last.
        fn write64(c: *const Self, offset: usize, v: u64) void {
            c.regs.write(offset, @truncate(v));
            c.regs.write(offset + 4, @intCast(v >> 32));
        }

        /// Have it do something. More can be added before `go`, up to
        /// `commands.room()` that are not answered.
        pub fn add(c: *Self, trb: Trb) Error!void {
            _ = try c.commands.add(trb);
        }

        /// Tell it that there are commands.
        pub fn go(c: *const Self) void {
            c.regs.write(c.about.doorbells, 0);
        }

        /// The next event, or null.
        fn take(c: *Self) ?Trb {
            const e = c.events.take() orelse return null;
            c.write64(c.about.runtime + event.next, c.events.next() | event_busy);
            return e;
        }

        /// What the oldest command came to, within so many milliseconds.
        pub fn answer(c: *Self, ms: usize) Error!Done {
            const step = 20;
            var waited: usize = 0;
            var seen: usize = 0;
            while (true) {
                if (c.take()) |e| {
                    switch (ring.typeOf(e)) {
                        .command_done => {
                            try c.commands.done(ring.pointer(e));
                            return .{ .code = @intCast(e[2] >> 24), .slot = @intCast(e[3] >> 24) };
                        },
                        .port_change => c.port_changes += 1,
                        // It has lost events, or worse.
                        .controller_event => return error.Failed,
                        else => c.other_events += 1,
                    }
                    seen += 1;
                    if (seen == 4 * events_len) return error.TooManyEvents;
                    continue;
                }
                const status = c.regs.read(c.about.operational + oper.status);
                if (status == 0xffff_ffff) return error.NotThere;
                if (status & status_failed != 0) return error.Failed;
                if (waited == ms * 1000) return error.NoAnswer;
                c.regs.us(step);
                waited += step;
            }
        }

        /// From 1 to `about.ports`.
        pub fn port(c: *const Self, n: u8) Error!Port {
            std.debug.assert(n != 0 and n <= c.about.ports);
            const raw = c.regs.read(c.portAt(n));
            return if (raw == 0xffff_ffff) error.NotThere else .{ .raw = raw };
        }

        fn portAt(c: *const Self, n: u8) usize {
            return c.about.operational + oper.port + 16 * @as(usize, n);
        }

        /// Switch the ports on that are not, and wait until no device has come
        /// or gone for 300 ms, but no longer than two seconds.
        pub fn settle(c: *Self) Error!void {
            for (1..@as(usize, c.about.ports) + 1) |i| {
                const n: u8 = @intCast(i);
                const p = try c.port(n);
                if (!p.powered()) c.regs.write(c.portAt(n), p.raw & ~@as(u32, port_actions) | port_power);
            }
            var before = try c.devices();
            var same: usize = 0;
            for (0..200) |_| {
                c.regs.ms(10);
                const now = try c.devices();
                same = if (now.eql(before)) same + 1 else 0;
                before = now;
                if (same == 30) return;
            }
        }

        fn devices(c: *const Self) Error!std.StaticBitSet(256) {
            var set: std.StaticBitSet(256) = .empty;
            for (1..@as(usize, c.about.ports) + 1) |n| if ((try c.port(@intCast(n))).hasDevice()) set.set(n);
            return set;
        }
    };
}

/// A command that does nothing but be answered.
pub const nothing: Trb = .{ 0, 0, 0, ring.control(.nothing) };

test {
    _ = ring;
    _ = @import("model.zig");
}

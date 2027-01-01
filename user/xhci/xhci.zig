// SPDX-License-Identifier: BSD-2-Clause
//
// A USB controller of the xHCI kind (M20): taken over from the firmware,
// stopped, reset and started again, commands, and what is in its ports. The
// caller fetches the answers. What is done with a device, device.zig has.
// Single-threaded.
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
pub const usb = @import("usb.zig");
pub const keys = @import("keys.zig");
pub const Device = @import("device.zig").Device;
pub const Keyboards = @import("keyboards.zig").Keyboards;
pub const Search = @import("keyboards.zig").Search;

pub const Speed = usb.Speed;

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
    const management = 0x20;
    const moderation = 0x24;
    const table_size = 0x28;
    const table = 0x30;
    const next = 0x38;
    const end = 0x40;
};

const command_run = 1 << 0;
const command_reset = 1 << 1;
const command_interrupts = 1 << 2;
const status_halted = 1 << 0;
/// An access to memory failed, or it has failed itself.
const status_failed = 1 << 2 | 1 << 12;
const status_not_ready = 1 << 11;
/// That there was an interrupt, and that a port changed.
const status_heard = 1 << 3 | 1 << 4;
const interrupt_pending = 1 << 0;
const interrupt_enable = 1 << 1;
/// It had an event that nobody has seen.
const event_busy = 1 << 3;
/// 125 us between interrupts, in units of 250 ns.
const moderation = 500;

const port_enabled = 1 << 1;
const port_reset = 1 << 4;
const port_power = 1 << 9;
const port_came_or_went = 1 << 17;
const port_was_reset = 1 << 21;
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
    /// A command came to nothing (`code` says why).
    Refused,
    /// The port has no device any more, or another one.
    Gone,
    /// There are as many keyboards as there is memory for.
    NoArea,
    /// Devices come and go without an end.
    Unsteady,
    /// The port's reset does not end, or leaves it off.
    PortNotReset,
    /// Not one of the speeds a keyboard has.
    OtherSpeed,
    /// The device will not do what it was asked.
    Stalled,
    /// Something went wrong on the way to the device or back (`code`).
    TransferFailed,
    /// What the device says of itself can't be.
    BadDescriptor,
    /// The controller has set its endpoint up, and it does not run.
    EndpointOff,
};

const most_scratch = 256;
/// Slots for devices, of which it may have up to 255.
const most_slots = 16;

/// Of the memory: a page with the list of the devices' contexts and, in its
/// second half, that of the pages that the controller wants for itself; one with
/// the commands and, in its second half, where the events are; the events; and
/// then those pages, and those for devices (device.zig).
const pages = struct {
    const contexts = 0;
    const commands = 1;
    const events = 2;
    const scratch = 3;
};
const half = page / 2;
pub const commands_len = 32;
pub const events_len = page / ring.trb_bytes;
/// Of those that are set up.
pub const most_keyboards = 4;
/// Devices at a time: those that are kept, and one that is looked at.
pub const areas = most_keyboards + 1;
pub const area_pages = 3;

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
        for (a.parts()) |p| if (regs.len() < p[1]) return error.BadRegisters;
        return a;
    }

    /// The registers that `Controller` uses, and `read`: from and to. Not those
    /// of `lists` and `takeOver`.
    pub fn parts(a: About) [4][2]usize {
        return .{
            .{ 0, reg.end },
            .{ a.operational, a.operational + oper.port + 16 * (@as(usize, a.ports) + 1) },
            .{ a.runtime, a.runtime + event.end },
            .{ a.doorbells, a.doorbells + 4 * (@as(usize, a.slots) + 1) },
        };
    }

    /// How much memory `Controller.init` takes.
    pub fn bytes(a: About) usize {
        return (pages.scratch + @as(usize, a.scratch) + areas * area_pages) * page;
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

pub const Port = struct {
    raw: u32,

    pub fn hasDevice(p: Port) bool {
        return p.raw & 1 != 0;
    }
    pub fn enabled(p: Port) bool {
        return p.raw & port_enabled != 0;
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
        memory: []align(page) volatile u8,
        address: u64,
        /// The endpoints that are listened to, as events have them, and their
        /// events that came while something else was waited for: for `next`,
        /// which tells them first.
        heard_from: [most_keyboards]u32 = @splat(0),
        kept: [most_kept]Trb = undefined,
        kept_from: usize = 0,
        kept_len: usize = 0,
        /// What the last command or transfer that failed came to.
        code: u8 = 0,
        /// It did not answer a command, and may still use a device's memory: no
        /// more devices.
        broken: bool = false,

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
                .memory = memory,
                .address = address,
                .commands = .init(commands, address + pages.commands * page),
                .events = .init(events, address + pages.events * page),
            };

            regs.write(o + oper.slots, c.slots());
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

            // No interrupts yet: the caller asks.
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

        /// From now on it interrupts when there is an event: by the message that
        /// was put into the first entry of its table (MSI-X), or the only one.
        /// After each, `heard`, and then `next` until it has none.
        pub fn interrupts(c: *const Self) Error!void {
            try c.heard();
            const r = c.about.runtime;
            c.regs.write(r + event.management, c.regs.read(r + event.management) & ~@as(u32, interrupt_pending) | interrupt_enable);
            c.regs.write(c.about.operational + oper.command, command_run | command_interrupts);
        }

        /// An interrupt has come. Before the events are looked at: what comes
        /// after that is another one.
        pub fn heard(c: *const Self) Error!void {
            const status = try c.working();
            if (status & status_heard != 0) c.regs.write(c.about.operational + oper.status, status & status_heard);
            const at = c.about.runtime + event.management;
            const m = c.regs.read(at);
            if (m & interrupt_pending != 0) c.regs.write(at, m);
        }

        /// Its status, unless it has failed.
        fn working(c: *const Self) Error!u32 {
            const status = c.regs.read(c.about.operational + oper.status);
            if (status == 0xffff_ffff) return error.NotThere;
            return if (status & status_failed != 0) error.Failed else status;
        }

        /// The next event, or null. Nobody waits for one: a command that is
        /// answered here is one too many. A transfer's is the caller's.
        pub fn next(c: *Self) Error!?Trb {
            const e = c.keptOne() orelse c.take() orelse {
                _ = try c.working();
                return null;
            };
            switch (ring.typeOf(e)) {
                .command_done => return error.OtherEntry,
                .port_change => c.port_changes += 1,
                .controller_event => return error.Failed,
                .transfer_event => {},
                else => c.other_events += 1,
            }
            return e;
        }

        /// One that a keyboard sent while another was seen to. They are older
        /// than what is in the ring.
        fn keptOne(c: *Self) ?Trb {
            if (c.kept_len == 0) return null;
            defer {
                c.kept_from = (c.kept_from + 1) % most_kept;
                c.kept_len -= 1;
            }
            return c.kept[c.kept_from];
        }

        fn keepFor(c: *Self, e: Trb) Error!void {
            if (c.kept_len == most_kept) return error.TooManyEvents;
            c.kept[(c.kept_from + c.kept_len) % most_kept] = e;
            c.kept_len += 1;
        }

        /// The next event, or null.
        fn take(c: *Self) ?Trb {
            const e = c.events.take() orelse return null;
            c.write64(c.about.runtime + event.next, c.events.next() | event_busy);
            return e;
        }

        /// What the oldest command came to, within so many milliseconds.
        pub fn answer(c: *Self, ms: usize) Error!Done {
            const e = try c.wait(.command_done, 0, ms);
            try c.commands.done(ring.pointer(e));
            return .{ .code = @intCast(e[2] >> 24), .slot = @intCast(e[3] >> 24) };
        }

        /// One command, with nothing else under way. The slot it was for.
        pub fn command(c: *Self, trb: Trb) Error!u8 {
            try c.add(trb);
            c.go();
            const d = c.answer(1000) catch |e| {
                c.broken = true;
                return e;
            };
            if (d.code != 1) {
                c.code = d.code;
                return error.Refused;
            }
            return d.slot;
        }

        /// What became of a transfer of that device's endpoint.
        pub fn transferred(c: *Self, slot: u8, endpoint: u5, ms: usize) Error!Trb {
            return c.wait(.transfer_event, @as(u32, slot) << 24 | @as(u32, endpoint) << 16, ms);
        }

        /// Nothing that comes from that endpoint is to be lost from now on.
        pub fn listenTo(c: *Self, slot: u8, endpoint: u5) Error!void {
            const whose = @as(u32, slot) << 24 | @as(u32, endpoint) << 16;
            for (&c.heard_from) |*x| if (x.* == whose or x.* == 0) {
                x.* = whose;
                return;
            };
            return error.NoArea;
        }

        /// What still comes from that device's endpoints is of no use.
        pub fn ignore(c: *Self, slot: u8) void {
            for (&c.heard_from) |*x| if (x.* >> 24 == slot) {
                x.* = 0;
            };
        }

        /// There is something for that device's endpoint to do.
        pub fn knock(c: *const Self, slot: u8, endpoint: u5) void {
            c.regs.write(c.about.doorbells + 4 * @as(usize, slot), endpoint);
        }

        /// The memory for a device, and where the controller finds it.
        pub fn area(c: *const Self, n: usize) struct { []align(page) volatile u8, u64 } {
            std.debug.assert(n < areas);
            const at = (pages.scratch + @as(usize, c.about.scratch) + n * area_pages) * page;
            return .{ @alignCast(c.memory[at..][0 .. area_pages * page]), c.address + at };
        }

        /// Where the controller finds that device's contexts, or 0.
        pub fn setContexts(c: *const Self, slot: u8, address: u64) void {
            const list: [*]volatile u64 = @ptrCast(@alignCast(c.memory[pages.contexts * page ..].ptr));
            list[slot] = address;
        }

        pub fn slots(c: *const Self) u8 {
            return @min(c.about.slots, most_slots);
        }

        /// The next event of that type, and if it is a transfer's, of `whose`.
        fn wait(c: *Self, want: ring.Type, whose: u32, ms: usize) Error!Trb {
            const step = 20;
            var waited: usize = 0;
            var seen: usize = 0;
            while (true) {
                if (c.take()) |e| {
                    const kind = ring.typeOf(e);
                    if (kind == want and (want != .transfer_event or e[3] & 0xff1f_0000 == whose)) return e;
                    switch (kind) {
                        // Nobody waits for one.
                        .command_done => return error.OtherEntry,
                        .port_change => c.port_changes += 1,
                        // It has lost events, or worse.
                        .controller_event => return error.Failed,
                        .transfer_event => if (std.mem.indexOfScalar(u32, &c.heard_from, e[3] & 0xff1f_0000) != null) try c.keepFor(e) else {
                            c.other_events += 1;
                        },
                        else => c.other_events += 1,
                    }
                    seen += 1;
                    if (seen == 4 * events_len) return error.TooManyEvents;
                    continue;
                }
                _ = try c.working();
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

        /// Reset the port, which switches it on for the device in it. What it
        /// says after that is the device's speed. The device may be spoken to.
        pub fn resetPort(c: *Self, n: u8) Error!Port {
            const before = try c.port(n);
            if (!before.hasDevice()) return error.Gone;
            const keep = before.raw & ~@as(u32, port_actions);
            // What is left over from earlier.
            c.regs.write(c.portAt(n), keep | port_was_reset | port_came_or_went);
            c.regs.write(c.portAt(n), keep | port_reset);
            for (0..100) |_| {
                c.regs.ms(10);
                const p = try c.port(n);
                if (!p.hasDevice()) return error.Gone;
                // Some do not say that it is over, but it is.
                if (p.raw & port_was_reset == 0 and p.raw & port_reset != 0) continue;
                c.regs.write(c.portAt(n), p.raw & ~@as(u32, port_actions) | port_was_reset);
                // FreeBSD gives it 10 ms to recover.
                c.regs.ms(50);
                const after = try c.port(n);
                if (!after.hasDevice() or after.raw & port_came_or_went != 0) return error.Gone;
                return if (after.enabled()) after else error.PortNotReset;
            }
            return error.PortNotReset;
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

/// A keyboard has no more reports under way than it has entries for, and each
/// has one event; one more if its endpoint stops.
const most_kept = most_keyboards * (@import("device.zig").reports_waiting + 1);

/// A command that does nothing but be answered.
pub const nothing: Trb = .{ 0, 0, 0, ring.control(.nothing) };

test {
    _ = ring;
    _ = usb;
    _ = keys;
    _ = @import("keyboards.zig");
    _ = @import("model.zig");
}

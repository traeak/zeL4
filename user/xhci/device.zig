// SPDX-License-Identifier: BSD-2-Clause
//
// A device in one of an xHCI controller's own ports (M20): it gets an address,
// says what it is, and, if it is a keyboard, is set up as one. Requests by its
// endpoint 0, one at a time. Single-threaded.
//
// Its contexts are what the controller knows of it, of 32 or 64 bytes each: of
// the device, of endpoint 0, and of two for each other endpoint, out and in.
// In a context for input there is one more before those, which says which count.
//
// Follows FreeBSD's driver (sys/dev/usb/controller/xhci.c and xhci.h, and the
// order of usb_hub.c, usb_device.c and usb_request.c), whose notice this is:
//
// Copyright (c) 2010-2022 Hans Petter Selasky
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
const usb = @import("usb.zig");
const keys = @import("keys.zig");
const xhci = @import("xhci.zig");

const Trb = ring.Trb;
const Error = xhci.Error;
const page = xhci.page;

/// Of the memory for a device: a page with its contexts and, in its second
/// half, the ring of endpoint 0 and the keyboard's reports; one with the
/// contexts for input and, in its last quarter, the ring of the keyboard's
/// endpoint; and one for data.
const at = struct {
    const contexts = 0;
    const control = page / 2;
    const buffers = page / 4 * 3;
    const input = page;
    const reports = page + page / 4 * 3;
    const data = 2 * page;
};
const ring_len = page / 4 / ring.trb_bytes;
/// Reports that the keyboard can send before anybody looks, and the most
/// that is taken of each.
pub const reports_waiting = 8;
const most_report = page / 4 / reports_waiting;
/// So many times in a row its endpoint is started again.
const most_restarts = 3;

/// Of a TRB's last word.
const trb = struct {
    /// An event also when less came than was asked for.
    const short = 1 << 2;
    const interrupt = 1 << 5;
    /// The data is in the TRB.
    const immediate = 1 << 6;
    const in = 1 << 16;
    /// Of a setup: data will come in.
    const data_in = 3 << 16;
};

const code = struct {
    const success = 1;
    const stall = 6;
    const short = 13;
};

/// Endpoint types, as a context has them.
const control_type = 4;
const interrupt_in_type = 7;

/// What came of a transfer of the keyboard's.
pub const Came = union(enum) {
    report: keys.Report,
    /// Fewer bytes than a report has: it says nothing.
    short: usize,
    /// It had stopped, and was started again: reports may be lost.
    restarted,
};

/// The most of a configuration that is looked at.
pub const most_configuration = 1024;

pub fn Device(comptime Controller: type) type {
    return struct {
        const Self = @This();

        c: *Controller,
        memory: []align(page) volatile u8,
        address: u64,
        port: u8,
        speed: usb.Speed,
        slot: u8,
        control: ring.Producer,
        /// Bytes in a packet of endpoint 0.
        packet: u16,
        about: usb.About = undefined,
        configuration: [most_configuration]u8 = undefined,
        configuration_len: usize = 0,
        /// By which the keyboard's reports come, once it is set up.
        reports: ring.Producer = undefined,
        keyboard: usb.Keyboard = undefined,
        /// The buffer of the next report, and how much fits.
        buffer: usize = 0,
        most: u32 = 0,
        restarts: usize = 0,

        /// The device in that port, ready to be asked. It is tried twice, as
        /// some take their time. `area` is its memory, in which no other one is.
        pub fn open(c: *Controller, port: u8, area: usize) Error!Self {
            return attempt(c, port, area) catch |e| switch (e) {
                error.Gone, error.PortNotReset, error.Refused, error.Stalled, error.TransferFailed, error.NoAnswer, error.BadDescriptor => {
                    if (c.broken) return e;
                    c.regs.ms(500);
                    return attempt(c, port, area);
                },
                else => return e,
            };
        }

        fn attempt(c: *Controller, port: u8, area: usize) Error!Self {
            if (c.broken) return error.Failed;
            // The speed is not to be had before the reset.
            const speed = (try c.resetPort(port)).speed();
            switch (speed) {
                .low, .full, .high => {},
                else => return error.OtherSpeed,
            }
            const slot = try c.command(.{ 0, 0, 0, ring.control(.enable_slot) });
            if (slot == 0 or c.slots() < slot) return error.BadRegisters;
            const memory, const address = c.area(area);
            @memset(memory, 0);
            var d: Self = .{
                .c = c,
                .memory = memory,
                .address = address,
                .port = port,
                .speed = speed,
                .slot = slot,
                .control = d: {
                    const entries: *volatile [ring_len]Trb = @ptrCast(@alignCast(memory[at.control..].ptr));
                    break :d .init(entries, address + at.control);
                },
                .packet = speed.firstPacket(),
            };
            errdefer d.close();
            c.setContexts(slot, address + at.contexts);
            d.input(0, 0b11, 1);
            d.inputEndpoint(1, control_type, d.packet, 0, d.control.next());
            _ = try c.command(d.withInput(.address_device));
            // FreeBSD gives it 10 ms to take the address.
            c.regs.ms(10);
            try d.describe();
            return d;
        }

        /// The controller forgets the device, and its memory is free again.
        pub fn close(d: *Self) void {
            if (d.c.broken) return;
            // Why it is closed is of more interest than this.
            const why = d.c.code;
            defer d.c.code = why;
            _ = d.c.command(.{ 0, 0, 0, @as(u32, d.slot) << 24 | ring.control(.disable_slot) }) catch {
                // Whatever it has against that: the memory is not free.
                d.c.broken = true;
                return;
            };
            d.c.setContexts(d.slot, 0);
        }

        /// A command that has the contexts for input.
        fn withInput(d: *const Self, kind: ring.Type) Trb {
            const where = d.address + at.input;
            return .{ @truncate(where), @intCast(where >> 32), 0, @as(u32, d.slot) << 24 | ring.control(kind) };
        }

        fn context(d: *const Self, base: usize, n: usize) *volatile [8]u32 {
            const size: usize = if (d.c.about.wide_contexts) 64 else 32;
            return @ptrCast(@alignCast(d.memory[base + n * size ..].ptr));
        }

        /// Contexts for input: which are dropped and which are added, of which
        /// `last` is the highest, and the device's.
        fn input(d: *const Self, drop: u32, add: u32, last: u5) void {
            const which = d.context(at.input, 0);
            which[0] = drop;
            which[1] = add;
            const device = d.context(at.input, 1);
            device[0] = @as(u32, last) << 27 | @as(u32, @backingInt(d.speed)) << 20;
            device[1] = @as(u32, d.port) << 16;
            device[2] = 0;
            device[3] = 0;
        }

        /// An endpoint's, which begins at `next` in its ring.
        fn inputEndpoint(d: *const Self, n: u5, kind: u3, packet: u16, period: u4, next: u64) void {
            const e = d.context(at.input, @as(usize, n) + 1);
            e[0] = @as(u32, period) << 16;
            // Three errors, and it stops.
            e[1] = @as(u32, packet) << 16 | @as(u32, kind) << 3 | 3 << 1;
            e[2] = @truncate(next);
            e[3] = @intCast(next >> 32);
            // How much a TRB has on average, and all of them in one period.
            e[4] = if (kind == control_type) 8 else @as(u32, packet) << 16 | packet;
        }

        /// Ask the device for something, or tell it. What came is in the
        /// memory until the next request: the device may be lying, but it does
        /// not reach this. A device that stalls can be asked something else.
        pub fn request(d: *Self, setup: usb.Setup) Error![]const volatile u8 {
            return d.requestInto(setup, d.address + at.data);
        }

        /// The same, with the data to some other place, as a bug would: to see
        /// what an IOMMU lets through. What it returns is not that place.
        pub fn requestInto(d: *Self, setup: usb.Setup, where: u64) Error![]const volatile u8 {
            const len = std.mem.readInt(u16, setup[6..8], .little);
            std.debug.assert(len <= page and (len == 0 or setup[0] & 0x80 != 0));
            const data = d.memory[at.data..][0..len];
            @memset(data, 0);
            _ = try d.control.add(.{
                std.mem.readInt(u32, setup[0..4], .little),
                std.mem.readInt(u32, setup[4..8], .little),
                8,
                ring.control(.setup) | trb.immediate | if (len != 0) @as(u32, trb.data_in) else 0,
            });
            const second: ?u64 = if (len == 0) null else try d.control.add(.{ @truncate(where), @intCast(where >> 32), len, ring.control(.data) | trb.in | trb.short });
            // The other way than the data.
            const last = try d.control.add(.{ 0, 0, 0, ring.control(.status) | trb.interrupt | if (len == 0) @as(u32, trb.in) else 0 });
            d.c.knock(d.slot, 1);

            var came: usize = len;
            // One event for data that is short, and one at the end.
            for (0..2) |_| {
                const e = try d.c.transferred(d.slot, 1, 1000);
                const what: u8 = @intCast(e[2] >> 24);
                if (what == code.short and ring.pointer(e) == second) {
                    const missing = e[2] & 0xff_ffff;
                    if (len < missing) return error.TransferFailed;
                    came = len - missing;
                    continue;
                }
                if (what == code.success and ring.pointer(e) == last) {
                    d.control.forget();
                    return data[0..came];
                }
                d.c.code = what;
                if (what != code.stall) return error.TransferFailed;
                // Endpoint 0 has stopped, and goes on behind this request.
                const slot = @as(u32, d.slot) << 24 | 1 << 16;
                _ = try d.c.command(.{ 0, 0, 0, slot | ring.control(.reset_endpoint) });
                d.control.forget();
                const next = d.control.next();
                _ = try d.c.command(.{ @truncate(next), @intCast(next >> 32), 0, slot | ring.control(.set_dequeue) });
                d.c.code = code.stall;
                return error.Stalled;
            }
            return error.TransferFailed;
        }

        /// So many bytes of a descriptor, in `to`: the device can't change
        /// them there. How many came.
        fn descriptor(d: *Self, kind: usb.Kind, to: []u8) Error!usize {
            const came = try d.request(usb.getDescriptor(kind, @intCast(to.len)));
            for (to[0..came.len], came) |*x, y| x.* = y;
            return came.len;
        }

        fn describe(d: *Self) Error!void {
            var buffer: [usb.About.bytes]u8 = undefined;
            // The size of its packets is in the first eight, which always fit in one.
            if (try d.descriptor(.device, buffer[0..8]) != 8 or buffer[1] != @backingInt(usb.Kind.device)) return error.BadDescriptor;
            const packet = buffer[7];
            if (!d.speed.allowsPacket(packet)) return error.BadDescriptor;
            if (packet != d.packet) {
                d.packet = packet;
                d.input(0, 0b11, 1);
                d.inputEndpoint(1, control_type, packet, 0, d.control.next());
                _ = try d.c.command(d.withInput(.evaluate_context));
            }
            const n = try d.descriptor(.device, &buffer);
            d.about = usb.About.parse(buffer[0..n]) orelse return error.BadDescriptor;
            const head = d.configuration[0..usb.configuration_bytes];
            const total = usb.totalLength(head[0..try d.descriptor(.configuration, head)]) orelse return error.BadDescriptor;
            d.configuration_len = try d.descriptor(.configuration, d.configuration[0..@min(total, most_configuration)]);
            if (usb.totalLength(d.descriptors()) == null) return error.BadDescriptor;
        }

        /// All that it says of its first configuration.
        pub fn descriptors(d: *const Self) []const u8 {
            return d.configuration[0..d.configuration_len];
        }

        /// Set it up as that keyboard of its (usb.findKeyboard). Its reports
        /// have a fixed form then. None comes before `listen`.
        pub fn setUp(d: *Self, k: usb.Keyboard) Error!void {
            _ = try d.request(usb.setConfiguration(k.configuration));
            const entries: *volatile [ring_len]Trb = @ptrCast(@alignCast(d.memory[at.reports..].ptr));
            const reports: ring.Producer = .init(entries, d.address + at.reports);
            const n = k.index();
            // Some controllers want one dropped before it is added.
            d.input(@as(u32, 1) << n, @as(u32, 1) << n | 1, n);
            d.inputEndpoint(n, interrupt_in_type, k.packet, k.period(d.speed), reports.next());
            _ = try d.c.command(d.withInput(.configure_endpoints));
            if (d.context(at.contexts, n)[0] & 7 != 1) return error.EndpointOff;
            _ = try d.request(usb.setBootProtocol(k.interface));
            // It does not have to know this one.
            _ = d.request(usb.setIdle(k.interface)) catch |e| if (e != error.Stalled) return e;
            d.reports = reports;
            d.keyboard = k;
        }

        /// Have it send reports from now on. What comes while the controller is
        /// asked for something else is kept for `Controller.next`.
        pub fn listen(d: *Self) Error!void {
            // Not less than one of its packets, or a longer one is an error.
            if (most_report < d.keyboard.packet) return error.BadDescriptor;
            d.most = @max(@as(u32, d.keyboard.packet), @sizeOf(keys.Report));
            d.buffer = 0;
            try d.c.listenTo(d.slot, d.keyboard.index());
            for (0..reports_waiting) |i| try d.wantReport(i);
            d.c.knock(d.slot, d.keyboard.index());
        }

        fn wantReport(d: *Self, n: usize) Error!void {
            @memset(d.memory[at.buffers + n * most_report ..][0..most_report], 0);
            const where = d.address + at.buffers + n * most_report;
            _ = try d.reports.add(.{ @truncate(where), @intCast(where >> 32), d.most, ring.control(.normal) | trb.short | trb.interrupt });
        }

        /// What this event (Controller.next) says of the keyboard, or null: it
        /// is another's.
        pub fn arrived(d: *Self, e: Trb) Error!?Came {
            const n = d.keyboard.index();
            if (ring.typeOf(e) != .transfer_event or e[3] & 0xff1f_0000 != @as(u32, d.slot) << 24 | @as(u32, n) << 16) return null;
            const what: u8 = @intCast(e[2] >> 24);
            if (what != code.success and what != code.short) {
                d.c.code = what;
                try d.restart();
                return .restarted;
            }
            try d.reports.done(ring.pointer(e));
            const missing = e[2] & 0xff_ffff;
            if (d.most < missing) return error.TransferFailed;
            // It is copied once: what is looked at does not change any more.
            var report: keys.Report = undefined;
            for (&report, d.memory[at.buffers + d.buffer * most_report ..][0..report.len]) |*x, y| x.* = y;
            try d.wantReport(d.buffer);
            d.buffer = (d.buffer + 1) % reports_waiting;
            d.c.knock(d.slot, n);
            if (d.most - missing < report.len) return .{ .short = d.most - missing };
            d.restarts = 0;
            return .{ .report = report };
        }

        /// The keyboard's endpoint has stopped with an error, and nothing more
        /// comes from it. Start it anew.
        fn restart(d: *Self) Error!void {
            if (d.restarts == most_restarts) return error.TransferFailed;
            d.restarts += 1;
            // Until `listen`: its entries so far do not count any more.
            d.c.ignore(d.slot);
            if (!(try d.c.port(d.port)).enabled()) return error.Gone;
            const n = d.keyboard.index();
            const which = @as(u32, d.slot) << 24 | @as(u32, n) << 16;
            _ = try d.c.command(.{ 0, 0, 0, which | ring.control(.reset_endpoint) });
            // The device has to know too, or its packets are taken for old ones.
            _ = try d.request(usb.clearHalt(d.keyboard.endpoint));
            d.reports.forget();
            const next = d.reports.next();
            _ = try d.c.command(.{ @truncate(next), @intCast(next >> 32), 0, which | ring.control(.set_dequeue) });
            try d.listen();
        }
    };
}

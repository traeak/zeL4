// SPDX-License-Identifier: BSD-2-Clause
//
// What a USB device is asked, and what it says about itself (M20): requests,
// and descriptors, of which nothing is taken for granted. Pure: nothing here
// touches a register, so it has host tests. Single-threaded.
//
// Follows FreeBSD's usb.h, usb_parse.c and usb_request.c (sys/dev/usb), whose
// notice this is:
//
// Copyright (c) 1998 The NetBSD Foundation, Inc. All rights reserved.
// Copyright (c) 1998 Lennart Augustsson. All rights reserved.
// Copyright (c) 2008-2020 Hans Petter Selasky. All rights reserved.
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

    /// A packet of endpoint 0 before the device has said more.
    pub fn firstPacket(s: Speed) u16 {
        return if (s == .high) 64 else 8;
    }

    /// Whether a device of that speed can have such packets there.
    pub fn allowsPacket(s: Speed, bytes: u16) bool {
        return switch (s) {
            .low => bytes == 8,
            .full => bytes == 8 or bytes == 16 or bytes == 32 or bytes == 64,
            .high => bytes == 64,
            else => false,
        };
    }

    /// The most in a packet of an endpoint that is asked at intervals.
    fn mostAtIntervals(s: Speed) u16 {
        return switch (s) {
            .low => 8,
            .full => 64,
            else => 1024,
        };
    }
};

pub const Setup = [8]u8;

pub const Kind = enum(u8) { device = 1, configuration = 2, interface = 4, endpoint = 5, _ };

fn request(to: u8, what: u8, value: u16, index: u16, length: u16) Setup {
    var s: Setup = .{ to, what, 0, 0, 0, 0, 0, 0 };
    std.mem.writeInt(u16, s[2..4], value, .little);
    std.mem.writeInt(u16, s[4..6], index, .little);
    std.mem.writeInt(u16, s[6..8], length, .little);
    return s;
}

pub fn getDescriptor(kind: Kind, length: u16) Setup {
    return request(0x80, 6, @as(u16, @backingInt(kind)) << 8, 0, length);
}

pub fn setConfiguration(n: u8) Setup {
    return request(0, 9, n, 0, 0);
}

/// The reports whose form is fixed.
pub fn setBootProtocol(interface: u8) Setup {
    return request(0x21, 0x0b, 0, interface, 0);
}

/// Reports only when something has changed.
pub fn setIdle(interface: u8) Setup {
    return request(0x21, 0x0a, 0, interface, 0);
}

/// An endpoint that has stalled goes on after this.
pub fn clearHalt(endpoint: u8) Setup {
    return request(0x02, 1, 0, endpoint, 0);
}

pub const About = struct {
    vendor: u16,
    product: u16,
    class: u8,
    configurations: u8,

    pub const bytes = 18;

    pub fn parse(d: []const u8) ?About {
        if (d.len < bytes or d[0] < bytes or d[1] != @backingInt(Kind.device)) return null;
        return .{
            .vendor = std.mem.readInt(u16, d[8..10], .little),
            .product = std.mem.readInt(u16, d[10..12], .little),
            .class = d[4],
            .configurations = d[17],
        };
    }
};

/// The first descriptor of a configuration, and with it the length of all.
pub const configuration_bytes = 9;

pub fn totalLength(d: []const u8) ?u16 {
    if (d.len < configuration_bytes or d[0] < configuration_bytes or d[1] != @backingInt(Kind.configuration)) return null;
    const total = std.mem.readInt(u16, d[2..4], .little);
    return if (total < configuration_bytes) null else total;
}

/// The descriptors of a configuration, one after the other. It ends at the
/// first that leads out of it, or that is too short to be one.
pub const Walk = struct {
    all: []const u8,

    pub fn next(w: *Walk) ?[]const u8 {
        if (w.all.len < 3) return null;
        const len = w.all[0];
        if (len < 3 or w.all.len < len) return null;
        defer w.all = w.all[len..];
        return w.all[0..len];
    }
};

pub const Interface = struct {
    number: u8,
    alternate: u8,
    class: u8,
    subclass: u8,
    protocol: u8,

    pub fn parse(d: []const u8) ?Interface {
        if (d.len < 9 or d[1] != @backingInt(Kind.interface)) return null;
        return .{ .number = d[2], .alternate = d[3], .class = d[5], .subclass = d[6], .protocol = d[7] };
    }

    /// One whose reports have a fixed form.
    pub fn isKeyboard(i: Interface) bool {
        return i.class == 3 and i.subclass == 1 and i.protocol == 1 and i.alternate == 0;
    }
};

pub const Keyboard = struct {
    configuration: u8,
    interface: u8,
    /// Its number, with bit 7 for its direction, in.
    endpoint: u8,
    packet: u16,
    /// As it says it.
    interval: u8,

    /// The endpoint among the contexts of a device.
    pub fn index(k: Keyboard) u5 {
        return @intCast(2 * (k.endpoint & 0xf) + 1);
    }

    /// The interval as a power of two of 125 us, not longer than asked for.
    pub fn period(k: Keyboard, speed: Speed) u4 {
        const n = @max(k.interval, 1);
        return switch (speed) {
            // In milliseconds.
            .low, .full => std.math.log2_int(u16, @as(u16, n) * 8),
            else => @intCast(@min(n, 16) - 1),
        };
    }
};

/// The first keyboard of a configuration that has the endpoint it takes.
pub fn findKeyboard(configuration: []const u8, speed: Speed) ?Keyboard {
    if (totalLength(configuration) == null) return null;
    var w: Walk = .{ .all = configuration };
    var here: ?Interface = null;
    while (w.next()) |d| {
        if (d[1] == @backingInt(Kind.interface)) {
            here = Interface.parse(d);
            continue;
        }
        const i = here orelse continue;
        if (!i.isKeyboard() or d[1] != @backingInt(Kind.endpoint) or d.len < 7) continue;
        const packet = std.mem.readInt(u16, d[4..6], .little) & 0x7ff;
        // In, and asked at intervals.
        if (d[2] & 0x80 == 0 or d[2] & 0xf == 0 or d[3] & 3 != 3) continue;
        if (packet == 0 or speed.mostAtIntervals() < packet) continue;
        return .{ .configuration = configuration[5], .interface = i.number, .endpoint = d[2] & 0x8f, .packet = packet, .interval = d[6] };
    }
    return null;
}

const testing = std.testing;

/// The keyboard of the test machine (HP, 0d62:3f41), as its Linux has them
/// in /sys/bus/usb/devices/3-2/descriptors (2026-12-31).
pub const hp = struct {
    pub const device = [_]u8{ 0x12, 0x01, 0x00, 0x02, 0x00, 0x00, 0x00, 0x08, 0x62, 0x0d, 0x41, 0x3f, 0x08, 0x34, 0x01, 0x02, 0x00, 0x01 };
    pub const configuration = [_]u8{
        0x09, 0x02, 0x3b, 0x00, 0x02, 0x01, 0x00, 0xa0, 0x32,
        0x09, 0x04, 0x00, 0x00, 0x01, 0x03, 0x01, 0x01, 0x00,
        0x09, 0x21, 0x11, 0x01, 0x00, 0x01, 0x22, 0x4f, 0x00,
        0x07, 0x05, 0x81, 0x03, 0x08, 0x00, 0x0a, 0x09, 0x04,
        0x01, 0x00, 0x01, 0x03, 0x00, 0x00, 0x00, 0x09, 0x21,
        0x11, 0x01, 0x00, 0x01, 0x22, 0x34, 0x00, 0x07, 0x05,
        0x82, 0x03, 0x03, 0x00, 0x0a,
    };
};

test "the keyboard of the test machine" {
    const a = About.parse(&hp.device).?;
    try testing.expectEqual(About{ .vendor = 0x0d62, .product = 0x3f41, .class = 0, .configurations = 1 }, a);
    try testing.expectEqual(hp.configuration.len, totalLength(&hp.configuration).?);
    const k = findKeyboard(&hp.configuration, .low).?;
    try testing.expectEqual(Keyboard{ .configuration = 1, .interface = 0, .endpoint = 0x81, .packet = 8, .interval = 10 }, k);
    try testing.expectEqual(3, k.index());
    // 8 ms, for 10.
    try testing.expectEqual(6, k.period(.low));
}

test "descriptors that are cut off, too long, or go nowhere" {
    // Wherever it ends: no more than it has, and the keyboard once its endpoint is whole.
    for (0..hp.configuration.len + 1) |n| {
        const part = try testing.allocator.dupe(u8, hp.configuration[0..n]);
        defer testing.allocator.free(part);
        try testing.expectEqual(34 <= n, findKeyboard(part, .low) != null);
        var w: Walk = .{ .all = part };
        var sum: usize = 0;
        while (w.next()) |d| sum += d.len;
        try testing.expect(sum <= n);
    }
    // One that leads to itself, to its own middle, or behind the end.
    for ([_]u8{ 0, 1, 2, 0xff }) |len| {
        var c = hp.configuration;
        c[18] = len;
        try testing.expectEqual(null, findKeyboard(&c, .low));
    }
    for (0..About.bytes) |n| try testing.expectEqual(null, About.parse(hp.device[0..n]));
    var d = hp.device;
    d[1] = 2;
    try testing.expectEqual(null, About.parse(&d));
    var c = hp.configuration;
    c[2] = 8;
    try testing.expectEqual(null, totalLength(&c));
    try testing.expectEqual(null, findKeyboard(&c, .low));
}

test "what is no keyboard" {
    // Each byte that makes it one.
    for ([_]struct { usize, u8 }{
        .{ 12, 1 }, // another alternate setting
        .{ 14, 8 }, // a disk
        .{ 15, 0 }, // no fixed reports
        .{ 16, 2 }, // a mouse
        .{ 29, 0x01 }, // out
        .{ 29, 0x80 }, // endpoint 0
        .{ 30, 0x02 }, // not at intervals
        .{ 31, 0 }, // no bytes
        .{ 31, 9 }, // more than a device of 1.5 Mb/s can send
    }) |case| {
        var c = hp.configuration;
        c[case[0]] = case[1];
        try testing.expectEqual(null, findKeyboard(&c, .low));
    }
    // Endpoints of the interface after it are not the keyboard's.
    var c = hp.configuration;
    c[28] = 0x24;
    try testing.expectEqual(null, findKeyboard(&c, .low));
}

test "intervals" {
    var k = findKeyboard(&hp.configuration, .low).?;
    for ([_]struct { u8, Speed, u4 }{
        .{ 0, .full, 3 }, .{ 1, .low, 3 },  .{ 7, .full, 5 }, .{ 8, .full, 6 },   .{ 255, .low, 10 },
        .{ 0, .high, 0 }, .{ 1, .high, 0 }, .{ 7, .high, 6 }, .{ 16, .high, 15 }, .{ 255, .high, 15 },
    }) |case| {
        k.interval = case[0];
        try testing.expectEqual(case[2], k.period(case[1]));
    }
}

test "requests" {
    try testing.expectEqual(Setup{ 0x80, 6, 0, 2, 0, 0, 0x3b, 1 }, getDescriptor(.configuration, 0x13b));
    try testing.expectEqual(Setup{ 0, 9, 1, 0, 0, 0, 0, 0 }, setConfiguration(1));
    try testing.expectEqual(Setup{ 0x21, 0x0b, 0, 0, 2, 0, 0, 0 }, setBootProtocol(2));
    try testing.expectEqual(Setup{ 0x21, 0x0a, 0, 0, 2, 0, 0, 0 }, setIdle(2));
}

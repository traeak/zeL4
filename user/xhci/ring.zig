// SPDX-License-Identifier: BSD-2-Clause
//
// The rings by which an xHCI controller is told what to do, and tells what it
// did (M20). Whose an entry is, its cycle bit says: it is turned over with
// each round. Pure: nothing here touches a register, so it has host tests.
// Single-threaded.
//
// Follows FreeBSD's driver (sys/dev/usb/controller/xhci.c and xhci.h), whose
// notice this is:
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

/// An entry: an address or data, a length and a result, and what it is.
pub const Trb = [4]u32;
pub const trb_bytes = 16;

pub const Type = enum(u6) {
    normal = 0x01,
    setup = 0x02,
    data = 0x03,
    status = 0x04,
    link = 0x06,
    enable_slot = 0x09,
    disable_slot = 0x0a,
    address_device = 0x0b,
    configure_endpoints = 0x0c,
    evaluate_context = 0x0d,
    reset_endpoint = 0x0e,
    set_dequeue = 0x10,
    nothing = 0x17,
    transfer_event = 0x20,
    command_done = 0x21,
    port_change = 0x22,
    controller_event = 0x25,
    _,
};

const cycle_bit = 1;
/// Of a link: from there on the cycle bit is turned over.
const toggle_bit = 2;

pub fn typeOf(trb: Trb) Type {
    return @fromBackingInt(@as(u6, @truncate(trb[3] >> 10)));
}

pub fn control(kind: Type) u32 {
    return @as(u32, @backingInt(kind)) << 10;
}

pub fn pointer(trb: Trb) u64 {
    return @as(u64, trb[1]) << 32 | trb[0];
}

pub const Error = error{
    /// As many are under way as it can have.
    Full,
    /// The controller speaks of an entry that is not the next one to be done.
    OtherEntry,
};

/// A ring that we fill and the controller empties. The last entry leads back
/// to the first.
pub const Producer = struct {
    entries: []volatile Trb,
    address: u64,
    /// The next to fill, and the first that is not done.
    at: usize = 0,
    oldest: usize = 0,
    under_way: usize = 0,
    cycle: u1 = 1,

    /// The memory is where the controller finds `address`.
    pub fn init(entries: []volatile Trb, address: u64) Producer {
        std.debug.assert(3 <= entries.len and address % 64 == 0);
        for (entries) |*e| e.* = @splat(0);
        const last = &entries[entries.len - 1];
        last[0] = @truncate(address);
        last[1] = @intCast(address >> 32);
        return .{ .entries = entries, .address = address };
    }

    /// How many can be under way.
    pub fn room(p: *const Producer) usize {
        // One stays free, besides the link.
        return p.entries.len - 2;
    }

    /// Where it is, for the controller. Its cycle bit is ours.
    pub fn add(p: *Producer, trb: Trb) Error!u64 {
        if (p.under_way == p.room()) return error.Full;
        const e = &p.entries[p.at];
        const where = p.address + p.at * trb_bytes;
        for (0..3) |i| e[i] = trb[i];
        // Last: with this it is the controller's.
        e[3] = trb[3] & ~@as(u32, cycle_bit) | p.cycle;
        p.under_way += 1;
        p.at += 1;
        if (p.at == p.entries.len - 1) {
            p.entries[p.at][3] = control(.link) | toggle_bit | p.cycle;
            p.at = 0;
            p.cycle ^= 1;
        }
        return where;
    }

    /// The controller says that the one there is done. They are done in order.
    pub fn done(p: *Producer, where: u64) Error!void {
        if (p.under_way == 0 or where != p.address + p.oldest * trb_bytes) return error.OtherEntry;
        p.under_way -= 1;
        p.oldest += 1;
        if (p.oldest == p.entries.len - 1) p.oldest = 0;
    }

    /// None of those under way matters any more: the controller is done with
    /// them, or is told to go on from `next`.
    pub fn forget(p: *Producer) void {
        p.under_way = 0;
        p.oldest = p.at;
    }

    /// Where the next one will be, with its cycle bit.
    pub fn next(p: *const Producer) u64 {
        return p.address + p.at * trb_bytes | p.cycle;
    }
};

/// The ring that the controller fills, in one piece and without a link.
pub const Consumer = struct {
    entries: []const volatile Trb,
    address: u64,
    at: usize = 0,
    cycle: u1 = 1,

    /// The memory is zeros.
    pub fn init(entries: []const volatile Trb, address: u64) Consumer {
        std.debug.assert(16 <= entries.len and address % 64 == 0);
        return .{ .entries = entries, .address = address };
    }

    /// The next one, if there is one. The controller is to be told (next).
    pub fn take(c: *Consumer) ?Trb {
        const e = &c.entries[c.at];
        // First: the rest is there when this says so.
        const last = e[3];
        if (last & cycle_bit != c.cycle) return null;
        const trb: Trb = .{ e[0], e[1], e[2], last };
        c.at += 1;
        if (c.at == c.entries.len) {
            c.at = 0;
            c.cycle ^= 1;
        }
        return trb;
    }

    /// Where the next one will be: all before it is read.
    pub fn next(c: *const Consumer) u64 {
        return c.address + c.at * trb_bytes;
    }
};

const testing = std.testing;

test "a ring we fill" {
    var memory: [5]Trb = @splat(@splat(0xffff_ffff));
    var p: Producer = .init(&memory, 0x1_0000_0040);
    try testing.expectEqual(Trb{ 0x40, 1, 0, 0 }, memory[4]);
    try testing.expectEqual(3, p.room());
    try testing.expectError(error.OtherEntry, p.done(0x1_0000_0040));
    // Whatever cycle bit it is given.
    try testing.expectEqual(0x1_0000_0040, try p.add(.{ 1, 2, 3, control(.nothing) }));
    try testing.expectEqual(0x1_0000_0050, try p.add(.{ 1, 2, 3, control(.nothing) | 1 }));
    try testing.expectEqual(Trb{ 1, 2, 3, 0x17 << 10 | 1 }, memory[0]);
    try testing.expectEqual(memory[0], memory[1]);
    _ = try p.add(.{ 7, 0, 0, 0 });
    try testing.expectError(error.Full, p.add(.{ 8, 0, 0, 0 }));
    // Not in order, not at an entry, and the link is none.
    for ([_]u64{ 0x1_0000_0050, 0x1_0000_0041, 0x40, 0x1_0000_0080 }) |w| try testing.expectError(error.OtherEntry, p.done(w));
    try p.done(0x1_0000_0040);
    // The last before the link: that is the controller's now too.
    try testing.expectEqual(0, memory[4][3]);
    try testing.expectEqual(0x1_0000_0070, try p.add(.{ 9, 0, 0, 0 }));
    try testing.expectEqual(0x06 << 10 | 2 | 1, memory[4][3]);
    for ([_]u64{ 0x1_0000_0050, 0x1_0000_0060, 0x1_0000_0070 }) |w| try p.done(w);
    try testing.expectError(error.OtherEntry, p.done(0x1_0000_0080));
    // The second round has the other cycle bit.
    try testing.expectEqual(0x1_0000_0040, try p.add(.{ 5, 0, 0, control(.nothing) | 1 }));
    try testing.expectEqual(Trb{ 5, 0, 0, 0x17 << 10 }, memory[0]);
    try p.done(0x1_0000_0040);
    for (0..3) |_| try p.done(try p.add(@splat(0)));
    try testing.expectEqual(0x06 << 10 | 2, memory[4][3]);
    try testing.expectEqual(1, p.cycle);
}

test "a ring that is told to forget" {
    var memory: [5]Trb = @splat(@splat(0));
    var p: Producer = .init(&memory, 0x40);
    try testing.expectEqual(0x41, p.next());
    for (0..3) |_| _ = try p.add(@splat(0));
    try testing.expectEqual(0x71, p.next());
    p.forget();
    try testing.expectError(error.OtherEntry, p.done(0x40));
    try p.done(try p.add(@splat(0)));
    // Round the end: the other cycle bit.
    try testing.expectEqual(0x40, p.next());
    p.forget();
    for (0..3) |_| _ = try p.add(@splat(0));
}

test "a ring we empty" {
    var memory: [16]Trb = @splat(@splat(0));
    var c: Consumer = .init(&memory, 0x1000);
    try testing.expectEqual(null, c.take());
    for (0..5) |round| {
        const cycle: u32 = @intCast((round + 1) % 2);
        for (0..16) |i| {
            try testing.expectEqual(null, c.take());
            try testing.expectEqual(0x1000 + 16 * i, c.next());
            memory[i] = .{ @intCast(i), 3, 4, control(.command_done) | cycle };
            const trb = c.take().?;
            try testing.expectEqual(0x3_0000_0000 + i, pointer(trb));
            try testing.expectEqual(.command_done, typeOf(trb));
        }
    }
}

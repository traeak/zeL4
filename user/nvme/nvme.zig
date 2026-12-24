// SPDX-License-Identifier: BSD-2-Clause
//
// An NVMe disk (M14), written from the NVM Express Base Specification, revision
// 2.0, and the NVM Command Set Specification: a controller brought up from
// whatever state the firmware left it in, and namespace 1 read and written
// through one pair of queues. The caller fetches the answers. Single-threaded.
//
// It is used like virtio.blk.Disk.

const std = @import("std");
const queue = @import("queue.zig");

pub const Pair = queue.Pair;
pub const page = queue.page;
/// Blocks of another size are refused.
pub const sector = 512;

/// The registers before the first doorbell, and what a driver of one pair of
/// queues needs: the two doorbells of that and of the admin queues.
pub const registers_len = 0x2000;

const reg = struct {
    const capabilities = 0x00;
    const configuration = 0x14;
    const status = 0x1c;
    const admin_sizes = 0x24;
    const admin_commands = 0x28;
    const admin_completions = 0x30;
    const doorbells = 0x1000;
};

const admin = struct {
    const create_commands = 0x01;
    const create_completions = 0x05;
    const identify = 0x06;
};

/// PCI class, subclass and programming interface.
pub const class = 0x010802;

/// Whether the controller is on, or about to be, or not off yet.
pub fn isOn(registers: []const volatile u8) bool {
    const r: [*]const volatile u32 = @ptrCast(@alignCast(registers.ptr));
    return (r[reg.configuration / 4] | r[reg.status / 4]) & 1 != 0;
}

pub const Kind = enum(u8) { flush = 0, write = 1, read = 2, _ };

pub const Status = enum { ok, io_error, unsupported };
pub const Answer = struct { token: u16, status: Status };

pub const Error = queue.Error || error{
    /// It does not stop or start in the time it says it takes, or has failed.
    NoAnswer,
    /// It can't have pages of 4 KiB, queues of this size, or these commands.
    Features,
    /// It did not do a command that brings it up.
    Refused,
    /// No namespace 1, or its blocks are not of 512 bytes and nothing else.
    BadNamespace,
    /// Some of it is behind the disk's last sector, or there is none of it.
    OutsideDisk,
    /// More than a command can have, or at an odd address.
    BadParts,
    /// The disk can't do it.
    Unsupported,
};

/// Of the memory: a page for each ring, one for what the controller says about
/// itself, and one for lists of pages.
const pages = struct {
    const admin_commands = 0;
    const admin_completions = 1;
    const commands = 2;
    const completions = 3;
    const answer = 4;
    const lists = 5;
};
pub const bytes = 6 * page;
/// Entries of a command's list: it can have one page more.
const list_len = 16;

pub fn Disk(comptime max: u16) type {
    if (page < @as(usize, max) * list_len * 8 or page < @as(usize, max) * queue.command_bytes) @compileError("too many");
    return struct {
        const Self = @This();

        registers: [*]volatile u8,
        /// From one doorbell to the next.
        stride: usize,
        queue: Pair(max),
        memory: [*]align(4096) volatile u8,
        address: u64,
        /// In sectors.
        capacity: u64,
        /// The most bytes in a command.
        most: u64,

        /// Bring the controller up. It may be a bus master by now, and reaches
        /// the memory. Completions raise that entry of the MSI-X table.
        pub fn init(registers: []volatile u8, memory: []align(4096) volatile u8, address: u64, size: u16, vector: u16) Error!Self {
            if (registers.len < registers_len or memory.len < bytes or address % page != 0) return error.BadSize;
            var d: Self = .{
                .registers = registers.ptr,
                .stride = undefined,
                .queue = undefined,
                .memory = memory.ptr,
                .address = address,
                .capacity = undefined,
                .most = undefined,
            };
            const cap = @as(u64, d.at(u32, reg.capabilities + 4).*) << 32 | d.at(u32, reg.capabilities).*;
            d.stride = @as(usize, 4) << @intCast(cap >> 32 & 0xf);
            // The largest queue less one; the NVM command set; 4 KiB pages.
            if (cap & 0xffff < size - 1 or cap >> 37 & 1 == 0 or cap >> 48 & 0xf != 0) return error.Features;
            if (registers_len < reg.doorbells + 4 * d.stride) return error.Features;

            // The firmware may have used it, and its queues are who knows where.
            d.at(u32, reg.configuration).* = 0;
            try d.settle(cap, 0);
            var own: Pair(max) = try .init(d.part(pages.admin_commands), d.part(pages.admin_completions), size);
            d.at(u32, reg.admin_sizes).* = @as(u32, size - 1) << 16 | (size - 1);
            halves(d.at([2]u32, reg.admin_commands), address + pages.admin_commands * page);
            halves(d.at([2]u32, reg.admin_completions), address + pages.admin_completions * page);
            // Entries of 16 and 64 bytes, and on.
            d.at(u32, reg.configuration).* = 4 << 20 | 6 << 16 | 1;
            try d.settle(cap, 1);

            const answer = address + pages.answer * page;
            const about = d.part(pages.answer);
            try d.command(cap, &own, .{ .opcode = admin.identify, .data = .{ answer, 0 }, .words = .{ 1, 0, 0, 0, 0, 0 } });
            // 2 to the power of this, in pages, or no limit.
            const mdts = about[77];
            d.most = @min(list_len * page, if (mdts == 0 or 32 < mdts) std.math.maxInt(u64) else @as(u64, page) << @intCast(mdts));
            @memset(about, 0);
            try d.command(cap, &own, .{ .opcode = admin.identify, .namespace = 1, .data = .{ answer, 0 } });
            d.capacity = try size512(about);

            d.queue = try .init(d.part(pages.commands), d.part(pages.completions), size);
            const id_and_size = @as(u32, size - 1) << 16 | 1;
            // In one piece, with interrupts.
            try d.command(cap, &own, .{ .opcode = admin.create_completions, .data = .{ address + pages.completions * page, 0 }, .words = .{ id_and_size, @as(u32, vector) << 16 | 3, 0, 0, 0, 0 } });
            // In one piece, completed in the queue just made.
            try d.command(cap, &own, .{ .opcode = admin.create_commands, .data = .{ address + pages.commands * page, 0 }, .words = .{ id_and_size, 1 << 16 | 1, 0, 0, 0, 0 } });
            return d;
        }

        fn at(d: *const Self, comptime T: type, offset: usize) *volatile T {
            return @ptrCast(@alignCast(d.registers + offset));
        }

        fn part(d: *const Self, n: usize) []align(4096) volatile u8 {
            return @alignCast(d.memory[n * page ..][0..page]);
        }

        fn doorbell(d: *const Self, n: usize) *volatile u32 {
            return d.at(u32, reg.doorbells + n * d.stride);
        }

        /// Wait for it to be ready, or not. CAP has how long that may take, in
        /// halves of a second. A read of a register takes a while: this is at
        /// least as long.
        fn settle(d: *const Self, cap: u64, ready: u1) Error!void {
            for (0..((cap >> 24 & 0xff) + 1) * 5_000_000) |_| {
                const s = d.at(u32, reg.status).*;
                // All ones: it is not there any more. Bit 1: it has failed.
                if (s == 0xffff_ffff or ready == 1 and s & 2 != 0) return error.NoAnswer;
                if (s & 1 == ready) return;
            }
            return error.NoAnswer;
        }

        /// One command to the admin queue, done when this returns.
        fn command(d: *const Self, cap: u64, own: *Pair(max), c: queue.Command) Error!void {
            const token = try own.add(c);
            d.doorbell(0).* = own.tail;
            for (0..((cap >> 24 & 0xff) + 1) * 5_000_000) |_| {
                if (try own.take()) |done| {
                    d.doorbell(1).* = own.head;
                    if (done.token != token) return error.Broken;
                    return if (done.status == 0) {} else error.Refused;
                }
                // Reading this also takes time, and tells of a failure.
                const s = d.at(u32, reg.status).*;
                if (s == 0xffff_ffff or s & 2 != 0) return error.NoAnswer;
            }
            return error.NoAnswer;
        }

        /// Read sectors to memory the device reaches at that address.
        pub fn read(d: *Self, first: u64, count: u32, data: u64) Error!u16 {
            return d.ask(.read, first, try d.length(first, count), data);
        }

        pub fn write(d: *Self, first: u64, count: u32, data: u64) Error!u16 {
            return d.ask(.write, first, try d.length(first, count), data);
        }

        /// Have what was written before, and answered, outlast a power cut.
        pub fn flush(d: *Self) Error!u16 {
            return d.ask(.flush, 0, 0, 0);
        }

        fn length(d: *const Self, first: u64, count: u32) Error!u32 {
            if (count == 0 or d.capacity < first or d.capacity - first < count) return error.OutsideDisk;
            return std.math.mul(u32, count, sector) catch error.BadParts;
        }

        /// A request as it is. The checks are those above, and the device's.
        pub fn ask(d: *Self, kind: Kind, first: u64, len: u32, data: u64) Error!u16 {
            var c: queue.Command = .{ .opcode = @backingInt(kind), .namespace = 1 };
            if (len != 0) {
                if (len % sector != 0 or d.most < len) return error.BadParts;
                // The token this will have says which list is free.
                const token = d.queue.under_way.complement().findFirstSet() orelse return error.Full;
                const offset = token * list_len * 8;
                const list: [*]volatile u64 = @ptrCast(@alignCast(d.part(pages.lists)[offset..].ptr));
                c.data = queue.prps(data, len, list[0..list_len], d.address + pages.lists * page + offset) orelse return error.BadParts;
                c.words = .{ @truncate(first), @intCast(first >> 32), len / sector - 1, 0, 0, 0 };
            }
            const token = try d.queue.add(c);
            // On x86 a write to a register comes after all writes to memory
            // before it.
            d.doorbell(2).* = d.queue.tail;
            return token;
        }

        /// The next answer, or null. Whether the data arrived is another
        /// matter: QEMU's says so though an IOMMU stopped it.
        pub fn take(d: *Self) Error!?Answer {
            const done = try d.queue.take() orelse return null;
            d.doorbell(3).* = d.queue.head;
            return .{
                .token = done.token,
                .status = switch (done.status & 0x7ff) {
                    0 => .ok,
                    // An opcode it does not know.
                    1 => .unsupported,
                    else => .io_error,
                },
            };
        }
    };
}

fn halves(r: *volatile [2]u32, v: u64) void {
    r[0] = @truncate(v);
    r[1] = @intCast(v >> 32);
}

/// How many sectors a namespace has, by what the controller says about it.
fn size512(about: []const volatile u8) Error!u64 {
    // Which of the formats it lists is in use; bits 5 and 6 are its upper ones.
    const format = @as(usize, about[26] & 0xf) | @as(usize, about[26] >> 5 & 3) << 4;
    const f = about[128 + 4 * format ..][0..4];
    // Bytes beside each block's data, and the block's size as a power of two.
    if (f[0] != 0 or f[1] != 0 or f[2] != 9) return error.BadNamespace;
    var n: u64 = 0;
    for (0..8) |i| n |= @as(u64, about[i]) << @intCast(8 * i);
    return if (n == 0) error.BadNamespace else n;
}

test "a namespace's size" {
    var about: [4096]u8 = @splat(0);
    try std.testing.expectError(error.BadNamespace, size512(&about));
    about[128 + 2] = 9;
    try std.testing.expectError(error.BadNamespace, size512(&about));
    about[0..8].* = .{ 1, 2, 0, 0, 3, 0, 0, 0 };
    try std.testing.expectEqual(0x3_0000_0201, size512(&about));
    // Another format, in either part of its number.
    about[26] = 2;
    try std.testing.expectError(error.BadNamespace, size512(&about));
    about[128 + 4 * 2 + 2] = 9;
    _ = try size512(&about);
    about[26] = 1 << 5 | 2 | 1 << 4;
    try std.testing.expectError(error.BadNamespace, size512(&about));
    about[128 + 4 * 18 + 2] = 9;
    _ = try size512(&about);
    about[128 + 4 * 18 + 1] = 1;
    try std.testing.expectError(error.BadNamespace, size512(&about));
    about[128 + 4 * 18 ..][0..3].* = .{ 0, 0, 12 };
    try std.testing.expectError(error.BadNamespace, size512(&about));
}

test {
    _ = queue;
}

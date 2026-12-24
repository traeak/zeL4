// SPDX-License-Identifier: BSD-2-Clause
//
// A virtio GPU in 2D (M15), written from the virtio specification, version 1.2,
// section 5.7. The device keeps pictures of its own, called resources. A program
// draws in memory that is attached to one, has a rectangle of it copied there,
// and has it flushed to the screen that shows the resource. Several commands can
// be under way; the caller fetches the answers. Single-threaded.
//
// **The device may keep the addresses of attached memory in its own form**, and
// then reads it though an IOMMU was told to stop that (QEMU does). The memory is
// free again only once it was detached, and that answered, or after a reset.
// And an answer of ok does not mean that the device could read it.

const std = @import("std");
const virtio = @import("virtio.zig");

/// The device's IDs in the PCI header; it has no older one.
pub const device_id = 0x1050;

pub const Rectangle = extern struct { x: u32 = 0, y: u32 = 0, width: u32, height: u32 };

/// Pixels of 32 bits, blue in the lowest byte, then green and red; the highest
/// is ignored.
const format_bgrx = 2;
pub const pixel_bytes = 4;

pub const Command = union(enum) {
    /// The screens and their sizes; fetch them with `screen`.
    screens,
    /// A resource with this number, which is not 0 and not taken.
    create: struct { resource: u32, width: u32, height: u32 },
    destroy: struct { resource: u32 },
    /// Memory for it, in one piece, where the device finds it.
    attach: struct { resource: u32, address: u64, len: u32 },
    detach: struct { resource: u32 },
    /// Have a screen show that part of a resource.
    show: struct { screen: u32, resource: u32, part: Rectangle },
    /// Copy a rectangle from the memory. offset is where it starts there.
    copy: struct { resource: u32, part: Rectangle, offset: u64 },
    /// What was copied is to be seen.
    flush: struct { resource: u32, part: Rectangle },
    /// Something else, for tests.
    other: u32,

    fn words(c: Command, w: *[max_words]u32) usize {
        w.* = @splat(0);
        const b = w[6..];
        w[0] = switch (c) {
            .screens => 0x100,
            .create => 0x101,
            .destroy => 0x102,
            .show => 0x103,
            .flush => 0x104,
            .copy => 0x105,
            .attach => 0x106,
            .detach => 0x107,
            .other => |n| n,
        };
        return 6 + @as(usize, switch (c) {
            .screens, .other => 0,
            .create => |x| put(b, &.{ x.resource, format_bgrx, x.width, x.height }),
            .destroy => |x| put(b, &.{ x.resource, 0 }),
            .detach => |x| put(b, &.{ x.resource, 0 }),
            // One piece of memory.
            .attach => |x| put(b, &.{ x.resource, 1, @truncate(x.address), @intCast(x.address >> 32), x.len, 0 }),
            .show => |x| put(b, &.{ x.part.x, x.part.y, x.part.width, x.part.height, x.screen, x.resource }),
            .copy => |x| put(b, &.{ x.part.x, x.part.y, x.part.width, x.part.height, @truncate(x.offset), @intCast(x.offset >> 32), x.resource, 0 }),
            .flush => |x| put(b, &.{ x.part.x, x.part.y, x.part.width, x.part.height, x.resource, 0 }),
        });
    }

    fn put(to: []u32, from: []const u32) usize {
        @memcpy(to[0..from.len], from);
        return from.len;
    }
};
const max_words = 14;

pub const Status = enum {
    ok,
    /// It can't, and does not say why. QEMU says this of a resource without
    /// memory.
    failed,
    out_of_memory,
    no_such_screen,
    /// Or it exists already.
    bad_resource,
    /// A rectangle outside, for one.
    bad_parameter,
    /// No answer that there is.
    unknown,
};
pub const Answer = struct { token: u16, status: Status };

pub const Error = virtio.Error || @import("queue.zig").Error;

/// A command and its answer.
const slot_bytes = 512;
const answer_at = 64;
const header_bytes = 24;
const max_screens = 16;
const screens_bytes = header_bytes + max_screens * 24;
comptime {
    if (answer_at < max_words * 4 or slot_bytes < answer_at + screens_bytes) @compileError("a slot is too small");
}

/// The memory for a queue of this many entries. A command has two.
pub fn bytes(size: u16) usize {
    return slotsAt(size) + @as(usize, size / 2) * slot_bytes;
}

fn slotsAt(size: u16) usize {
    return std.mem.alignForward(usize, virtio.queueBytes(size), slot_bytes);
}

pub fn Gpu(comptime max: u16) type {
    return struct {
        const Self = @This();

        queue: virtio.Queue(max),
        bell: virtio.Bell,
        slots: [*]align(4) volatile u8,
        address: u64,
        taken: std.StaticBitSet(max / 2) = .empty,
        slot_of: [max]u16 = undefined,
        /// By slot: whether its answer has the screens.
        asks_screens: [max / 2]bool = undefined,
        /// The answer to the last such command.
        sizes: [max_screens]?Rectangle = @splat(null),

        /// Bring it up, from whatever state it is in: it shows nothing then. It
        /// may be a bus master by now, and reaches the memory.
        pub fn init(device: virtio.Device, memory: []align(16) volatile u8, address: u64, size: u16, vector: u16) Error!Self {
            if (size < 2 or max < size or memory.len < bytes(size)) return error.BadSize;
            _ = try device.begin(0, 0);
            const q: virtio.Queue(max) = try .init(memory[0..slotsAt(size)], address, size);
            const bell = try device.setQueue(0, &q, vector);
            device.start();
            return .{ .queue = q, .bell = bell, .slots = @alignCast(memory.ptr + slotsAt(size)), .address = address + slotsAt(size) };
        }

        pub fn ask(g: *Self, c: Command) Error!u16 {
            const free = g.taken.complement().findFirstSet() orelse return error.Full;
            if (g.queue.size / 2 <= free) return error.Full;
            var w: [max_words]u32 = undefined;
            const n = c.words(&w);
            const slot = g.words(free);
            for (w[0..n], 0..) |x, i| slot[i] = x;
            // Not an answer the device could give.
            slot[answer_at / 4] = 0;
            const at = g.address + free * slot_bytes;
            const token = try g.queue.add(&.{
                .{ .address = at, .len = @intCast(4 * n), .write = false },
                .{ .address = at + answer_at, .len = if (c == .screens) screens_bytes else header_bytes, .write = true },
            });
            g.taken.set(free);
            g.slot_of[token] = @intCast(free);
            g.asks_screens[free] = c == .screens;
            g.bell.ring();
            return token;
        }

        /// The next answer, or null.
        pub fn take(g: *Self) Error!?Answer {
            const done = try g.queue.take() orelse return null;
            const slot = g.slot_of[done.token];
            g.taken.unset(slot);
            const w = g.words(slot)[answer_at / 4 ..];
            const with_screens = g.asks_screens[slot];
            // Once: the device can change it.
            const kind = w[0];
            const all: u32 = if (with_screens and kind == 0x1101) screens_bytes else header_bytes;
            const status: Status = if (done.written < all) .unknown else switch (kind) {
                0x1100 => if (with_screens) .unknown else .ok,
                0x1101 => if (with_screens) .ok else .unknown,
                0x1200 => .failed,
                0x1201 => .out_of_memory,
                0x1202 => .no_such_screen,
                0x1203 => .bad_resource,
                0x1205 => .bad_parameter,
                else => .unknown,
            };
            if (with_screens and status == .ok) for (&g.sizes, 0..) |*s, i| {
                const e = w[header_bytes / 4 + 6 * i ..];
                const r: Rectangle = .{ .x = e[0], .y = e[1], .width = e[2], .height = e[3] };
                s.* = if (e[4] == 0 or r.width == 0 or r.height == 0) null else r;
            };
            return .{ .token = done.token, .status = status };
        }

        /// The size of a screen that is on, by the last answer to `screens`.
        pub fn screen(g: *const Self, n: usize) ?Rectangle {
            return if (n < max_screens) g.sizes[n] else null;
        }

        fn words(g: *const Self, slot: usize) [*]volatile u32 {
            return @ptrCast(@alignCast(g.slots + slot * slot_bytes));
        }
    };
}

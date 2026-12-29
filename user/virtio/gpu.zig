// SPDX-License-Identifier: BSD-2-Clause
//
// A virtio GPU in 2D (M15), written from the virtio specification, version 1.2,
// section 5.7. The device keeps pictures of its own, called resources. A program
// draws in memory that is attached to one, has a rectangle of it copied there,
// and has it flushed to the screen that shows the resource. Several commands can
// be under way; the caller fetches the answers. Single-threaded.
//
// Some devices also pass on commands of a program to a renderer on the host (M16;
// section 5.7.6.8 ff.): the program makes a context of a kind the device offers,
// and submits commands, whose form is the kind's. Memory that the host allocates
// is a resource too (a blob), and can be mapped in memory of the device's that is
// in a BAR (virtio.sharedMemory). **That a submission is answered with ok does not
// mean that the renderer could read the commands.**
//
// **The device may keep the addresses of attached memory in its own form**, and
// then reads it though an IOMMU was told to stop that (QEMU does). The memory is
// free again only once it was detached, and that answered, or after a reset.
// And an answer of ok does not mean that the device could read it.

const std = @import("std");
const virtio = @import("virtio.zig");

/// The device's IDs in the PCI header; it has no older one.
pub const device_id = 0x1050;

/// What a device has to offer for the commands with contexts.
pub const feature = struct {
    pub const contexts: u64 = 1 << 0;
    pub const blobs: u64 = 1 << 3;
    /// Contexts of a chosen kind, with fences of their own.
    pub const kinds: u64 = 1 << 4;
};
/// The number of the memory where blobs are mapped.
pub const blob_memory = 1;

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
    /// Have a screen show memory that the host allocated: a picture of such pixels there,
    /// with so many bytes from one row to the next. **QEMU 11.1 checks the offset, says ok
    /// and shows what is at the start of the memory** (with egl-headless).
    show_memory: struct { screen: u32, resource: u32, width: u32, height: u32, offset: u32 = 0, row_bytes: u32 },
    /// Copy a rectangle from the memory. offset is where it starts there.
    copy: struct { resource: u32, part: Rectangle, offset: u64 },
    /// What was copied, or what is in the host's memory now, is to be seen.
    flush: struct { resource: u32, part: Rectangle },
    /// The kind of contexts that is this one of the device's list, counted from 0;
    /// fetch it with `offered`.
    kind: u32,
    /// A context with this number, which is not 0 and not taken.
    begin: struct { context: u32, kind: u8 },
    end: struct { context: u32 },
    /// Memory that the host allocates, whole pages, for a context, as a resource. With
    /// an object, it is that of the renderer's object with this number.
    allocate: struct { context: u32, resource: u32, len: u64, object: u64 = 0 },
    /// Let a context use a resource.
    use: struct { context: u32, resource: u32 },
    /// Have an allocated resource appear at this offset of the blob memory; fetch
    /// how it has to be cached with `caching`.
    map: struct { resource: u32, offset: u64 },
    unmap: struct { resource: u32 },
    /// Commands for the renderer. With a fence, any number, the answer comes only
    /// when it is done with them.
    submit: struct { context: u32, words: []const u32, fence: ?u64 },
    /// Something else, for tests.
    other: u32,

    fn words(c: Command, w: []u32) usize {
        @memset(w, 0);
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
            .kind => 0x108,
            .allocate => 0x10c,
            .show_memory => 0x10d,
            .begin => 0x200,
            .end => 0x201,
            .use => 0x202,
            .submit => 0x207,
            .map => 0x208,
            .unmap => 0x209,
            .other => |n| n,
        };
        w[4] = switch (c) {
            inline .begin, .end, .allocate, .use, .submit => |x| x.context,
            else => 0,
        };
        if (c == .submit) if (c.submit.fence) |n| {
            // A fence of the context, of its first line: that of the commands
            // being read.
            w[1] = 1 | 2;
            w[2] = @truncate(n);
            w[3] = @intCast(n >> 32);
        };
        return 6 + @as(usize, switch (c) {
            .screens, .other => 0,
            .create => |x| put(b, &.{ x.resource, format_bgrx, x.width, x.height }),
            .destroy => |x| put(b, &.{ x.resource, 0 }),
            .detach => |x| put(b, &.{ x.resource, 0 }),
            // One piece of memory.
            .attach => |x| put(b, &.{ x.resource, 1, @truncate(x.address), @intCast(x.address >> 32), x.len, 0 }),
            .show => |x| put(b, &.{ x.part.x, x.part.y, x.part.width, x.part.height, x.screen, x.resource }),
            // All of the picture. There can be four layers, each with a row and a start.
            .show_memory => |x| put(b, &.{ 0, 0, x.width, x.height, x.screen, x.resource, x.width, x.height, format_bgrx, 0, x.row_bytes, 0, 0, 0, x.offset, 0, 0, 0 }),
            .copy => |x| put(b, &.{ x.part.x, x.part.y, x.part.width, x.part.height, @truncate(x.offset), @intCast(x.offset >> 32), x.resource, 0 }),
            .flush => |x| put(b, &.{ x.part.x, x.part.y, x.part.width, x.part.height, x.resource, 0 }),
            .kind => |n| put(b, &.{ n, 0 }),
            // Without a name, which has its place all the same.
            .begin => |x| 16 + put(b, &.{ 0, x.kind }),
            .end => 0,
            // The host's memory, to be mapped.
            .allocate => |x| put(b, &.{ x.resource, 2, 1, 0, @truncate(x.object), @intCast(x.object >> 32), @truncate(x.len), @intCast(x.len >> 32) }),
            .use => |x| put(b, &.{ x.resource, 0 }),
            .map => |x| put(b, &.{ x.resource, 0, @truncate(x.offset), @intCast(x.offset >> 32) }),
            .unmap => |x| put(b, &.{ x.resource, 0 }),
            .submit => |x| put(b, &.{ @intCast(4 * x.words.len), 0 }) + put(b[2..], x.words),
        });
    }

    fn put(to: []u32, from: []const u32) usize {
        @memcpy(to[0..from.len], from);
        return from.len;
    }
};
/// The words of a command, submissions apart that need more.
const usual_words = 128;

/// The kind of an answer of ok, and how long it is.
fn expected(c: Command) struct { kind: u32, len: u32 } {
    return switch (c) {
        .screens => .{ .kind = 0x1101, .len = screens_bytes },
        .kind => .{ .kind = 0x1102, .len = header_bytes + 16 },
        .map => .{ .kind = 0x1106, .len = header_bytes + 8 },
        else => .{ .kind = 0x1100, .len = header_bytes },
    };
}

/// A kind of contexts, and what the device says of it is so long.
pub const Kind = struct { number: u32, version: u32, len: u32 };
pub const Caching = enum(u4) { none = 0, cached = 1, uncached = 2, write_combining = 3, _ };

pub const Status = enum {
    ok,
    /// It can't, and does not say why. QEMU before 11.2 says this of a resource
    /// without memory, and since then `bad_resource`.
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

pub const Error = virtio.Error || @import("queue.zig").Error || error{
    /// More words than it has room for: max_submission.
    TooLong,
};

const header_bytes = 24;
const max_screens = 16;
const screens_bytes = header_bytes + max_screens * 24;

pub fn Gpu(comptime max: u16) type {
    return GpuFor(max, usual_words);
}
/// Of `Gpu`.
pub const answer_at = Gpu(2).answer_at;
pub const max_submission = Gpu(2).max_submission;
pub const bytes = Gpu(2).bytes;

/// One with room for commands of so many words.
pub fn GpuFor(comptime max: u16, comptime max_words: usize) type {
    return struct {
        const Self = @This();

        /// The most words of one submission.
        pub const max_submission = max_words - 8;
        /// A command and its answer.
        pub const answer_at = 4 * max_words;
        const slot_bytes = std.math.ceilPowerOfTwoAssert(usize, @This().answer_at + screens_bytes);
        comptime {
            if (max_words < usual_words) @compileError("too few for some commands");
        }

        /// The memory for a queue of this many entries. A command has two.
        pub fn bytes(size: u16) usize {
            return slotsAt(size) + @as(usize, size / 2) * slot_bytes;
        }

        fn slotsAt(size: u16) usize {
            return std.mem.alignForward(usize, virtio.queueBytes(size), slot_bytes);
        }

        queue: virtio.Queue(max),
        bell: virtio.Bell,
        slots: [*]align(4) volatile u8,
        address: u64,
        taken: std.StaticBitSet(max / 2) = .empty,
        slot_of: [max]u16 = undefined,
        /// By slot: what an ok looks like.
        ok: [max / 2]@typeInfo(@TypeOf(expected)).@"fn".return_type.? = undefined,
        /// The answer to the last such command.
        sizes: [max_screens]?Rectangle = @splat(null),
        /// The answers to the last `kind` and the last `map` that were ok.
        offered: ?Kind = null,
        caching: Caching = .none,

        /// Bring it up, from whatever state it is in: it shows nothing then. It
        /// may be a bus master by now, and reaches the memory.
        pub fn init(device: virtio.Device, memory: []align(16) volatile u8, address: u64, size: u16, vector: u16) Error!Self {
            return initWith(0, device, memory, address, size, vector);
        }

        /// The same with a device that must have these features.
        pub fn initWith(needed: u64, device: virtio.Device, memory: []align(16) volatile u8, address: u64, size: u16, vector: u16) Error!Self {
            if (size < 2 or max < size or memory.len < Self.bytes(size)) return error.BadSize;
            _ = try device.begin(needed, 0);
            const q: virtio.Queue(max) = try .init(memory[0..slotsAt(size)], address, size);
            const bell = try device.setQueue(0, &q, vector);
            device.start();
            return .{ .queue = q, .bell = bell, .slots = @alignCast(memory.ptr + slotsAt(size)), .address = address + slotsAt(size) };
        }

        pub fn ask(g: *Self, c: Command) Error!u16 {
            if (c == .submit and Self.max_submission < c.submit.words.len) return error.TooLong;
            const free = g.taken.complement().findFirstSet() orelse return error.Full;
            if (g.queue.size / 2 <= free) return error.Full;
            var w: [max_words]u32 = undefined;
            const n = c.words(&w);
            const slot = g.words(free);
            for (w[0..n], 0..) |x, i| slot[i] = x;
            // Not an answer the device could give.
            slot[Self.answer_at / 4] = 0;
            const at = g.address + free * slot_bytes;
            const token = try g.queue.add(&.{
                .{ .address = at, .len = @intCast(4 * n), .write = false },
                .{ .address = at + Self.answer_at, .len = expected(c).len, .write = true },
            });
            g.taken.set(free);
            g.slot_of[token] = @intCast(free);
            g.ok[free] = expected(c);
            g.bell.ring();
            return token;
        }

        /// The next answer, or null.
        pub fn take(g: *Self) Error!?Answer {
            const done = try g.queue.take() orelse return null;
            const slot = g.slot_of[done.token];
            g.taken.unset(slot);
            const w = g.words(slot)[Self.answer_at / 4 ..];
            const ok = g.ok[slot];
            // Once: the device can change it.
            const kind = w[0];
            const all: u32 = if (kind == ok.kind) ok.len else header_bytes;
            const status: Status = if (done.written < all) .unknown else if (kind == ok.kind) .ok else switch (kind) {
                0x1200 => .failed,
                0x1201 => .out_of_memory,
                0x1202 => .no_such_screen,
                0x1203 => .bad_resource,
                0x1205 => .bad_parameter,
                else => .unknown,
            };
            const more = w[header_bytes / 4 ..];
            if (status == .ok) switch (kind) {
                0x1101 => for (&g.sizes, 0..) |*s, i| {
                    const e = more[6 * i ..];
                    const r: Rectangle = .{ .x = e[0], .y = e[1], .width = e[2], .height = e[3] };
                    s.* = if (e[4] == 0 or r.width == 0 or r.height == 0) null else r;
                },
                0x1102 => g.offered = .{ .number = more[0], .version = more[1], .len = more[2] },
                0x1106 => g.caching = @fromBackingInt(@as(u4, @truncate(more[0]))),
                else => {},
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

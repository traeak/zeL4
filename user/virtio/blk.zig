// SPDX-License-Identifier: BSD-2-Clause
//
// A virtio disk (M14), written from the Virtual I/O Device (VIRTIO)
// specification, version 1.2, section 5.2: one queue, whose requests and
// answers the caller fetches. Single-threaded.

const std = @import("std");
const virtio = @import("virtio.zig");

/// What a sector is here, whatever the disk's own blocks are.
pub const sector = 512;

pub const Kind = enum(u32) { read = 0, write = 1, flush = 4, _ };

const features = struct {
    const read_only: u64 = 1 << 5;
    const flush: u64 = 1 << 9;
};

pub const Status = enum { ok, io_error, unsupported, unknown };
pub const Answer = struct { token: u16, status: Status };

pub const Error = virtio.Error || error{
    BadSize,
    BadParts,
    Full,
    Broken,
    /// Some of it is behind the disk's last sector, or there is none of it.
    OutsideDisk,
    /// The disk can't be written, or can't be told to.
    Unsupported,
};

/// What the device reads of a request, and the byte it writes last.
const Header = extern struct { kind: u32, reserved: u32, sector: u64, status: u8 };
const header_step = 32;

/// The memory a disk with a queue of this many entries takes.
pub fn bytes(size: u16) usize {
    return headersAt(size) + @as(usize, size) * header_step;
}

fn headersAt(size: u16) usize {
    return std.mem.alignForward(usize, virtio.queueBytes(size), header_step);
}

pub fn Disk(comptime max: u16) type {
    return struct {
        const Self = @This();

        device: virtio.Device,
        queue: virtio.Queue(max),
        bell: virtio.Bell,
        /// The headers, in the order of tokens, and where the device has them.
        headers: [*]volatile u8,
        address: u64,
        /// Bytes the device has to write for each request, by token.
        expected: [max]u32 = undefined,
        /// By slot: whether a request uses it; and its slot by token.
        slots: std.StaticBitSet(max) = .empty,
        slot_of: [max]u16 = undefined,
        /// In sectors.
        capacity: u64,
        read_only: bool,
        can_flush: bool,

        /// Bring the disk up, from whatever state it is in. It may be a bus
        /// master by now, and reaches the memory, which is the queue's and
        /// the headers'. Answers raise that entry of the MSI-X table.
        /// config is the device's own region.
        pub fn init(device: virtio.Device, config: []volatile u8, memory: []align(16) volatile u8, address: u64, size: u16, vector: u16) Error!Self {
            if (size < 3 or max < size or memory.len < bytes(size)) return error.BadSize;
            if (config.len < 8) return error.Features;
            const agreed = try device.begin(0, features.read_only | features.flush);
            const q: virtio.Queue(max) = try .init(memory[0..headersAt(size)], address, size);
            const bell = try device.setQueue(0, &q, vector);
            device.start();
            return .{
                .device = device,
                .queue = q,
                .bell = bell,
                .headers = memory.ptr + headersAt(size),
                .address = address + headersAt(size),
                .capacity = readCapacity(device, config),
                .read_only = agreed & features.read_only != 0,
                .can_flush = agreed & features.flush != 0,
            };
        }

        /// Two halves, which may not belong together if it is changing.
        fn readCapacity(device: virtio.Device, config: []volatile u8) u64 {
            const half: [*]volatile u32 = @ptrCast(@alignCast(config.ptr));
            while (true) {
                const before = device.common.config_generation;
                const v = @as(u64, half[1]) << 32 | half[0];
                if (device.common.config_generation == before) return v;
            }
        }

        /// Read sectors to memory the device reaches at that address.
        pub fn read(d: *Self, first: u64, count: u32, data: u64) Error!u16 {
            return d.ask(.read, first, try d.length(first, count), data);
        }

        pub fn write(d: *Self, first: u64, count: u32, data: u64) Error!u16 {
            if (d.read_only) return error.Unsupported;
            return d.ask(.write, first, try d.length(first, count), data);
        }

        /// Have what was written before, and answered, outlast a power cut.
        pub fn flush(d: *Self) Error!u16 {
            if (!d.can_flush) return error.Unsupported;
            return d.ask(.flush, 0, 0, 0);
        }

        fn length(d: *const Self, first: u64, count: u32) Error!u32 {
            if (count == 0 or d.capacity < first or d.capacity - first < count) return error.OutsideDisk;
            return std.math.mul(u32, count, sector) catch error.BadParts;
        }

        /// A request as it is. The checks are those above, and the device's.
        pub fn ask(d: *Self, kind: Kind, first: u64, len: u32, data: u64) Error!u16 {
            const free = d.slots.complement().findFirstSet() orelse return error.Full;
            if (d.queue.size <= free) return error.Full;
            const slot: u16 = @intCast(free);
            const h = d.header(slot);
            // Not an answer the device could give.
            h.* = .{ .kind = @backingInt(kind), .reserved = 0, .sector = first, .status = 0xff };
            const at = d.address + @as(u64, slot) * header_step;
            const all = [_]virtio.Part{
                .{ .address = at, .len = @offsetOf(Header, "status"), .write = false },
                .{ .address = data, .len = len, .write = kind == .read },
                .{ .address = at + @offsetOf(Header, "status"), .len = 1, .write = true },
            };
            const token = try d.queue.add(if (len == 0) &.{ all[0], all[2] } else &all);
            d.slots.set(slot);
            d.slot_of[token] = slot;
            d.expected[token] = 1 + if (kind == .read) len else 0;
            d.bell.ring();
            return token;
        }

        /// The next answer, or null. Whether the data arrived is another
        /// matter: a device can say so though an IOMMU stopped it.
        pub fn take(d: *Self) Error!?Answer {
            const done = try d.queue.take() orelse return null;
            const slot = d.slot_of[done.token];
            const status = d.header(slot).status;
            d.slots.unset(slot);
            return .{
                .token = done.token,
                .status = switch (status) {
                    // One that wrote less than it was asked has not done it.
                    0 => if (done.written == d.expected[done.token]) .ok else .io_error,
                    1 => .io_error,
                    2 => .unsupported,
                    else => .unknown,
                },
            };
        }

        fn header(d: *const Self, slot: u16) *volatile Header {
            return @ptrCast(@alignCast(d.headers + @as(usize, slot) * header_step));
        }
    };
}

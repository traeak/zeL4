// SPDX-License-Identifier: BSD-2-Clause
//
// Host tests of user/virtio: finding the registers, by a made-up function's
// configuration space.

const std = @import("std");
const pci = @import("pci");
const virtio = @import("virtio.zig");
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;

const Space = struct {
    regs: [256]u8 = @splat(0),
    end: u8 = 0x40,

    pub const Error = error{};
    pub fn read(s: *Space, comptime T: type, _: pci.Address, r: u12) Error!T {
        return std.mem.readInt(T, s.regs[r..][0..@sizeOf(T)], .little);
    }
    pub fn write(_: *Space, comptime T: type, _: pci.Address, _: u12, _: T) Error!void {
        unreachable;
    }

    /// Put a capability before those there are.
    fn add(s: *Space, kind: u8, bar: u8, offset: u32, len: u32, step: u32) void {
        const at = s.end;
        s.end += 20;
        s.regs[6] = 0x10;
        s.regs[at..][0..5].* = .{ 0x09, s.regs[0x34], 20, kind, bar };
        std.mem.writeInt(u32, s.regs[at + 8 ..][0..4], offset, .little);
        std.mem.writeInt(u32, s.regs[at + 12 ..][0..4], len, .little);
        std.mem.writeInt(u32, s.regs[at + 16 ..][0..4], step, .little);
        s.regs[0x34] = at;
    }
};

const bars = [_]pci.Bar{
    .{ .index = 0, .kind = .io, .address = 0xc000, .size = 0x80 },
    .{ .index = 1, .kind = .mem32, .address = 0xfe00_0000, .size = 0x1000 },
    .{ .index = 4, .kind = .mem64, .address = 0x80_0000_0000, .size = 0x4000 },
};

fn function(device: u16) pci.Function {
    const a: pci.Address = .{ .bus = 1, .dev = 0, .func = 0 };
    return .{ .address = a, .requester = a, .vendor = 0x1af4, .device = device, .revision = 1, .class = 0x010000, .header_type = 0, .bridge = null };
}

fn good(but: u8) Space {
    var s: Space = .{};
    if (but != 4) s.add(4, 4, 0x2000, 0x1000, 0);
    if (but != 3) s.add(3, 4, 0x1000, 0x1000, 0);
    if (but != 2) s.add(2, 4, 0x3000, 0x1000, 4);
    if (but != 1) s.add(1, 4, 0, 0x1000, 0);
    return s;
}

test "the registers" {
    var s = good(0);
    const r = (try virtio.find(&s, function(0x1042), &bars)).?;
    try expectEqual(0x80_0000_0000, virtio.Regions.address(r.common, &bars));
    try expectEqual(0x80_0000_3000, virtio.Regions.address(r.notify, &bars));
    try expectEqual(4, r.notify_step);
    try expectEqual(0x80_0000_1000, virtio.Regions.address(r.isr, &bars));
    try expectEqual(0x80_0000_2000, virtio.Regions.address(r.device.?, &bars));
}

test "not a virtio device" {
    var s = good(0);
    try expectEqual(null, try virtio.find(&s, function(0x0fff), &bars));
    try expectEqual(null, try virtio.find(&s, function(0x1080), &bars));
    var other = function(0x1042);
    other.vendor = 0x8086;
    try expectEqual(null, try virtio.find(&s, other, &bars));
    _ = (try virtio.find(&s, function(0x1000), &bars)).?;
    _ = (try virtio.find(&s, function(0x107f), &bars)).?;
}

test "one without some of them" {
    for ([_]u8{ 1, 2, 3 }) |but| {
        var s = good(but);
        try expectError(error.NoRegisters, virtio.find(&s, function(0x1042), &bars));
    }
    var s = good(4);
    try expectEqual(null, (try virtio.find(&s, function(0x1042), &bars)).?.device);
    var none: Space = .{};
    try expectError(error.NoRegisters, virtio.find(&none, function(0x1042), &bars));
}

test "the first of a kind that can be used" {
    var s = good(0);
    // Found before those: another place for the same, and then what must be
    // passed over: ports, a BAR there is not, a reserved one, unknown kinds.
    s.add(1, 1, 0x100, 0x38, 0);
    s.add(1, 0, 0, 0x38, 0);
    s.add(1, 2, 0, 0x38, 0);
    s.add(1, 8 + 4, 0, 0x38, 0);
    const r = (try virtio.find(&s, function(0x1042), &bars)).?;
    try expectEqual(virtio.Region{ .bar = 1, .offset = 0x100, .len = 0x38 }, r.common);
}

test "kinds that are not known" {
    var s = good(0);
    for ([_]u8{ 0, 5, 9, 255 }) |kind| s.add(kind, 4, 1, 0, 0);
    try expectEqual(0, (try virtio.find(&s, function(0x1042), &bars)).?.common.offset);
}

test "regions that can't be" {
    const Bad = struct { u8, u32, u32, u32 };
    for ([_]Bad{
        .{ 1, 0, 0x37, 0 }, // short
        .{ 1, 2, 0x38, 0 }, // not aligned
        .{ 1, 0x3fcc, 0x38, 0 }, // over the end
        .{ 1, 0x5000, 0x38, 0 }, // behind it
        .{ 1, 0xffff_fffc, 0x38, 0 },
        .{ 2, 0, 1, 4 },
        .{ 2, 1, 2, 4 },
        .{ 2, 0, 0x1000, 3 },
        .{ 2, 0, 0x1000, 6 },
        .{ 2, 0, 0x1000, 1 },
        .{ 3, 0, 0, 0 },
        .{ 4, 1, 8, 0 },
        .{ 4, 0, 0, 0 },
    }) |b| {
        var s = good(b[0]);
        s.add(b[0], 4, b[1], b[2], b[3]);
        try expectError(error.BadRegion, virtio.find(&s, function(0x1042), &bars));
    }
    // The last place where it fits, and one bell for all queues.
    var s = good(1);
    s.add(1, 4, 0x3fc8, 0x38, 0);
    _ = (try virtio.find(&s, function(0x1042), &bars)).?;
    var single = good(2);
    single.add(2, 4, 0, 2, 0);
    try expectEqual(0, (try virtio.find(&single, function(0x1042), &bars)).?.notify_step);
}

/// Registers that are only memory: what was written stays, whoever reads. The
/// same is offered in both halves of the features.
const Still = struct {
    common: virtio.Common align(8) = std.mem.zeroes(virtio.Common),
    bells: [64]u8 align(8) = @splat(0),
    config: [8]u8 align(8) = @splat(0),
    memory: [4096]u8 align(16) = @splat(0),

    fn device(s: *Still) virtio.Device {
        return .{ .common = &s.common, .notify = &s.bells, .notify_step = 4 };
    }
};

test "what is agreed on" {
    var s: Still = .{};
    // Version 1 and access_platform, and 0 and 1 in the lower half.
    s.common.device_feature = 0b11;
    try expectEqual(0x3_0000_0003, s.device().offers());
    try expectEqual(0x3_0000_0000, try s.device().begin(0, 0));
    // What was written last: the upper half.
    try expectEqual(1, s.common.driver_feature_select);
    try expectEqual(0b11, s.common.driver_feature);
    try expectEqual(1 | 2 | 8, s.common.device_status);
    try expectEqual(0x3_0000_0002, try s.device().begin(0, 0b110));
    try expectEqual(0x3_0000_0001, try s.device().begin(1, 0));
    try expectError(error.Features, s.device().begin(0b100, 0));
    // One without access_platform, and one before version 1.
    s.common.device_feature = 0b01;
    try expectEqual(0x1_0000_0000, try s.device().begin(0, 0));
    s.common.device_feature = 0b10;
    try expectError(error.Features, s.device().begin(0, 0));
}

test "handing over a queue" {
    var s: Still = .{};
    s.common.device_feature = 0b11;
    s.common.num_queues = 2;
    s.common.queue_size = 16;
    s.common.queue_notify_off = 15;
    const q: virtio.Queue(32) = try .init(&s.memory, 0x12_3456_7000, 16);
    const bell = try s.device().setQueue(1, &q, 3);
    try expectEqual(1, s.common.queue_select);
    try expectEqual(3, s.common.queue_msix_vector);
    try expectEqual([2]u32{ 0x3456_7000, 0x12 }, s.common.queue_desc);
    try expectEqual([2]u32{ 0x3456_7100, 0x12 }, s.common.queue_driver);
    try expectEqual([2]u32{ 0x3456_7128, 0x12 }, s.common.queue_device);
    try expectEqual(1, s.common.queue_enable);
    bell.ring();
    try expectEqual(1, s.bells[60]);

    try expectError(error.BadQueue, s.device().setQueue(2, &q, 3));
    s.common.queue_notify_off = 16;
    try expectError(error.BadQueue, s.device().setQueue(1, &q, 3));
    s.common.queue_notify_off = 0;
    const large: virtio.Queue(32) = try .init(&s.memory, 0, 32);
    try expectError(error.BadQueue, s.device().setQueue(1, &large, 3));
}

test "a disk's requests and answers" {
    var s: Still = .{};
    s.common.device_feature = 0b1 | 1 << 5 | 1 << 9;
    s.common.num_queues = 1;
    s.common.queue_size = 256;
    s.config = .{ 100, 0, 0, 0, 1, 0, 0, 0 };
    const Disk = virtio.blk.Disk(8);
    var d: Disk = try .init(s.device(), &s.config, &s.memory, 0x1000, 8, virtio.no_vector);
    try expectEqual(1 | 2 | 4 | 8, s.common.device_status);
    try expectEqual(0x1_0000_0064, d.capacity);
    try expectError(error.Unsupported, d.write(0, 1, 0));

    // Its rings: the used one is behind 8 * 16 + 6 + 16 bytes, at 152.
    const Answer = struct { written: u32, status: u8, is: virtio.blk.Status };
    for ([_]Answer{
        .{ .written = 1025, .status = 0, .is = .ok },
        .{ .written = 1024, .status = 0, .is = .io_error },
        .{ .written = 0, .status = 0, .is = .io_error },
        .{ .written = 1025, .status = 1, .is = .io_error },
        .{ .written = 1, .status = 2, .is = .unsupported },
        .{ .written = 1025, .status = 0xff, .is = .unknown },
    }, 0..) |a, i| {
        const token = try d.read(99, 2, 0x8000);
        try expectEqual(null, try d.take());
        const desc = s.memory[@as(usize, token) * 16 ..];
        const head = std.mem.readInt(u64, desc[0..8], .little) - 0x1000;
        try expectEqual(0, std.mem.readInt(u32, s.memory[head..][0..4], .little));
        try expectEqual(99, std.mem.readInt(u64, s.memory[head + 8 ..][0..8], .little));
        // No status yet: not one the device could give.
        try expectEqual(0xff, s.memory[head + 16]);
        s.memory[head + 16] = a.status;
        std.mem.writeInt(u32, s.memory[156 + 8 * (i % 8) ..][0..4], token, .little);
        std.mem.writeInt(u32, s.memory[160 + 8 * (i % 8) ..][0..4], a.written, .little);
        std.mem.writeInt(u16, s.memory[154..156], @intCast(i + 1), .little);
        try expectEqual(virtio.blk.Answer{ .token = token, .status = a.is }, (try d.take()).?);
    }
    _ = try d.flush();
}

test {
    _ = virtio;
}

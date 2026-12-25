// SPDX-License-Identifier: BSD-2-Clause
//
// Virtio devices on PCI (M14), written from the Virtual I/O Device (VIRTIO)
// specification, version 1.2: where a device's registers are (4.1.4), and
// bringing it up to where its queues work (3.1). Only the interface since
// version 1.0; a device that has no other is not found. Has host tests.

const std = @import("std");
const pci = @import("pci");
const queue = @import("queue.zig");

pub const Queue = queue.Queue;
pub const Part = queue.Part;
pub const Done = queue.Done;
pub const queueBytes = queue.bytes;

pub const blk = @import("blk.zig");
pub const gpu = @import("gpu.zig");

pub const vendor = 0x1af4;

/// Features of any device. Those below 24 are each kind's own.
pub const feature = struct {
    /// It follows version 1.0 or later. Always needed.
    pub const version_1: u64 = 1 << 32;
    /// Its DMA goes the way of any PCI device's, through the IOMMU if there is
    /// one. **Without it the device reaches all of memory, IOMMU or not.** A
    /// driver can't be trusted to say so: whoever hands it the device looks.
    pub const access_platform: u64 = 1 << 33;
};

/// Where some of the registers are: in a BAR, by its index.
pub const Region = struct { bar: u3, offset: u32, len: u32 };

pub const Regions = struct {
    common: Region,
    notify: Region,
    /// From one queue's bell to the next's.
    notify_step: u32,
    isr: Region,
    /// What the kind of device has. Some have nothing.
    device: ?Region,

    /// Where in memory a region is.
    pub fn address(r: Region, bars: []const pci.Bar) u64 {
        for (bars) |b| if (b.index == r.bar) return b.address + r.offset;
        unreachable; // find looked
    }
};

pub const RegionError = error{
    /// No registers of version 1.0 or later, or only some of them.
    NoRegisters,
    /// A region outside its BAR, too short, or not aligned.
    BadRegion,
};

const cap_vendor = 0x09;

/// Find the registers of a function whose BARs are these. Null if it is not a
/// virtio device.
pub fn find(config: anytype, f: pci.Function, bars: []const pci.Bar) !?Regions {
    const Bus = pci.Bus(@TypeOf(config.*));
    if (f.vendor != vendor or f.device < 0x1000 or 0x107f < f.device) return null;
    var found: [5]?Region = @splat(null);
    var step: u32 = 0;
    var it = try Bus.capabilities(config, f);
    while (try it.next()) |c| {
        if (c.id != cap_vendor) continue;
        const at: u12 = c.at;
        const kind = try config.read(u8, f.address, at + 3);
        const bar = try config.read(u8, f.address, at + 4);
        // Kinds and BARs that are not known are to be passed over, and of
        // each kind the first that can be used is the one to take.
        if (kind == 0 or found.len <= kind or 5 < bar or found[kind] != null) continue;
        const r: Region = .{
            .bar = @intCast(bar),
            .offset = try config.read(u32, f.address, at + 8),
            .len = try config.read(u32, f.address, at + 12),
        };
        const b = for (bars) |b| {
            if (b.index == r.bar) break b;
        } else continue;
        if (b.kind == .io or b.address == 0) continue;
        const least: u32, const alignment: u32 = switch (kind) {
            1 => .{ @sizeOf(Common), 4 },
            2 => .{ 2, 2 },
            3 => .{ 1, 1 },
            else => .{ 1, 4 },
        };
        if (r.len < least or r.offset % alignment != 0 or b.size < r.offset or b.size - r.offset < r.len) return error.BadRegion;
        if (kind == 2) {
            step = try config.read(u32, f.address, at + 16);
            if (step != 0 and (step % 2 != 0 or @popCount(step) != 1)) return error.BadRegion;
        }
        found[kind] = r;
    }
    return .{
        .common = found[1] orelse return error.NoRegisters,
        .notify = found[2] orelse return error.NoRegisters,
        .notify_step = step,
        .isr = found[3] orelse return error.NoRegisters,
        .device = found[4],
    };
}

/// Memory of the device's that is in a BAR (4.1.4.7), by its number, which each
/// kind of device gives. Null if there is none of that number.
pub const Shared = struct { address: u64, len: u64 };

pub fn sharedMemory(config: anytype, f: pci.Function, bars: []const pci.Bar, number: u8) !?Shared {
    const Bus = pci.Bus(@TypeOf(config.*));
    var it = try Bus.capabilities(config, f);
    while (try it.next()) |c| {
        if (c.id != cap_vendor) continue;
        const at: u12 = c.at;
        if (try config.read(u8, f.address, at + 3) != 8 or try config.read(u8, f.address, at + 5) != number) continue;
        const bar = try config.read(u8, f.address, at + 4);
        const b = for (bars) |b| {
            if (b.index == bar) break b;
        } else continue;
        if (b.kind == .io or b.address == 0) continue;
        const offset = @as(u64, try config.read(u32, f.address, at + 16)) << 32 | try config.read(u32, f.address, at + 8);
        const len = @as(u64, try config.read(u32, f.address, at + 20)) << 32 | try config.read(u32, f.address, at + 12);
        if (len == 0 or offset % 4096 != 0 or b.size < offset or b.size - offset < len) return error.BadRegion;
        return .{ .address = b.address + offset, .len = len };
    }
    return null;
}

/// Section 4.1.4.3. The 64-bit ones may be written in halves, and are.
pub const Common = extern struct {
    device_feature_select: u32,
    device_feature: u32,
    driver_feature_select: u32,
    driver_feature: u32,
    config_msix_vector: u16,
    num_queues: u16,
    device_status: u8,
    config_generation: u8,
    queue_select: u16,
    queue_size: u16,
    queue_msix_vector: u16,
    queue_enable: u16,
    queue_notify_off: u16,
    queue_desc: [2]u32,
    queue_driver: [2]u32,
    queue_device: [2]u32,
};

const status = struct {
    const acknowledge = 1;
    const driver = 2;
    const driver_ok = 4;
    const features_ok = 8;
    const needs_reset = 64;
};

/// An entry of the MSI-X table that is none: no interrupt.
pub const no_vector = 0xffff;

pub const Error = error{
    /// It does not come back from a reset.
    NoAnswer,
    /// It lacks what is needed, or does not take what was asked of what it has.
    Features,
    /// No queue of that number, or it is smaller, or its bell is not there.
    BadQueue,
    /// It does not take that entry of the MSI-X table.
    BadVector,
};

/// The registers all kinds have. notify is all of that region, as mapped.
pub const Device = struct {
    common: *volatile Common,
    notify: []volatile u8,
    notify_step: u32,

    /// What the device offers. Changes nothing but which half is looked at, so
    /// also for one that is going to be handed to somebody.
    pub fn offers(d: Device) u64 {
        d.common.device_feature_select = 0;
        const low = d.common.device_feature;
        d.common.device_feature_select = 1;
        return @as(u64, d.common.device_feature) << 32 | low;
    }

    /// Stop whatever it does and forget its queues. It has done its last DMA
    /// when this returns.
    pub fn reset(d: Device) Error!void {
        d.common.device_status = 0;
        // Reads of a register take a while each: this is seconds.
        for (0..10_000_000) |_| if (d.common.device_status == 0) return;
        return error.NoAnswer;
    }

    /// Reset it and agree on features: those needed, which it must have, and
    /// those wanted, if it has them. Version 1 is needed, and access_platform
    /// is taken from any that has it. Returns what was agreed on.
    pub fn begin(d: Device, needed: u64, wanted: u64) Error!u64 {
        try d.reset();
        d.common.device_status = status.acknowledge;
        d.common.device_status = status.acknowledge | status.driver;
        const need = needed | feature.version_1;
        const has = d.offers();
        if (need & ~has != 0) return error.Features;
        const agreed = need | (has & (wanted | feature.access_platform));
        d.common.driver_feature_select = 0;
        d.common.driver_feature = @truncate(agreed);
        d.common.driver_feature_select = 1;
        d.common.driver_feature = @intCast(agreed >> 32);
        const s = status.acknowledge | status.driver | status.features_ok;
        d.common.device_status = s;
        if (d.common.device_status & status.features_ok == 0) return error.Features;
        return agreed;
    }

    /// The most entries a queue can have, 0 if there is none of that number.
    pub fn queueSize(d: Device, n: u16) u16 {
        if (d.common.num_queues <= n) return 0;
        d.common.queue_select = n;
        return d.common.queue_size;
    }

    /// Hand it a queue (queue.Queue), between begin and start. Its answers
    /// raise an entry of the MSI-X table, or no_vector.
    pub fn setQueue(d: Device, n: u16, q: anytype, vector: u16) Error!Bell {
        if (d.queueSize(n) < q.size) return error.BadQueue;
        const at = @as(u64, d.common.queue_notify_off) * d.notify_step;
        if (d.notify.len < 2 or d.notify.len - 2 < at) return error.BadQueue;
        d.common.queue_size = q.size;
        d.common.queue_msix_vector = vector;
        if (d.common.queue_msix_vector != vector) return error.BadVector;
        halves(&d.common.queue_desc, q.descriptors());
        halves(&d.common.queue_driver, q.available());
        halves(&d.common.queue_device, q.used());
        d.common.queue_enable = 1;
        return .{ .register = @ptrCast(@alignCast(&d.notify[@intCast(at)])), .queue = n };
    }

    /// From here on it takes requests.
    pub fn start(d: Device) void {
        d.common.device_status = status.acknowledge | status.driver | status.features_ok | status.driver_ok;
    }

    /// It has met something it can't get over, and must be reset.
    pub fn failed(d: Device) bool {
        return d.common.device_status & status.needs_reset != 0;
    }
};

fn halves(r: *volatile [2]u32, v: u64) void {
    r[0] = @truncate(v);
    r[1] = @intCast(v >> 32);
}

/// Tells the device that a queue has requests.
pub const Bell = struct {
    register: *volatile u16,
    queue: u16,

    /// On x86 a write to a register comes after all writes to memory before
    /// it. The device may have said that it needs no bell; ringing is allowed
    /// all the same, and not asking saves a barrier.
    pub fn ring(b: Bell) void {
        b.register.* = b.queue;
    }
};

test {
    _ = queue;
}

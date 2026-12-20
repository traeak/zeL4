// SPDX-License-Identifier: BSD-2-Clause
//
// Writes the body of an ACPI IVRS table (I/O Virtualization Reporting
// Structure) for QEMU's `-acpitable sig=IVRS,data=FILE`, which puts the
// 36-byte ACPI header in front. QEMU's own table for amd-iommu describes the
// IOMMU and no memory; a second table adds regions that a device must reach,
// or entries that the kernel must refuse.
//
// Layout: AMD I/O Virtualization Technology (IOMMU) Specification, 48882,
// chapter "I/O Virtualization ACPI Table": IVinfo, then I/O Virtualization
// Hardware Definition (IVHD) and Memory Definition (IVMD) blocks.
//
// Usage: ivrs <table> <output-file>

const std = @import("std");

const Device = struct { bus: u16 = 0, dev: u16, fun: u16 = 0 };
const Entry = union(enum) {
    ivmd: struct { type: u8 = 0x21, flags: u8 = unity_rw, device: Device = .{ .dev = 2 }, start: u64 = usb_start, length: u64 = usb_length },
    ivhd: struct { base: u64, segment: u16 = 0, type: u8 = 0x10, features: u32 = 0, efr: u64 = 0 },
    /// Type, and the length it gives; eight bytes long.
    other: struct { type: u8, length: u16 = 8 },
};
const Table = struct { name: []const u8, entries: []const Entry };

/// Unity mapped, readable and writable.
const unity_rw = 0x7;
const exclusion = 0x8;

// The region of tools/dmar.
const usb_start = 0x7e000000;
const usb_length = 0x4000;

const tables = [_]Table{
    .{ .name = "one", .entries = &.{.{ .ivmd = .{} }} },
    // Two devices on one bus and one on another share a region.
    .{ .name = "shared", .entries = &.{
        .{ .ivmd = .{} },
        .{ .ivmd = .{ .device = .{ .dev = 3 } } },
        .{ .ivmd = .{ .device = .{ .bus = 5, .dev = 3 } } },
    } },
    .{ .name = "many", .entries = &many },
    .{ .name = "all", .entries = &.{.{ .ivmd = .{ .type = 0x20 } }} },
    .{ .name = "range", .entries = &.{.{ .ivmd = .{ .type = 0x22 } }} },
    .{ .name = "exclusion", .entries = &.{.{ .ivmd = .{ .flags = exclusion } }} },
    .{ .name = "above", .entries = &.{.{ .ivmd = .{ .start = 0x17e000000 } }} },
    .{ .name = "wraps", .entries = &.{.{ .ivmd = .{ .length = 0xffffffffffffc000 } }} },
    .{ .name = "segment", .entries = &.{.{ .ivhd = .{ .base = 0xfed00000, .segment = 1 } }} },
    .{ .name = "iommu-above", .entries = &.{.{ .ivhd = .{ .base = 0x1fed80000 } }} },
    .{ .name = "iommus", .entries = &iommus },
    // QEMU's IOMMU again, now with performance counters (PNCounters and
    // PNBanks): its registers then take 512 KiB.
    .{ .name = "counters", .entries = &.{.{ .ivhd = .{ .base = 0xfed80000, .features = 2 << 17 | 4 << 13 } }} },
    // The same in a block of type 11h, which has the feature register (PCSup).
    .{ .name = "counters-11", .entries = &.{.{ .ivhd = .{ .base = 0xfed80000, .type = 0x11, .efr = 1 << 9 } }} },
    .{ .name = "empty-block", .entries = &.{.{ .other = .{ .type = 0x10, .length = 0 } }} },
    .{ .name = "long-block", .entries = &.{.{ .other = .{ .type = 0x10, .length = 64 } }} },
    .{ .name = "short-ivhd", .entries = &.{.{ .other = .{ .type = 0x10 } }} },
    .{ .name = "unknown", .entries = &.{.{ .other = .{ .type = 0x30 } }} },
};

/// One region more than the kernel keeps (CONFIG_MAX_RMRR_ENTRIES, 32).
const many: [33]Entry = @splat(.{ .ivmd = .{} });

/// With QEMU's, one more than the kernel takes (16).
const iommus = blk: {
    var e: [16]Entry = undefined;
    for (&e, 0..) |*entry, i| entry.* = .{ .ivhd = .{ .base = 0xc0000000 + i * 0x4000 } };
    break :blk e;
};

fn int(out: *std.ArrayList(u8), arena: std.mem.Allocator, comptime T: type, v: T) !void {
    var buf: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &buf, v, .little);
    try out.appendSlice(arena, &buf);
}

fn body(arena: std.mem.Allocator, table: Table) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendNTimes(arena, 0, 12); // IVinfo, reserved
    for (table.entries) |entry| switch (entry) {
        .ivmd => |r| {
            try int(&out, arena, u8, r.type);
            try int(&out, arena, u8, r.flags);
            try int(&out, arena, u16, 32);
            try int(&out, arena, u16, r.device.bus << 8 | r.device.dev << 3 | r.device.fun);
            try int(&out, arena, u16, 0xffff); // last device of a range
            try int(&out, arena, u64, 0);
            try int(&out, arena, u64, r.start);
            try int(&out, arena, u64, r.length);
        },
        .ivhd => |h| {
            try int(&out, arena, u8, h.type);
            try int(&out, arena, u8, 0); // flags
            try int(&out, arena, u16, if (h.type == 0x10) 24 else 40);
            try int(&out, arena, u16, 0); // the IOMMU's own device
            try int(&out, arena, u16, 0x40); // capability offset
            try int(&out, arena, u64, h.base);
            try int(&out, arena, u16, h.segment);
            try int(&out, arena, u16, 0);
            try int(&out, arena, u32, h.features);
            if (h.type != 0x10) {
                try int(&out, arena, u64, h.efr);
                try int(&out, arena, u64, 0);
            }
        },
        .other => |o| {
            try int(&out, arena, u8, o.type);
            try int(&out, arena, u8, 0);
            try int(&out, arena, u16, o.length);
            try int(&out, arena, u32, 0);
        },
    };
    return out.items;
}

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len == 3) {
        for (tables) |table| if (std.mem.eql(u8, table.name, args[1])) {
            try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = args[2], .data = try body(arena, table) });
            return 0;
        };
    }
    std.debug.print("usage: ivrs <table> <output-file>\n", .{});
    return 2;
}

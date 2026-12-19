// SPDX-License-Identifier: BSD-2-Clause
//
// Writes the body of an ACPI DMAR table (DMA Remapping Reporting) for QEMU's
// `-acpitable sig=DMAR,data=FILE`, which puts the 36-byte ACPI header in
// front. QEMU's own table for intel-iommu describes no reserved memory
// regions; a second table adds them, or entries that a kernel must refuse.
//
// Layout: Intel Virtualization Technology for Directed I/O, Architecture
// Specification, chapter "BIOS Considerations": the DMA Remapping Reporting
// Structure, and its DRHD (type 0), RMRR (type 1) and ATSR (type 2)
// structures and Device Scope structure.
//
// Usage: dmar <table> <output-file>

const std = @import("std");

const Scope = struct { bus: u8 = 0, dev: u8, fun: u8 = 0, type: u8 = 1, length: u8 = 8 };
const Entry = union(enum) {
    drhd: u64,
    rmrr: struct { base: u64, limit: u64, scopes: []const Scope },
    /// A structure of this type with four bytes of zeros.
    other: u16,
};
const Table = struct { name: []const u8, entries: []const Entry };

const usb_base = 0x7e000000;
const usb_limit = 0x7e003fff;

const tables = [_]Table{
    .{ .name = "one", .entries = &.{.{ .rmrr = .{ .base = usb_base, .limit = usb_limit, .scopes = &.{.{ .dev = 2 }} } }} },
    // Two devices on one bus and one on another share a region.
    .{ .name = "shared", .entries = &.{.{ .rmrr = .{ .base = usb_base, .limit = usb_limit, .scopes = &.{ .{ .dev = 2 }, .{ .dev = 3 }, .{ .bus = 5, .dev = 3 } } } }} },
    // 4 MiB: more page tables than fit in 512 MiB of memory, by upstream's count.
    .{ .name = "large", .entries = &.{
        .{ .rmrr = .{ .base = usb_base, .limit = usb_limit, .scopes = &.{.{ .dev = 2 }} } },
        .{ .rmrr = .{ .base = 0x40000000, .limit = 0x40400fff, .scopes = &.{.{ .bus = 1, .dev = 3, .fun = 1 }} } },
    } },
    .{ .name = "many", .entries = &many },
    .{ .name = "bridge", .entries = &.{.{ .rmrr = .{ .base = usb_base, .limit = usb_limit, .scopes = &.{.{ .dev = 2, .type = 2 }} } }} },
    .{ .name = "behind", .entries = &.{.{ .rmrr = .{ .base = usb_base, .limit = usb_limit, .scopes = &.{.{ .dev = 2, .length = 10 }} } }} },
    .{ .name = "above", .entries = &.{.{ .rmrr = .{ .base = 0x17e000000, .limit = 0x17e003fff, .scopes = &.{.{ .dev = 2 }} } }} },
    .{ .name = "drhd-above", .entries = &.{.{ .drhd = 0x1fed90000 }} },
    .{ .name = "unknown", .entries = &.{.{ .other = 3 }} },
    .{ .name = "atsr", .entries = &.{.{ .other = 2 }} },
};

/// One region more than the kernel keeps (CONFIG_MAX_RMRR_ENTRIES, 32).
const many = blk: {
    var e: [33]Entry = undefined;
    for (&e, 0..) |*r, i| r.* = .{ .rmrr = .{ .base = usb_base, .limit = usb_base + 0xfff, .scopes = scope(i % 32, i / 32) } };
    break :blk e;
};

fn scope(comptime dev: u8, comptime fun: u8) []const Scope {
    return &.{.{ .dev = dev, .fun = fun }};
}

fn int(out: *std.ArrayList(u8), arena: std.mem.Allocator, comptime T: type, v: T) !void {
    var buf: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &buf, v, .little);
    try out.appendSlice(arena, &buf);
}

fn body(arena: std.mem.Allocator, table: Table) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try int(&out, arena, u8, 38); // host address width, minus one
    try int(&out, arena, u8, 0); // flags
    try out.appendNTimes(arena, 0, 10);
    for (table.entries) |entry| switch (entry) {
        .drhd => |base| {
            try int(&out, arena, u16, 0);
            try int(&out, arena, u16, 16);
            try int(&out, arena, u8, 1); // all devices of the segment
            try int(&out, arena, u8, 0);
            try int(&out, arena, u16, 0); // segment
            try int(&out, arena, u64, base);
        },
        .rmrr => |r| {
            var len: u16 = 24;
            for (r.scopes) |s| len += s.length;
            try int(&out, arena, u16, 1);
            try int(&out, arena, u16, len);
            try int(&out, arena, u16, 0);
            try int(&out, arena, u16, 0); // segment
            try int(&out, arena, u64, r.base);
            try int(&out, arena, u64, r.limit);
            for (r.scopes) |s| {
                try int(&out, arena, u8, s.type);
                try int(&out, arena, u8, s.length);
                try int(&out, arena, u16, 0);
                try int(&out, arena, u8, 0); // enumeration ID
                try int(&out, arena, u8, s.bus);
                try int(&out, arena, u8, s.dev);
                try int(&out, arena, u8, s.fun);
                try out.appendNTimes(arena, 0, s.length - 8); // more path entries
            }
        },
        .other => |type_| {
            try int(&out, arena, u16, type_);
            try int(&out, arena, u16, 8);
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
    std.debug.print("usage: dmar <table> <output-file>\n", .{});
    return 2;
}

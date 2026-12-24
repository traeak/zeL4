// SPDX-License-Identifier: BSD-2-Clause
//
// Compare the boot logs of the reference C kernel and zeL4, booted with the
// same QEMU command, from the first "Boot config:" line up to an end marker.
//
// Lines must match exactly, except for what legitimately differs between the
// two kernel images:
//   - addresses that follow from the kernel image size (start=, end=,
//     p_start=, p_end=, from=, to= values) are replaced with '*';
//   - "Kernel loaded to:" (the image itself) is dropped;
//   - upstream's microarchitecture warning, which zeL4 does not port (it only
//     knows Intel model numbers; zeL4 targets x86-64-v3), is dropped;
//   - the end of each reserved region (the kernel and root task images) is
//     replaced with '*';
//   - from a bootinfo dump (user/bidump), the RAM untypeds that cover the
//     kernel images' memory are dropped: those below the first address, at
//     or above both logs' reserved regions, where both logs have a RAM
//     untyped. The remaining untypeds lose their indices, and the untyped
//     and empty slot regions' shared bound is replaced with '*'.
//     The dropped untypeds normally reach that first common address. They
//     may instead end short of it, at the same address in both logs, when a
//     memory hole follows (under UEFI, OVMF's firmware memory at 0x800000):
//     past a hole both kernels' untypeds restart at the same region start;
//   - a report of refused DMA that is the same as the one just before it is
//     dropped, once: on a busy host QEMU's intel-iommu now and then reports
//     one transfer twice, on either kernel (PLAN.md, M14 step 3).
//
// Before comparing, each log's userland image move ("Moving loaded userland
// images ... from= to= size=") is checked against the RAM regions the kernel
// added: source and destination must each lie in one region (PLAN.md, M7:
// upstream's move crossed memory holes).
//
// With --iommus, both logs are zeL4's, with different kinds of IOMMU (Intel's
// first). They are compared from the end of the boot on, and:
//   - reports of refused DMA that follow each other are taken as one, and only
//     the device in them is compared: the IOMMUs report different things, and
//     QEMU's split a transfer differently;
//   - the address of a TCB is replaced with '*': the IOMMUs' tables take
//     different amounts of memory.
//
// Usage: bootlog-diff [--iommus] <end-marker> <reference.log> <zel4.log>

const std = @import("std");

const dropped_prefixes = [_][]const u8{
    "Kernel loaded to:",
    "Warning: Your kernel was not compiled for the current microarchitecture.",
};

const address_keys = [_][]const u8{ "start=", "end=", "p_start=", "p_end=", "from=", "to=" };

/// The kernel's userError lines name the C (or Zig) function and line that
/// reported the error: "<<seL4(CPU 0) [func/line T0x... ...". Those differ
/// by construction; everything else in the line is compared.
const user_error_tag = "seL4(CPU ";

/// The index just past "[func/line" in a userError line, and where
/// "func/line" starts, if the line is one.
fn userErrorSite(line: []const u8) ?struct { start: usize, end: usize } {
    const tag = std.mem.indexOf(u8, line, user_error_tag) orelse return null;
    const open = (std.mem.indexOfPos(u8, line, tag, " [") orelse return null) + 1;
    const sp = std.mem.indexOfScalarPos(u8, line, open, ' ') orelse return null;
    const site = line[open + 1 .. sp];
    const slash = std.mem.lastIndexOfScalar(u8, site, '/') orelse return null;
    if (slash == 0 or slash + 1 == site.len) return null;
    for (site[slash + 1 ..]) |c| if (!std.ascii.isDigit(c)) return null;
    return .{ .start = open + 1, .end = sp };
}

/// DumpScheduler's line for the idle thread shows its IP, an address in the
/// kernel image once the idle thread has run; the images differ. The IP is
/// the third column ("idle_thread", the state "idle", then the IP).
fn maskIdleIP(arena: std.mem.Allocator, line: []const u8) !?[]const u8 {
    if (!std.mem.startsWith(u8, line, "idle_thread ")) return null;
    var it = std.mem.tokenizeScalar(u8, line, ' ');
    _ = it.next(); // name
    const state = it.next() orelse return null;
    if (!std.mem.eql(u8, state, "idle")) return null;
    const ip_start = it.index + (std.mem.indexOfNone(u8, line[it.index..], " ") orelse return null);
    const ip = it.next() orelse return null;
    if (!std.mem.startsWith(u8, ip, "0x") and !std.mem.eql(u8, ip, "0")) return null;
    return try std.mem.concat(arena, u8, &.{ line[0..ip_start], "*", line[ip_start + ip.len ..] });
}

fn normalize(arena: std.mem.Allocator, line_in: []const u8) !?[]const u8 {
    for (dropped_prefixes) |p| if (std.mem.startsWith(u8, std.mem.trimStart(u8, line_in, " \t"), p)) return null;
    const line = (try maskIdleIP(arena, line_in)) orelse line_in;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    if (userErrorSite(line)) |site| {
        try out.appendSlice(arena, line[0..site.start]);
        try out.appendSlice(arena, "*/*");
        i = site.end;
    }
    outer: while (i < line.len) {
        // Only match a key at a word start.
        if (i == 0 or line[i - 1] == ' ') {
            for (address_keys) |k| {
                if (std.mem.startsWith(u8, line[i..], k)) {
                    try out.appendSlice(arena, k);
                    try out.append(arena, '*');
                    i += k.len;
                    while (i < line.len and line[i] != ' ') i += 1;
                    continue :outer;
                }
            }
        }
        try out.append(arena, line[i]);
        i += 1;
    }
    return out.items;
}

const PPTR_BASE: u64 = 0xffffff8000000000;

/// The highest end, as a physical address, of the reserved regions listed
/// after "Reserved virt address space regions:" (before normalisation).
fn reservedEnd(lines: []const []const u8) ?u64 {
    var in_list = false;
    var end: ?u64 = null;
    for (lines) |l| {
        if (std.mem.startsWith(u8, l, "Reserved virt address space regions:")) {
            in_list = true;
            continue;
        }
        if (!in_list) continue;
        const t = std.mem.trim(u8, l, " ");
        if (t.len < 2 or t[0] != '[') break;
        const dots = std.mem.indexOf(u8, t, "..") orelse break;
        const close = std.mem.indexOfScalar(u8, t, ')') orelse break;
        const e = std.fmt.parseInt(u64, t[dots + 2 .. close], 16) catch break;
        end = @max(end orelse 0, e -% PPTR_BASE);
    }
    return end;
}

const Untyped = struct { paddr: u64, size_bits: u6, ram: bool };

/// Parse "untyped N: paddr=0x... sizeBits=S ram|device".
fn parseUntyped(l: []const u8) ?Untyped {
    if (!std.mem.startsWith(u8, l, "untyped ")) return null;
    const p = std.mem.indexOf(u8, l, "paddr=0x") orelse return null;
    const rest = l[p + "paddr=0x".len ..];
    const sp = std.mem.indexOfScalar(u8, rest, ' ') orelse return null;
    const paddr = std.fmt.parseInt(u64, rest[0..sp], 16) catch return null;
    const sb = std.mem.indexOf(u8, l, "sizeBits=") orelse return null;
    const sb_rest = l[sb + "sizeBits=".len ..];
    const sb_end = std.mem.indexOfScalar(u8, sb_rest, ' ') orelse return null;
    const size_bits = std.fmt.parseInt(u6, sb_rest[0..sb_end], 10) catch return null;
    return .{ .paddr = paddr, .size_bits = size_bits, .ram = std.mem.endsWith(u8, l, " ram") };
}

/// Drop the RAM untypeds that depend on the kernel image sizes, strip
/// untyped indices, and mask the untyped/empty slot bound (see the header).
fn normalizeUntypeds(arena: std.mem.Allocator, a: *[]const []const u8, b: *[]const []const u8) !void {
    const ea = reservedEnd(a.*) orelse return;
    const eb = reservedEnd(b.*) orelse return;
    const lo = @max(ea, eb);
    // The first RAM untyped address a, lo <= a, present in both logs.
    var threshold: ?u64 = null;
    for (a.*) |la| {
        const ua = parseUntyped(la) orelse continue;
        if (!ua.ram or ua.paddr < lo) continue;
        for (b.*) |lb| {
            const ub = parseUntyped(lb) orelse continue;
            if (ub.ram and ub.paddr == ua.paddr) {
                threshold = @min(threshold orelse ua.paddr, ua.paddr);
                break;
            }
        }
    }
    const any_untyped = for (a.*) |l| {
        if (parseUntyped(l) != null) break true;
    } else false;
    if (!any_untyped) return;
    const th = threshold orelse return error.NoCommonRamUntyped;
    const na = try checkDropped(a.*, ea, th);
    const nb = try checkDropped(b.*, eb, th);
    const reach = (na == null or na.? == th) and (nb == null or nb.? == th);
    if (!reach) {
        // Both free runs stop at a memory hole: they must stop at the same
        // address, and checkDropped has shown neither log has RAM untypeds
        // between there and the threshold.
        if (na == null or nb == null or na.? != nb.?) return error.FreeUntypedsDoNotReachThreshold;
    } else if (std.math.ceilPowerOfTwoAssert(u64, lo) < th) {
        // Size-aligned chunks cannot straddle the next power of two above
        // both images, so both decompositions agree from there at the latest:
        // a higher threshold means a real difference is being masked.
        return error.UntypedMaskTooHigh;
    }
    for ([_]*[]const []const u8{ a, b }) |lines| {
        var out: std.ArrayList([]const u8) = .empty;
        for (lines.*) |l| {
            if (parseUntyped(l)) |u| {
                if (u.ram and u.paddr < th) continue;
                const colon = std.mem.indexOfScalar(u8, l, ':').?;
                try out.append(arena, try std.fmt.allocPrint(arena, "untyped:{s}", .{l[colon + 1 ..]}));
            } else if (std.mem.startsWith(u8, l, "untyped=[")) {
                const dots = std.mem.indexOf(u8, l, "..").?;
                try out.append(arena, try std.fmt.allocPrint(arena, "{s}..*)", .{l[0..dots]}));
            } else if (std.mem.startsWith(u8, l, "empty=[")) {
                const dots = std.mem.indexOf(u8, l, "..").?;
                try out.append(arena, try std.fmt.allocPrint(arena, "empty=[*{s}", .{l[dots..]}));
            } else {
                try out.append(arena, l);
            }
        }
        lines.* = out.items;
    }
}

/// The physical address where the kernel image is loaded (seL4
/// KERNEL_ELF_PADDR_BASE on pc99).
const KERNEL_ELF_PADDR_BASE: u64 = 0x100000;

/// The RAM untypeds dropped from one log must still have the expected shape:
/// below its reserved end, the reusable boot part of the kernel image, one
/// contiguous run from KERNEL_ELF_PADDR_BASE; at or above it, free memory, one
/// contiguous run, which the caller checks ends at the threshold or at the
/// same hole in both logs. Returns the run's end, null if there is none.
fn checkDropped(lines: []const []const u8, reserved_end: u64, threshold: u64) !?u64 {
    var boot_next: u64 = KERNEL_ELF_PADDR_BASE;
    var free_next: ?u64 = null;
    for (lines) |l| {
        const u = parseUntyped(l) orelse continue;
        if (!u.ram or threshold <= u.paddr) continue;
        const end = u.paddr + (@as(u64, 1) << u.size_bits);
        if (u.paddr < reserved_end) {
            if (u.paddr != boot_next or reserved_end < end) return error.BootUntypedsNotContiguous;
            boot_next = end;
        } else {
            if (free_next) |n| if (u.paddr != n) return error.FreeUntypedsNotContiguous;
            free_next = end;
        }
    }
    return free_next;
}

/// Parse the hex number at the start of s (after an optional "0x").
fn hexAt(s: []const u8) ?u64 {
    const t = if (std.mem.startsWith(u8, s, "0x")) s[2..] else s;
    var end: usize = 0;
    while (end < t.len and std.ascii.isHex(t[end])) end += 1;
    return std.fmt.parseInt(u64, t[0..end], 16) catch null;
}

fn valueAfter(l: []const u8, key: []const u8) ?u64 {
    const at = std.mem.indexOf(u8, l, key) orelse return null;
    return hexAt(l[at + key.len ..]);
}

/// The userland image move must read and write RAM only: its source and its
/// destination each lie within one "Adding physical memory region" range.
fn checkImageMove(text: []const u8) !void {
    var buf: [64][2]u64 = undefined;
    var regions: std.ArrayList([2]u64) = .initBuffer(&buf);
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| {
        const add = "Adding physical memory region 0x";
        if (std.mem.indexOf(u8, l, add)) |at| {
            const rest = l[at + add.len ..];
            const dash = std.mem.indexOf(u8, rest, "-0x") orelse continue;
            const start = hexAt(rest[0..dash]) orelse continue;
            const end = hexAt(rest[dash + 1 ..]) orelse continue;
            regions.appendBounded(.{ start, end }) catch return error.TooManyRegions;
            continue;
        }
        if (std.mem.indexOf(u8, l, "Moving loaded userland images to final location:") == null) continue;
        const from = valueAfter(l, "from=") orelse return error.BadImageMoveLine;
        const to = valueAfter(l, "to=") orelse return error.BadImageMoveLine;
        const size = valueAfter(l, "size=") orelse return error.BadImageMoveLine;
        for ([_]u64{ from, to }) |p| {
            const inside = for (regions.items) |r| {
                if (r[0] <= p and p + size <= r[1]) break true;
            } else false;
            if (!inside) return error.UserImageOutsideRam;
        }
    }
}

/// Mask the ends of the reserved regions (the kernel and root task images).
fn maskReserved(arena: std.mem.Allocator, lines: []const []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var in_list = false;
    for (lines) |l| {
        if (std.mem.startsWith(u8, l, "Reserved virt address space regions:")) {
            in_list = true;
            try out.append(arena, l);
            continue;
        }
        if (in_list) {
            const t = std.mem.trim(u8, l, " ");
            if (0 < t.len and t[0] == '[') {
                if (std.mem.indexOf(u8, l, "..")) |dots| {
                    try out.append(arena, try std.fmt.allocPrint(arena, "{s}..*)", .{l[0..dots]}));
                    continue;
                }
            }
            in_list = false;
        }
        try out.append(arena, l);
    }
    return out.items;
}

/// Lines from the first "Boot config:" to the end marker, cleaned of CR and
/// terminal escape sequences, normalised.
fn extract(arena: std.mem.Allocator, text: []const u8, end_marker: []const u8) ![]const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    var started = false;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        var clean: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < raw.len) : (i += 1) {
            const c = raw[i];
            if (c == '\r') continue;
            if (c == 0x1b) { // ESC [ ... final byte
                i += 1;
                if (i < raw.len and raw[i] == '[') {
                    i += 1;
                    while (i < raw.len and !std.ascii.isAlphabetic(raw[i])) i += 1;
                }
                continue;
            }
            try clean.append(arena, c);
        }
        const line = clean.items;
        if (!started) {
            const at = std.mem.indexOf(u8, line, "Boot config:") orelse continue;
            started = true;
            if (try normalize(arena, line[at..])) |n| try lines.append(arena, n);
            continue;
        }
        if (try normalize(arena, line)) |n| try lines.append(arena, n);
        if (std.mem.indexOf(u8, line, end_marker) != null) return lines.items;
    }
    return error.EndMarkerNotFound;
}

/// Where a report of refused DMA is there twice in a row, drop one of the two.
/// A third is kept: a kernel that reports the same thing on and on is wrong.
fn dropSecondReports(arena: std.mem.Allocator, lines: []const []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var may_drop = false;
    for (lines, 0..) |l, i| {
        const again = 0 < i and std.mem.startsWith(u8, l, "IOMMU: DMA ") and std.mem.eql(u8, l, lines[i - 1]);
        if (again and may_drop) {
            may_drop = false;
            continue;
        }
        if (!again) may_drop = true;
        try out.append(arena, l);
    }
    return out.items;
}

const boot_end = "Booting all finished";
const dma_report = " page fault from ";

/// The lines after the boot, for --iommus (see the header).
fn normalizeIommu(arena: std.mem.Allocator, lines: []const []const u8) ![]const []const u8 {
    const start = for (lines, 0..) |l, i| {
        if (std.mem.startsWith(u8, l, boot_end)) break i;
    } else return error.BootNotFinished;
    var out: std.ArrayList([]const u8) = .empty;
    var last_report: ?[]const u8 = null;
    for (lines[start..]) |l| {
        if (std.mem.startsWith(u8, l, "IOMMU: DMA ")) {
            const at = std.mem.indexOf(u8, l, dma_report) orelse return error.BadReport;
            const rest = l[at + dma_report.len ..];
            const device = rest[0 .. std.mem.indexOfScalar(u8, rest, ' ') orelse return error.BadReport];
            if (last_report) |d| if (std.mem.eql(u8, d, device)) continue;
            last_report = device;
            try out.append(arena, try std.mem.concat(arena, u8, &.{ "IOMMU: DMA refused from ", device }));
            continue;
        }
        last_report = null;
        try out.append(arena, try maskTcb(arena, l));
    }
    return out.items;
}

fn maskTcb(arena: std.mem.Allocator, line: []const u8) ![]const u8 {
    for ([_][]const u8{ " T0x", "from user thread 0x" }) |key| {
        const at = (std.mem.indexOf(u8, line, key) orelse continue) + key.len;
        var end = at;
        while (end < line.len and std.ascii.isHex(line[end])) end += 1;
        return std.mem.concat(arena, u8, &.{ line[0..at], "*", line[end..] });
    }
    return line;
}

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const all_args = try init.minimal.args.toSlice(arena);
    const iommus = 1 < all_args.len and std.mem.eql(u8, all_args[1], "--iommus");
    const args = if (iommus) all_args[1..] else all_args;
    if (args.len != 4) {
        std.debug.print("usage: bootlog-diff [--iommus] <end-marker> <reference.log> <zel4.log>\n", .{});
        return 2;
    }
    const cwd = std.Io.Dir.cwd();
    const ref_text = try cwd.readFileAlloc(init.io, args[2], arena, .limited(16 << 20));
    const zel_text = try cwd.readFileAlloc(init.io, args[3], arena, .limited(16 << 20));
    for ([_][]const u8{ ref_text, zel_text }, [_][]const u8{ "reference", "zeL4" }) |text, who| {
        checkImageMove(text) catch |err| {
            std.debug.print("bootlog-diff: {s} log: {s}\n", .{ who, @errorName(err) });
            return 1;
        };
    }
    var ref = extract(arena, ref_text, args[1]) catch |err| {
        std.debug.print("bootlog-diff: reference log: {s}\n", .{@errorName(err)});
        return 1;
    };
    var zel = extract(arena, zel_text, args[1]) catch |err| {
        std.debug.print("bootlog-diff: zeL4 log: {s}\n", .{@errorName(err)});
        return 1;
    };

    if (iommus) {
        for ([_]*[]const []const u8{ &ref, &zel }) |log| {
            log.* = normalizeIommu(arena, log.*) catch |err| {
                std.debug.print("bootlog-diff: {s}\n", .{@errorName(err)});
                return 1;
            };
        }
    } else {
        normalizeUntypeds(arena, &ref, &zel) catch |err| {
            std.debug.print("bootlog-diff: {s}\n", .{@errorName(err)});
            return 1;
        };
        ref = try dropSecondReports(arena, try maskReserved(arena, ref));
        zel = try dropSecondReports(arena, try maskReserved(arena, zel));
    }

    var mismatches: usize = 0;
    const n = @max(ref.len, zel.len);
    for (0..n) |i| {
        const a: []const u8 = if (i < ref.len) ref[i] else "<missing>";
        const b: []const u8 = if (i < zel.len) zel[i] else "<missing>";
        if (!std.mem.eql(u8, a, b)) {
            mismatches += 1;
            std.debug.print("line {d}:\n  reference: {s}\n  zeL4:      {s}\n", .{ i + 1, a, b });
        }
    }
    if (mismatches != 0) {
        std.debug.print("bootlog-diff: {d} line(s) differ\n", .{mismatches});
        return 1;
    }
    std.debug.print("bootlog-diff: {d} lines match\n", .{ref.len});
    return 0;
}

test "logs with different IOMMUs" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const got = try normalizeIommu(arena, &.{
        "IOMMU 0x0: enabling... enabled",
        "Booting all finished, dropped to user space",
        "IOMMU: DMA read page fault from 0x28 (bus: 0x0/dev: 0x5/fun: 0x0) on address 0x0:0 with flags 0xa",
        "IOMMU: DMA write page fault from 0x28 (bus: 0x0/dev: 0x5/fun: 0x0) on address 0x0:8 with reason code 0x2",
        "IOMMU: DMA read page fault from 0x30 (bus: 0x0/dev: 0x6/fun: 0x0) on address 0x0:0 with flags 0xa",
        "a: blocked",
        "IOMMU: DMA read page fault from 0x30 (bus: 0x0/dev: 0x6/fun: 0x0) on address 0x0:0 with flags 0xa",
        "IOMMU 0x0: event log overflow",
        "<<seL4(CPU 0) [*/* T0xffffff801fec5800 \"rootserver\" @40bafd]: X>>",
        "Debug halt syscall from user thread 0xffffff801fec5800 \"rootserver\"",
    });
    const want = [_][]const u8{
        "Booting all finished, dropped to user space",
        "IOMMU: DMA refused from 0x28",
        "IOMMU: DMA refused from 0x30",
        "a: blocked",
        "IOMMU: DMA refused from 0x30",
        "IOMMU 0x0: event log overflow",
        "<<seL4(CPU 0) [*/* T0x* \"rootserver\" @40bafd]: X>>",
        "Debug halt syscall from user thread 0x* \"rootserver\"",
    };
    try std.testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try std.testing.expectEqualStrings(w, g);
    try std.testing.expectError(error.BootNotFinished, normalizeIommu(arena, &.{"IOMMU"}));
}

test "a second report of the same refused DMA is dropped, not a third" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = "IOMMU: DMA write page fault from 0x18 (bus: 0x0/dev: 0x3/fun: 0x0) on address 0x0:1246000 with reason code 0x5";
    const b = "IOMMU: DMA write page fault from 0x18 (bus: 0x0/dev: 0x3/fun: 0x0) on address 0x0:1247000 with reason code 0x5";
    const got = try dropSecondReports(arena_state.allocator(), &.{ a, a, "x", "x", a, b, b, a, a, a, a });
    const want = [_][]const u8{ a, "x", "x", a, b, a, a, a };
    try std.testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try std.testing.expectEqualStrings(w, g);
}

test "address values are normalised" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const n = (try normalize(a.allocator(), "  module #0: start=0x760000 end=0x8a4710 size=0x144710 name='x'")).?;
    try std.testing.expectEqualStrings("  module #0: start=* end=* size=0x144710 name='x'", n);
    try std.testing.expect(try normalize(a.allocator(), "Kernel loaded to: start=0x1") == null);
}

test "kernel-image-dependent untypeds are dropped" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var a: []const []const u8 = &.{
        "Reserved virt address space regions: 1",
        "  [ffffff8000100000..ffffff80007ac000)",
        "untyped=[16..21)",
        "untyped 0: paddr=0x0 sizeBits=19 device",
        "untyped 1: paddr=0x100000 sizeBits=20 ram",
        "untyped 2: paddr=0x7b8000 sizeBits=15 ram",
        "untyped 3: paddr=0x7c0000 sizeBits=18 ram",
        "untyped 4: paddr=0x800000 sizeBits=23 ram",
        "empty=[21..524288)",
    };
    var b: []const []const u8 = &.{
        "Reserved virt address space regions: 1",
        "  [ffffff8000100000..ffffff8000200000)",
        "untyped=[16..20)",
        "untyped 0: paddr=0x0 sizeBits=19 device",
        "untyped 1: paddr=0x100000 sizeBits=15 ram",
        "untyped 2: paddr=0x400000 sizeBits=22 ram",
        "untyped 3: paddr=0x800000 sizeBits=23 ram",
        "empty=[20..524288)",
    };
    try normalizeUntypeds(arena, &a, &b);
    a = try maskReserved(arena, a);
    b = try maskReserved(arena, b);
    try std.testing.expectEqual(a.len, b.len);
    for (a, b) |x, y| try std.testing.expectEqualStrings(x, y);
    try std.testing.expectEqualStrings("  [ffffff8000100000..*)", a[1]);
    try std.testing.expectEqualStrings("untyped: paddr=0x800000 sizeBits=23 ram", a[4]);
}

test "a masked difference above the images is rejected" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var a: []const []const u8 = &.{
        "Reserved virt address space regions: 1",
        "  [ffffff8000100000..ffffff8000200000)",
        "untyped 0: paddr=0x200000 sizeBits=21 ram",
        "untyped 1: paddr=0x400000 sizeBits=22 ram",
        "untyped 2: paddr=0x2000000 sizeBits=25 ram",
    };
    var b: []const []const u8 = &.{
        "Reserved virt address space regions: 1",
        "  [ffffff8000100000..ffffff8000200000)",
        "untyped 0: paddr=0x200000 sizeBits=21 ram",
        "untyped 1: paddr=0x400000 sizeBits=21 ram",
        "untyped 2: paddr=0x2000000 sizeBits=25 ram",
    };
    // Same untyped at 0x200000, so nothing is masked there; the difference
    // at 0x400000 must then show up as a line mismatch, not be hidden.
    try normalizeUntypeds(arena, &a, &b);
    try std.testing.expect(!std.mem.eql(u8, a[3], b[3]));
}

test "a mask reaching past the images' power-of-two boundary is an error" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var a: []const []const u8 = &.{
        "Reserved virt address space regions: 1",
        "  [ffffff8000100000..ffffff8000200000)",
        "untyped 0: paddr=0x200000 sizeBits=21 ram",
        "untyped 1: paddr=0x400000 sizeBits=22 ram",
    };
    var b: []const []const u8 = &.{
        "Reserved virt address space regions: 1",
        "  [ffffff8000100000..ffffff8000200000)",
        "untyped 0: paddr=0x280000 sizeBits=19 ram",
        "untyped 1: paddr=0x300000 sizeBits=20 ram",
        "untyped 2: paddr=0x400000 sizeBits=22 ram",
    };
    try std.testing.expectError(error.UntypedMaskTooHigh, normalizeUntypeds(arena, &a, &b));
}

test "dropped untypeds may stop at the same memory hole in both logs" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // OVMF: RAM to 0x800000, a hole, RAM again from 0x808000.
    const a_src = [_][]const u8{
        "Reserved virt address space regions: 1",
        "  [ffffff8000100000..ffffff80007b1000)",
        "untyped 0: paddr=0x100000 sizeBits=20 ram",
        "untyped 1: paddr=0x7b1000 sizeBits=12 ram",
        "untyped 2: paddr=0x7b2000 sizeBits=13 ram",
        "untyped 3: paddr=0x7b4000 sizeBits=14 ram",
        "untyped 4: paddr=0x7b8000 sizeBits=15 ram",
        "untyped 5: paddr=0x7c0000 sizeBits=18 ram",
        "untyped 6: paddr=0x808000 sizeBits=13 ram",
    };
    const b_src = [_][]const u8{
        "Reserved virt address space regions: 1",
        "  [ffffff8000100000..ffffff8000275000)",
        "untyped 0: paddr=0x100000 sizeBits=15 ram",
        "untyped 1: paddr=0x275000 sizeBits=12 ram",
        "untyped 2: paddr=0x276000 sizeBits=13 ram",
        "untyped 3: paddr=0x278000 sizeBits=15 ram",
        "untyped 4: paddr=0x280000 sizeBits=19 ram",
        "untyped 5: paddr=0x300000 sizeBits=20 ram",
        "untyped 6: paddr=0x400000 sizeBits=22 ram",
        "untyped 7: paddr=0x808000 sizeBits=13 ram",
    };
    var a: []const []const u8 = &a_src;
    var b: []const []const u8 = &b_src;
    try normalizeUntypeds(arena, &a, &b);
    try std.testing.expectEqualStrings("untyped: paddr=0x808000 sizeBits=13 ram", a[a.len - 1]);
    try std.testing.expectEqualStrings(a[a.len - 1], b[b.len - 1]);

    // One log's free memory stops early (0x400000 is missing): an error,
    // not a masked difference.
    var c: []const []const u8 = &a_src;
    const d_src = b_src[0 .. b_src.len - 2] ++ b_src[b_src.len - 1 ..];
    var d: []const []const u8 = d_src;
    try std.testing.expectError(error.FreeUntypedsDoNotReachThreshold, normalizeUntypeds(arena, &c, &d));
}

test "a userland image move outside RAM is rejected" {
    const regions =
        "Adding physical memory region 0x100000-0x800000\n" ++
        "Adding physical memory region 0x900000-0x1ee42000\n";
    try checkImageMove(regions ++ "Moving loaded userland images to final location: from=0x18d8000 to=0x900000 size=0x857000\n");
    try checkImageMove(regions ++ "Moving loaded userland images to final location: from=0x4cc000 to=0x223000 size=0x52000\n");
    // Upstream's move of hello under GRUB/OVMF: the destination covers the hole.
    try std.testing.expectError(error.UserImageOutsideRam, checkImageMove(regions ++
        "Moving loaded userland images to final location: from=0x18d8000 to=0x75f000 size=0x857000\n"));
}

test "only the function and line of a userError line are masked" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const esc = "\x1b[0m\x1b[1m<<\x1b[0m\x1b[32mseL4(CPU 0)\x1b[0m\x1b[1m [";
    const a = (try normalize(arena, esc ++ "decodeCNodeInvocation/54 T0xff \"rootserver\" @400022]: Bad.>>")).?;
    const b = (try normalize(arena, esc ++ "decodeCNodeInvocation/71 T0xff \"rootserver\" @400022]: Bad.>>")).?;
    try std.testing.expectEqualStrings(a, b);
    const c = (try normalize(arena, esc ++ "decodeCNodeInvocation/54 T0xff \"rootserver\" @400022]: Worse.>>")).?;
    try std.testing.expect(!std.mem.eql(u8, a, c));
    const d = (try normalize(arena, esc ++ "decodeCNodeInvocation/54 T0xfe \"rootserver\" @400022]: Bad.>>")).?;
    try std.testing.expect(!std.mem.eql(u8, a, d));
    // Not a userError line: nothing masked.
    try std.testing.expectEqualStrings("[x/1 y]", (try normalize(arena, "[x/1 y]")).?);
}

test "the idle thread's IP is masked, other DumpScheduler lines are not" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const a = (try normalize(arena, "idle_thread    idle    0xffffffff80712895      0      0")).?;
    const b = (try normalize(arena, "idle_thread    idle    0                       0      0")).?;
    try std.testing.expectEqualStrings("idle_thread    idle    *      0      0", a);
    try std.testing.expectEqualStrings("idle_thread    idle    *                       0      0", b);
    const r = (try normalize(arena, "rootserver     running 0x400022              255      0")).?;
    try std.testing.expectEqualStrings("rootserver     running 0x400022              255      0", r);
    const p = (try normalize(arena, "idle_thread    idle    0x1      1      0")).?;
    try std.testing.expect(!std.mem.eql(u8, a, p));
}

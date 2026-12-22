// SPDX-License-Identifier: BSD-2-Clause
//
// Compare the PCI functions that user/devices lists with those QEMU has,
// by its monitor's "info pci": the same functions, each with the same IDs,
// the same buses behind it, and the same BARs, with their type, address and
// size. QEMU does not list capabilities.
//
// QEMU lists them after the root task is done, so this also shows that sizing
// left the BARs as they were, and enabled: a BAR whose decoding is off is
// "not mapped" there.
//
// Usage: pci-check <serial log> <monitor output> <functions at least>

const std = @import("std");

const Bar = struct {
    index: u8,
    io: bool,
    /// 0 for ports.
    bits: u8,
    prefetchable: bool,
    first: u64,
    last: u64,
};

const Function = struct {
    bus: u16,
    dev: u16,
    func: u16,
    vendor: u16 = 0,
    device: u16 = 0,
    secondary: ?u16 = null,
    subordinate: ?u16 = null,
    bars: [8]Bar = undefined,
    n: usize = 0,

    fn add(f: *Function, b: Bar) !void {
        if (f.n == f.bars.len) return error.TooManyBars;
        f.bars[f.n] = b;
        f.n += 1;
    }

    fn key(f: Function) u32 {
        return @as(u32, f.bus) << 16 | @as(u32, f.dev) << 8 | f.func;
    }

    fn before(_: void, a: Function, b: Function) bool {
        return a.key() < b.key();
    }

    pub fn format(f: Function, w: *std.Io.Writer) !void {
        try w.print("{x:0>2}:{x:0>2}.{d} {x:0>4}:{x:0>4}", .{ f.bus, f.dev, f.func, f.vendor, f.device });
        if (f.secondary) |s| try w.print(", to buses {d} to {?d}", .{ s, f.subordinate });
        for (f.bars[0..f.n]) |b| try w.print("\n    BAR {d}: {s} {d} bits{s} 0x{x} to 0x{x}", .{ b.index, if (b.io) "ports" else "memory", b.bits, if (b.prefetchable) ", prefetchable" else "", b.first, b.last });
    }
};

fn eql(a: Function, b: Function) bool {
    if (a.key() != b.key() or a.vendor != b.vendor or a.device != b.device or a.n != b.n) return false;
    if (a.secondary != b.secondary or a.subordinate != b.subordinate) return false;
    for (a.bars[0..a.n], b.bars[0..b.n]) |x, y| if (!std.meta.eql(x, y)) return false;
    return true;
}

/// The words and numbers of a line.
const Words = std.mem.TokenIterator(u8, .any);
fn words(line: []const u8) Words {
    return std.mem.tokenizeAny(u8, line, " ,:[].\t\r");
}

fn number(w: *Words) !u16 {
    return std.fmt.parseInt(u16, w.next() orelse return error.BadLine, 10);
}
fn hex(comptime T: type, w: *Words) !T {
    const s = w.next() orelse return error.BadLine;
    return std.fmt.parseInt(T, if (std.mem.startsWith(u8, s, "0x")) s[2..] else s, 16);
}

/// The root task's list, between the lines around it.
fn parseTask(gpa: std.mem.Allocator, text: []const u8) !std.ArrayList(Function) {
    var list: std.ArrayList(Function) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var w = words(line);
        const word = w.next() orelse continue;
        if (std.mem.startsWith(u8, line, "PCI functions: ")) return list;
        // 00:1f.2 8086:2922 class 010601 revision 02
        if (std.mem.indexOf(u8, line, " class ") != null and std.mem.indexOf(u8, line, " revision ") != null and 7 < line.len and line[2] == ':' and line[5] == '.') {
            var v = words(line);
            try list.append(gpa, .{ .bus = try hex(u16, &v), .dev = try hex(u16, &v), .func = try hex(u16, &v), .vendor = try hex(u16, &v), .device = try hex(u16, &v) });
            continue;
        }
        if (list.items.len == 0) continue;
        const f = &list.items[list.items.len - 1];
        if (std.mem.eql(u8, word, "bridge")) {
            // bridge to buses 1 to 2
            _ = w.next();
            _ = w.next();
            f.secondary = try number(&w);
            _ = w.next();
            f.subordinate = try number(&w);
        } else if (std.mem.eql(u8, word, "BAR")) {
            // BAR 4: 64-bit memory, prefetchable, at 0xfd200000, size 0x4000
            const index: u8 = @intCast(try number(&w));
            const kind = w.next() orelse return error.BadLine;
            const io = std.mem.eql(u8, kind, "I/O");
            const bits: u8 = if (io) 0 else if (std.mem.eql(u8, kind, "64-bit")) 64 else if (std.mem.eql(u8, kind, "32-bit")) 32 else return error.BadLine;
            _ = w.next();
            var at = w.next() orelse return error.BadLine;
            const prefetchable = std.mem.eql(u8, at, "prefetchable");
            if (prefetchable) at = w.next() orelse return error.BadLine;
            if (!std.mem.eql(u8, at, "at")) return error.BadLine;
            const first = try hex(u64, &w);
            _ = w.next();
            const size = try hex(u64, &w);
            try f.add(.{ .index = index, .io = io, .bits = bits, .prefetchable = prefetchable, .first = first, .last = first +% size -% 1 });
        }
    }
    return error.NoEnd;
}

/// QEMU's "info pci". Its BAR6 is the expansion ROM, which we do not list.
fn parseQemu(gpa: std.mem.Allocator, text: []const u8) !std.ArrayList(Function) {
    var list: std.ArrayList(Function) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var w = words(line);
        const word = w.next() orelse continue;
        // Bus  0, device  31, function 2:
        if (std.mem.eql(u8, word, "Bus")) {
            const bus = try number(&w);
            _ = w.next();
            const dev = try number(&w);
            _ = w.next();
            try list.append(gpa, .{ .bus = bus, .dev = dev, .func = try number(&w) });
            continue;
        }
        if (list.items.len == 0) continue;
        const f = &list.items[list.items.len - 1];
        if (std.mem.indexOf(u8, line, ": PCI device ")) |i| {
            var v = words(line[i + ": PCI device ".len ..]);
            f.vendor = try hex(u16, &v);
            f.device = try hex(u16, &v);
        } else if (std.mem.eql(u8, word, "secondary")) {
            _ = w.next();
            f.secondary = try number(&w);
        } else if (std.mem.eql(u8, word, "subordinate")) {
            _ = w.next();
            f.subordinate = try number(&w);
        } else if (word.len == 4 and std.mem.startsWith(u8, word, "BAR") and word[3] != '6') {
            // BAR4: 64 bit prefetchable memory at 0xfd200000 [0xfd203fff]
            // BAR4: I/O at 0xd040 [0xd05f]
            var b: Bar = .{ .index = word[3] - '0', .io = false, .bits = 0, .prefetchable = std.mem.indexOf(u8, line, " prefetchable ") != null, .first = 0, .last = 0 };
            const kind = w.next() orelse return error.BadLine;
            if (std.mem.eql(u8, kind, "I/O")) b.io = true else b.bits = try std.fmt.parseInt(u8, kind, 10);
            if (std.mem.indexOf(u8, line, " at 0x")) |i| {
                var v = words(line[i + 4 ..]);
                b.first = try hex(u64, &v);
                b.last = try hex(u64, &v);
            } // else not mapped: 0 to 0, which no BAR of ours is
            try f.add(b);
        }
    }
    return list;
}

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 4) {
        std.debug.print("usage: pci-check <serial log> <monitor output> <functions at least>\n", .{});
        return 2;
    }
    var lists: [2]std.ArrayList(Function) = undefined;
    for (&lists, 0..) |*l, i| {
        const text = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1 + i], arena, .limited(16 << 20));
        l.* = try if (i == 0) parseTask(arena, text) else parseQemu(arena, text);
        std.mem.sort(Function, l.items, {}, Function.before);
    }
    const ours = lists[0].items;
    const qemu = lists[1].items;
    const least = try std.fmt.parseInt(usize, args[3], 10);

    var bad: usize = 0;
    var i: usize = 0;
    var j: usize = 0;
    while (i < ours.len or j < qemu.len) {
        if (j == qemu.len or (i < ours.len and ours[i].key() < qemu[j].key())) {
            std.debug.print("QEMU does not have:\n  {f}\n", .{ours[i]});
            i += 1;
        } else if (i == ours.len or qemu[j].key() < ours[i].key()) {
            std.debug.print("not listed:\n  {f}\n", .{qemu[j]});
            j += 1;
        } else {
            i += 1;
            j += 1;
            if (eql(ours[i - 1], qemu[j - 1])) continue;
            std.debug.print("listed:\n  {f}\nQEMU has:\n  {f}\n", .{ ours[i - 1], qemu[j - 1] });
        }
        bad += 1;
    }
    if (qemu.len < least) {
        std.debug.print("QEMU has {d} functions, not {d}\n", .{ qemu.len, least });
        bad += 1;
    }
    if (bad != 0) {
        std.debug.print("pci-check: FAIL, {d} differences\n", .{bad});
        return 1;
    }
    std.debug.print("pci-check: PASS, {d} functions\n", .{qemu.len});
    return 0;
}

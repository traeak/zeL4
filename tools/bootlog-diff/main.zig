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
//     knows Intel model numbers; zeL4 targets x86-64-v3), is dropped.
//
// Usage: bootlog-diff <end-marker> <reference.log> <zel4.log>

const std = @import("std");

const dropped_prefixes = [_][]const u8{
    "Kernel loaded to:",
    "Warning: Your kernel was not compiled for the current microarchitecture.",
};

const address_keys = [_][]const u8{ "start=", "end=", "p_start=", "p_end=", "from=", "to=" };

fn normalize(arena: std.mem.Allocator, line: []const u8) !?[]const u8 {
    for (dropped_prefixes) |p| if (std.mem.startsWith(u8, std.mem.trimStart(u8, line, " \t"), p)) return null;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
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

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 4) {
        std.debug.print("usage: bootlog-diff <end-marker> <reference.log> <zel4.log>\n", .{});
        return 2;
    }
    const cwd = std.Io.Dir.cwd();
    const ref_text = try cwd.readFileAlloc(init.io, args[2], arena, .limited(16 << 20));
    const zel_text = try cwd.readFileAlloc(init.io, args[3], arena, .limited(16 << 20));
    const ref = extract(arena, ref_text, args[1]) catch |err| {
        std.debug.print("bootlog-diff: reference log: {s}\n", .{@errorName(err)});
        return 1;
    };
    const zel = extract(arena, zel_text, args[1]) catch |err| {
        std.debug.print("bootlog-diff: zeL4 log: {s}\n", .{@errorName(err)});
        return 1;
    };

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

test "address values are normalised" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const n = (try normalize(a.allocator(), "  module #0: start=0x760000 end=0x8a4710 size=0x144710 name='x'")).?;
    try std.testing.expectEqualStrings("  module #0: start=* end=* size=0x144710 name='x'", n);
    try std.testing.expect(try normalize(a.allocator(), "Kernel loaded to: start=0x1") == null);
}

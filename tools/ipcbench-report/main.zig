// SPDX-License-Identifier: BSD-2-Clause
//
// Tabulate the IPC benchmark's output (user/ipcbench) from several runs:
// one row per kernel, one column per measurement, each the median of the
// batches' mean cost in TSC ticks with the minimum in parentheses.
//
// Usage: `ipcbench-report <label>=<log> ...`

const std = @import("std");

const ops = [_][]const u8{ "yield", "call0", "call4", "call10" };

/// The value of "key=" in a line, up to the next space.
fn field(line: []const u8, key: []const u8) ?[]const u8 {
    const at = std.mem.indexOf(u8, line, key) orelse return null;
    const rest = line[at + key.len ..];
    const end = std.mem.indexOfScalar(u8, rest, ' ') orelse rest.len;
    return std.mem.trimEnd(u8, rest[0..end], "\r");
}

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 2) {
        std.debug.print("usage: ipcbench-report <label>=<log> ...\n", .{});
        return 2;
    }
    const cwd = std.Io.Dir.cwd();
    var failed = false;
    std.debug.print("\nIPC benchmark: TSC ticks per operation, median (minimum) of the batches\n", .{});
    std.debug.print("{s: <28}", .{"kernel"});
    for (ops) |op| std.debug.print("{s: >18}", .{op});
    std.debug.print("\n", .{});
    for (args[1..]) |arg| {
        const eq = std.mem.indexOfScalar(u8, arg, '=') orelse {
            std.debug.print("ipcbench-report: no '=' in {s}\n", .{arg});
            return 2;
        };
        const text = try cwd.readFileAlloc(init.io, arg[eq + 1 ..], arena, .limited(16 << 20));
        std.debug.print("{s: <28}", .{arg[0..eq]});
        for (ops) |op| {
            const prefix = try std.fmt.allocPrint(arena, "IPCBENCH {s} ", .{op});
            var cell: []const u8 = "missing";
            var lines = std.mem.splitScalar(u8, text, '\n');
            while (lines.next()) |line| {
                const start = std.mem.indexOf(u8, line, prefix) orelse continue;
                const rest = line[start..];
                const med = field(rest, "median=") orelse continue;
                const min = field(rest, "min=") orelse continue;
                cell = try std.fmt.allocPrint(arena, "{s} ({s})", .{ med, min });
                break;
            }
            if (std.mem.eql(u8, cell, "missing")) failed = true;
            std.debug.print("{s: >18}", .{cell});
        }
        std.debug.print("\n", .{});
    }
    return if (failed) 1 else 0;
}

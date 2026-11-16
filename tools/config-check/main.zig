// SPDX-License-Identifier: BSD-2-Clause
//
// Check zeL4's kernel config against the reference C kernel's record of its
// own config (gen_config.json), so differential tests compare like with like.
//
// Usage: config-check <gen_config.json> KEY=VALUE...
// VALUE is `true`, `false` or a number. A key absent from the JSON counts as
// `false` (seL4 omits options that do not apply to the platform).

const std = @import("std");

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 2) {
        std.debug.print("usage: config-check <gen_config.json> KEY=VALUE...\n", .{});
        return 2;
    }
    const text = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .limited(4 << 20));
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});
    const obj = switch (parsed) {
        .object => |o| o,
        else => {
            std.debug.print("config-check: {s} is not a JSON object\n", .{args[1]});
            return 1;
        },
    };

    var failures: usize = 0;
    for (args[2..]) |pair| {
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse {
            std.debug.print("config-check: bad pair {s}\n", .{pair});
            return 2;
        };
        const key = pair[0..eq];
        const want = pair[eq + 1 ..];
        const have: []const u8 = if (obj.get(key)) |v| switch (v) {
            .bool => |x| if (x) "true" else "false",
            .string => |s| s,
            .integer => |n| try std.fmt.allocPrint(arena, "{d}", .{n}),
            else => "<unsupported>",
        } else "false";
        if (!std.mem.eql(u8, want, have)) {
            failures += 1;
            std.debug.print("config-check: CONFIG_{s}: zeL4 has {s}, reference has {s}\n", .{ key, want, have });
        }
    }
    if (failures != 0) return 1;
    std.debug.print("config-check: {d} options match the reference\n", .{args.len - 2});
    return 0;
}

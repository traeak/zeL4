// SPDX-License-Identifier: BSD-2-Clause
//
// A program that user/init starts (M21 step 5), which uses all there is: a sector's
// number is typed, and it reads that one from both disks. After the first number the
// driver of one disk crashes.

const std = @import("std");
const sel4 = @import("sel4");
const rt = @import("rt");
const disk = @import("disk");
const pattern = @import("pattern");
const typed = @import("typed.zig");
const slots = @import("slots.zig");
const breaking = @import("break.zig");
const Word = sel4.caps.Word;
const print = rt.print;

pub const rt_process = true;
pub const panic = rt.panic;

comptime {
    _ = rt;
}

const names = [_][]const u8{ "virtio", "nvme" };
const disks = [_]disk.Client{
    .{ .ep = .from(slots.disks), .data = disk.msgs.data },
    .{ .ep = .from(slots.disks + 1), .data = slots.second_data },
};

fn show(name: []const u8, d: disk.Client, number: u64) void {
    const one = d.buffer()[0..pattern.sector];
    @memset(one, 0);
    const a = d.ask(.read, number, 1, 0);
    print("{s}: {s}\n", .{ name, switch (a.status) {
        .ok => if (pattern.holds(one, number)) "what the image has" else "something else",
        .outside_disk => "behind its end",
        .io_error => "it can't be read",
        else => "no answer",
    } });
}

fn run() !void {
    print("Please type sectors' numbers. An empty line ends it:\n", .{});
    var n: usize = 0;
    while (true) {
        const l = try typed.oneLine();
        if (l.len == 0) break;
        const number = std.fmt.parseInt(u64, l.text(), 10) catch {
            print("that is no number\n", .{});
            continue;
        };
        print("sector {d}\n", .{number});
        for (names, disks) |name, d| show(name, d, number);
        n += 1;
        if (n != 1) continue;
        print("now the driver of the virtio disk crashes\n", .{});
        try breaking.crash(slots.threads + slots.thread_only);
        // The next one answers this.
        if (disks[0].ask(.size, 0, 0, 0).status != .ok) return error.NoDisk;
    }
    print("numbers: {d}\n", .{n});
}

/// The argument: how many keyboards' drivers there are.
pub fn main(arg: Word) void {
    typed.drivers = arg;
    rt.sayTo(rt.process.slot_parent);
    typed.finish(run());
}

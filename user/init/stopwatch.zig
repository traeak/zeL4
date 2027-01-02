// SPDX-License-Identifier: BSD-2-Clause
//
// The program of the USB stick's user/init (M21 step 5): each line that is typed is
// shown with the time, to be compared with a watch, and the keyboard's driver is
// replaced. What came of it is shown once more at the end, for a photo.

const sel4 = @import("sel4");
const rt = @import("rt");
const typed = @import("typed.zig");
const Word = sel4.caps.Word;
const print = rt.print;

pub const rt_process = true;
pub const panic = rt.panic;

comptime {
    _ = rt;
}

/// When the first line was ended, and the last one, and how many there were.
var first: u64 = 0;
var last: u64 = 0;
var lines: usize = 0;

fn seconds(us: u64) struct { u64, u64 } {
    return .{ us / 1_000_000, us / 1000 % 1000 };
}

/// False: it was empty.
fn one() !bool {
    const l = try typed.oneLine();
    if (l.len == 0) return false;
    last = try typed.time.now();
    if (lines == 0) first = last;
    lines += 1;
    const at = seconds(last);
    const since = seconds(last - first);
    print("it reads: {s}\n  at {d}.{d:0>3} s, and {d}.{d:0>3} s after the first line\n", .{ l.text(), at[0], at[1], since[0], since[1] });
    return true;
}

fn run() !void {
    print("Type a line, and start a watch as you press Enter. A minute later, type another.\nAs many as you like; an empty line goes on:\n", .{});
    while (try one()) {}
    const clocked = last;
    const counted = lines;
    try typed.replaceDriver(.crashes);
    print("Type a line:\n", .{});
    const after_crash = try one();
    try typed.replaceDriver(.hangs);
    print("Type a line:\n", .{});
    const after_hang = try one();
    const s = seconds(clocked -| first);
    print("\nlines: {d}, the last one {d}.{d:0>3} s after the first\n", .{ counted, s[0], s[1] });
    print("a line by another driver, after the first crashed: {s}; after the second hung: {s}\n", .{ yes(after_crash), yes(after_hang) });
    print("Take a photo now. Then press Enter:\n", .{});
    _ = try typed.oneLine();
    if (!after_crash or !after_hang) typed.bad += 1;
}

fn yes(x: bool) []const u8 {
    return if (x) "yes" else "no";
}

/// The argument: how many keyboards' drivers there are.
pub fn main(arg: Word) void {
    typed.drivers = arg;
    // Who types here has other things to do too.
    typed.patience = 1800_000_000;
    rt.sayTo(rt.process.slot_parent);
    typed.finish(run());
}

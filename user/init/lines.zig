// SPDX-License-Identifier: BSD-2-Clause
//
// A program that user/init starts (M21 steps 2 to 4): it has lines typed, shows each,
// and goes on with an empty one. Then a key is to be held, and the keyboard's driver
// crashes, and hangs.

const sel4 = @import("sel4");
const rt = @import("rt");
const typed = @import("typed.zig");
const slots = @import("slots.zig");
const Word = sel4.caps.Word;
const print = rt.print;

pub const rt_process = true;
pub const panic = rt.panic;

comptime {
    _ = rt;
}

/// A key that is held is told again, by its driver, which is to sleep in between. It has
/// a higher priority: if it does not, this one runs only when the driver waits for it to
/// take the next key, and so finds one there each time.
fn hold() !void {
    print("Now hold any letter, until it says to let go:\n", .{});
    var again: usize = 0;
    var slept = false;
    while (again < 10) {
        const k = try typed.next(typed.patience) orelse return error.Nobody;
        // Another key begins anew.
        again = if (k.change.what == .again) again + 1 else 0;
        const m = typed.keys.nbRecv();
        if (m.badge == 0 or m.badge == slots.badge_woken) {
            if (k.change.what == .again) slept = true;
        } else if (typed.keyIn(m)) |x| again = if (x.change.what == .again) again + 1 else 0;
    }
    print("it was told again ten times{s}\nlet go\n", .{if (slept) ", and its driver slept in between" else ""});
    if (!slept) typed.bad += 1;
    while (typed.down.any()) _ = try typed.next(typed.patience) orelse return error.Nobody;
}

fn run() !void {
    // Its own three, its parent twice, the keys, the time, and a thread for each driver.
    var has: usize = 0;
    for (1..256) |slot| has += @intFromBool(sel4.sys.seL4_DebugCapIdentify(slot) != 0);
    print("caps I have: {d}\nPlease type lines. Backspace works, and an empty one ends it:\n", .{has});
    // Nobody was asked to yet.
    if (try typed.next(50_000) == null) print("nothing typed so far\n", .{});
    var n: usize = 0;
    while (try oneLine()) n += 1;
    print("lines: {d}\n", .{n});
    try hold();
    try typed.replaceDriver(.crashes);
    if (!try oneLine()) return error.Nobody;
    try typed.replaceDriver(.hangs);
    if (!try oneLine()) return error.Nobody;
}

/// Have one typed. False: it was empty.
fn oneLine() !bool {
    const l = try typed.oneLine();
    if (l.len != 0) print("it reads: {s}\n", .{l.text()});
    return l.len != 0;
}

/// The argument: how many drivers there are.
pub fn main(arg: Word) void {
    typed.drivers = arg;
    rt.sayTo(rt.process.slot_parent);
    typed.finish(run());
}

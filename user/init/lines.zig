// SPDX-License-Identifier: BSD-2-Clause
//
// A program that user/init starts (M21 step 2): it has lines typed, shows each, and
// ends with an empty one. It has the keys, and a parent that prints what it says;
// where the keys come from it does not know.

const sel4 = @import("sel4");
const rt = @import("rt");
const line = @import("line");
const caps = sel4.caps;
const Word = caps.Word;
const print = rt.print;
const msgs = line.protocol;

pub const rt_process = true;
pub const panic = rt.panic;

comptime {
    _ = rt;
}

const keys: caps.Endpoint = .from(msgs.slot_keys);

var down: line.Down = .{};
/// Messages that were none.
var bad: u64 = 0;

/// The next character.
fn next() u8 {
    while (true) {
        const m = keys.recv();
        const driver = m.badge -% 1;
        const len = m.info.get_length();
        if (driver < msgs.most_drivers) switch (m.info.get_label()) {
            msgs.label_begin => if (len == 0) {
                // Another driver, in the place of one that had keys down or not.
                _ = down.release(driver);
                continue;
            },
            msgs.label_key => if (len == 1) if (msgs.Key.parse(caps.getMR(0))) |k| {
                if (down.take(driver, k)) if (k.change.char()) |c| return c;
                continue;
            },
            else => {},
        };
        bad += 1;
    }
}

pub fn main(_: Word) void {
    rt.sayTo(rt.process.slot_parent);
    // Its own four, its parent for faults, and the keys.
    var has: usize = 0;
    for (1..256) |slot| has += @intFromBool(sel4.sys.seL4_DebugCapIdentify(slot) != 0);
    print("caps I have: {d}\nPlease type lines. Backspace works, and an empty one ends it:\n", .{has});
    var l: line.Line = .{};
    var n: usize = 0;
    while (true) {
        l = .{};
        print("> ", .{});
        while (true) {
            const c = next();
            switch (l.add(c)) {
                .more => print("{c}", .{c}),
                // A screen can't go back.
                .fewer => print("\n> {s}", .{l.text()}),
                .ended => break print("\n", .{}),
                .nothing => {},
            }
        }
        if (l.len == 0) break;
        n += 1;
        print("it reads: {s}\n", .{l.text()});
    }
    print("lines: {d}\n", .{n});
    if (bad + down.odd != 0) print("messages that were none: {d}; keys that were down already, or not: {d}\n", .{ bad, down.odd });
    rt.exit(bad + down.odd);
}

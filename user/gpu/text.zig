// SPDX-License-Identifier: BSD-2-Clause
//
// A child of user/gpu (M15 step 3): a terminal, a client of the display's driver. It
// has two buffers, each for all of the screen. It draws in the one that is not shown
// and then asks for that one, so no frame is seen that is half drawn. All of it is
// drawn every time, so a driver that has gone is not noticed at all.

const sel4 = @import("sel4");
const rt = @import("rt");
const caps = sel4.caps;
const Word = caps.Word;
const msgs = @import("protocol.zig");
const lines = @import("lines.zig");
const Terminal = @import("terminal.zig").Terminal;

pub const rt_process = true;
pub const panic = rt.panic;

comptime {
    _ = rt;
}

const parent: caps.Endpoint = .from(rt.process.slot_parent);
const display: caps.Endpoint = .from(msgs.slot_display);

fn tell(label: Word, words: []const Word) void {
    for (words, 0..) |w, i| caps.setMR(i, w);
    _ = parent.call(caps.message(label, words.len, 0));
}

fn ask(op: msgs.Op, first: u64) Word {
    for ([_]Word{ first, 0, 0, 0 }, 0..) |w, i| caps.setMR(i, w);
    return display.call(caps.message(@backingInt(op), 4, 0)).get_label();
}

var terminal: Terminal = undefined;

pub fn main(_: Word) void {
    _ = ask(.size, 0);
    const width = caps.getMR(0);
    const height = caps.getMR(1);
    terminal = Terminal.init(width, height) catch |e| @panic(@errorName(e));
    const each = msgs.frameBytes(width, height);
    var frames: Word = 0;
    var failed: Word = 0;
    var buffer: [lines.longest]u8 = undefined;
    for (0..lines.count) |n| {
        terminal.write(lines.line(n, &buffer));
        terminal.write("\n");
        // Several lines a frame, and one more with the last.
        if (n % 6 != 0 and n + 1 != lines.count) continue;
        const which = frames % 2;
        const pixels = @as([*]volatile u32, @ptrFromInt(msgs.data + which * each))[0 .. width * height];
        terminal.draw(pixels, width);
        failed += @intFromBool(ask(.frame, which) != 0);
        frames += 1;
    }
    // One there isn't. Then both buffers have something else, which is not to be
    // seen: nobody was asked to show it.
    const third = ask(.frame, 2);
    const wraps = ask(.frame, 1 << 32);
    const all = @as([*]volatile u32, @ptrFromInt(msgs.data))[0 .. 2 * each / 4];
    for (all) |*p| p.* = 0x55_aa55;
    tell(msgs.label_text, &.{ frames, failed, third, wraps });
}

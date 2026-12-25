// SPDX-License-Identifier: BSD-2-Clause
//
// A child of user/gpu (M15 step 2): a process that draws, and asks the display's
// driver, another process (driver.zig), to show it. It has the driver's endpoint
// and its buffer, and nothing of the device itself. While it waits for an answer,
// its driver may go and another come: all it notices is that the screen is empty.

const sel4 = @import("sel4");
const rt = @import("rt");
const caps = sel4.caps;
const Word = caps.Word;
const msgs = @import("protocol.zig");
const picture = @import("picture.zig");

pub const rt_process = true;
pub const panic = rt.panic;

comptime {
    _ = rt;
    if (msgs.slot_display < rt.process.first_free) @compileError("the slot is taken");
}

const parent: caps.Endpoint = .from(rt.process.slot_parent);
const display: caps.Endpoint = .from(msgs.slot_display);
const pixels: [*]volatile u32 = @ptrFromInt(msgs.data);

fn tell(label: Word, words: []const Word) void {
    for (words, 0..) |w, i| caps.setMR(i, w);
    _ = parent.call(caps.message(label, words.len, 0));
}

fn ask(op: msgs.Op, x: u64, y: u64, width: u64, height: u64) Word {
    for ([_]Word{ x, y, width, height }, 0..) |w, i| caps.setMR(i, w);
    return display.call(caps.message(@backingInt(op), 4, 0)).get_label();
}

/// One without the height.
fn askShort(op: msgs.Op) Word {
    for (0..4) |i| caps.setMR(i, if (i < 2) 0 else 1);
    return display.call(caps.message(@backingInt(op), 3, 0)).get_label();
}

fn draw(comptime what: fn (usize, usize) picture.Pixel, width: usize, height: usize) void {
    for (0..height) |y| for (0..width) |x| {
        pixels[y * width + x] = @bitCast(what(x, y));
    };
}

pub fn main(_: Word) void {
    const asked = ask(.size, 0, 0, 0, 0);
    const width = caps.getMR(0);
    const height = caps.getMR(1);
    tell(msgs.label_size, &.{ asked, width, height, ask(.show, 0, 0, 1, 1) });

    // One picture on all of the screen, then another one in all of the buffer, of
    // which a rectangle is shown.
    const r = picture.changed(width, height);
    var again: Word = 0;
    const shown = while (true) : (again += 1) {
        draw(picture.first, width, height);
        const all = ask(.show, 0, 0, width, height);
        if (all != 0) break all;
        draw(picture.second, width, height);
        const some = ask(.show, r.x, r.y, r.width, r.height);
        if (some != @backingInt(msgs.Status.empty) or again == 3) break some;
    };
    tell(msgs.label_shown, &.{ shown, again });

    // The last pixel, as it is already. Nothing else of these is done: the other
    // picture would be seen.
    pixels[width * height - 1] = @bitCast(picture.first(width - 1, height - 1));
    const wraps = ~@as(u64, 0);
    tell(msgs.label_others, &.{
        ask(.show, width - 1, height - 1, 1, 1),
        ask(.show, 0, 0, 0, 1),
        ask(.show, 0, 0, 1, 0),
        ask(.show, 1, 0, width, 1),
        ask(.show, 0, 1, 1, height),
        ask(.show, wraps, 0, 2, 1),
        ask(.show, 0, wraps, 1, 2),
        ask(.show, 1 << 32, 0, 1, 1),
        ask(.show, 0, 0, 1, 1 << 32 | 1),
        ask(@fromBackingInt(0x4ff), 0, 0, 1, 1),
        askShort(.show),
    });
}

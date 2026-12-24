// SPDX-License-Identifier: BSD-2-Clause
//
// A child of user/net (M14 step 4): the driver of one network card, which
// exchanges frames with another process's (talk.zig). It has the card's
// registers but for the MSI-X table, its interrupt, and the memory of its rings
// and buffers. It has no caps of any memory, and can't let the card be a bus
// master.

const sel4 = @import("sel4");
const rt = @import("rt");
const e1000e = @import("e1000e");
const msgs = @import("protocol.zig");
const talk = @import("talk.zig");
const caps = sel4.caps;
const Word = caps.Word;

pub const rt_process = true;
pub const panic = rt.panic;

comptime {
    _ = rt;
    if (msgs.slot_interrupt < rt.process.first_free) @compileError("the slot is taken");
    if (talk.longest != e1000e.longest) @compileError("lengths differ");
    // The buffers the card has must be enough for all that can be under way.
    if (e1000e.ring_size - 1 < 2 * talk.window) @compileError("frames could be lost");
}

const parent: caps.Endpoint = .from(rt.process.slot_parent);
const interrupt: caps.Notification = .from(msgs.slot_interrupt);

fn call(label: Word, words: []const Word) void {
    for (words, 0..) |w, i| caps.setMR(i, w);
    _ = parent.call(caps.message(label, words.len, 0));
}

fn addressOf(x: u64) talk.Address {
    var a: talk.Address = undefined;
    for (&a, 0..) |*b, i| b.* = @truncate(x >> @intCast(8 * i));
    return a;
}

fn run() !void {
    const before = e1000e.isOn(msgs.registers);
    const us = try e1000e.reset(msgs.registers);
    call(msgs.label_quiet, &.{ us, @intFromBool(before), @intFromBool(e1000e.isOn(msgs.registers)) });
    call(msgs.label_ready, &.{});
    const address = caps.getMR(0);
    var t: talk.Talk = .{ .us = addressOf(us), .them = addressOf(caps.getMR(1)) };
    var card: e1000e.Card = try .init(msgs.registers, @ptrFromInt(msgs.memory), address);
    call(msgs.label_up, &.{});
    call(msgs.label_go, &.{});

    card.send(talk.stray(card.room().?[0..talk.longest], t.us));
    while (true) {
        card.why();
        var moved = card.reclaim() != 0;
        while (try card.received()) |f| {
            try t.heard(f);
            card.giveBack();
            moved = true;
        }
        while (card.room()) |b| {
            card.send(t.next(b[0..talk.longest]) orelse break);
            moved = true;
        }
        if (t.over() and card.tx.under_way == 0) break;
        // Whatever comes after the question why interrupts again.
        if (!moved) _ = interrupt.wait();
    }
    call(msgs.label_done, &.{ t.received, t.least, t.most, card.missed() });
}

pub fn main(_: Word) void {
    run() catch |e| @panic(@errorName(e));
}

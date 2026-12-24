// SPDX-License-Identifier: BSD-2-Clause
//
// A child of user/disk (M14 step 2): a process that reads and writes a disk by
// asking its driver, another process (driver.zig). It has the driver's endpoint
// and the data buffer, and nothing of the disk itself. While it waits for an
// answer, its driver may go and another come: it does not notice.

const sel4 = @import("sel4");
const rt = @import("rt");
const caps = sel4.caps;
const Word = caps.Word;
const msgs = @import("protocol.zig");
const pattern = @import("pattern.zig");

pub const rt_process = true;
pub const panic = rt.panic;

comptime {
    _ = rt;
    if (msgs.slot_disk < rt.process.first_free) @compileError("the slot is taken");
}

const parent: caps.Endpoint = .from(rt.process.slot_parent);
const disk: caps.Endpoint = .from(msgs.slot_disk);
const data: *volatile [msgs.data_len]u8 = @ptrFromInt(msgs.data);

fn tell(label: Word, words: []const Word) void {
    for (words, 0..) |w, i| caps.setMR(i, w);
    _ = parent.call(caps.message(label, words.len, 0));
}

fn ask(op: msgs.Op, first: u64, count: u64, offset: u64) Word {
    caps.setMR(0, first);
    caps.setMR(1, count);
    caps.setMR(2, offset);
    return disk.call(caps.message(@backingInt(op), 3, 0)).get_label();
}

/// How many of these sectors, which are at that offset in the buffer from the
/// one numbered `first` on, are what the image has, or with `other` added what
/// we wrote.
fn holding(from: u64, to: u64, first: u64, add: u64) Word {
    var n: Word = 0;
    for (from..to) |i| {
        const at = (i - first) * msgs.sector;
        n += @intFromBool(pattern.holds(data[at..][0..msgs.sector], i + add));
    }
    return n;
}

pub fn main(_: Word) void {
    const asked = ask(.size, 0, 0, 0);
    const size = caps.getMR(0);
    tell(msgs.label_size, &.{ asked, size });

    const first = msgs.read_first;
    const end = first + msgs.read_count;
    @memset(data, 0);
    const read = ask(.read, first, msgs.read_count, 0);
    tell(msgs.label_read, &.{ read, holding(first, end, first, 0) });

    // Some of these, from the middle of the buffer, and then all of them again.
    const from = msgs.write_first;
    const to = from + msgs.write_count;
    const offset = 3 * msgs.sector;
    for (data[offset..][0 .. msgs.write_count * msgs.sector], 0..) |*x, i| x.* = pattern.byteAt(from + msgs.other + i / msgs.sector, i % msgs.sector);
    const written = ask(.write, from, msgs.write_count, offset);
    @memset(data, 0);
    const again = ask(.read, first, msgs.read_count, 0);
    tell(msgs.label_written, &.{ written, again, holding(from, to, first, msgs.other), holding(first, from, first, 0) + holding(to, end, first, 0) });

    // The ends of the disk and of the buffer, and past them.
    const sectors = msgs.data_len / msgs.sector;
    tell(msgs.label_refused, &.{
        ask(.read, size - 1, 1, msgs.data_len - msgs.sector),
        ask(.read, size - 1, 2, 0),
        ask(.write, size, 1, 0),
        ask(.read, 0, 0, 0),
        ask(.read, 0, sectors, 1),
        ask(.read, 0, sectors + 1, 0),
        ask(.read, 0, 1 << 55, 0),
        ask(.write, 0, 1, ~@as(u64, 0)),
        ask(@fromBackingInt(0x3ff), 0, 1, 0),
    });
    tell(msgs.label_unreadable, &.{ ask(.read, pattern.unreadable, 1, 0), ask(.read, pattern.unreadable - 1, 1, 0) });
    tell(msgs.label_flushed, &.{ask(.flush, 0, 0, 0)});
}

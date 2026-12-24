// SPDX-License-Identifier: BSD-2-Clause
//
// A child of user/disk (M14 step 2): the driver of a virtio disk. It has the
// disk's registers but for the MSI-X table, its interrupt, the memory of its
// queue, and the buffer it shares with its client. It has no caps of any
// memory, and can't let the disk be a bus master.
//
// It does one request after the other. What the client says is checked, once,
// on the words the kernel copied.

const sel4 = @import("sel4");
const rt = @import("rt");
const virtio = @import("virtio");
const msgs = @import("protocol.zig");
const caps = sel4.caps;
const Word = caps.Word;

pub const rt_process = true;
pub const panic = rt.panic;

comptime {
    _ = rt;
    if (msgs.slot_interrupt < rt.process.first_free) @compileError("the slot is taken");
    if (msgs.sector != virtio.blk.sector) @compileError("sectors differ");
}

const parent: caps.Endpoint = .from(rt.process.slot_parent);
const service: caps.Endpoint = .from(msgs.slot_service);
const interrupt: caps.Notification = .from(msgs.slot_interrupt);

const Disk = virtio.blk.Disk(msgs.queue_size);

fn slice(at: usize, len: usize) []volatile u8 {
    return @as([*]volatile u8, @ptrFromInt(at))[0..len];
}

/// Sleep until the disk has done it.
fn finish(d: *Disk, token: u16) virtio.blk.Error!msgs.Status {
    // An interrupt is a hint, and one may be left from before.
    const a = while (true) {
        if (try d.take()) |a| break a;
        _ = interrupt.wait();
    };
    if (a.token != token) return error.Broken;
    return switch (a.status) {
        .ok => .ok,
        .unsupported => .unsupported,
        .io_error, .unknown => .io_error,
    };
}

/// Where in the buffer a request's data is, if it is in it.
fn place(count: u64, offset: u64) ?u64 {
    if (msgs.data_len / msgs.sector < count) return null;
    const len = count * msgs.sector;
    return if (msgs.data_len - len < offset) null else offset;
}

fn serve(d: *Disk, s: *const msgs.Start, op: msgs.Op, words: [3]Word, crash: bool) virtio.blk.Error!msgs.Status {
    const first, const count, const offset = words;
    const token = switch (op) {
        .size => return .ok,
        .read, .write => blk: {
            const at = s.data + (place(count, offset) orelse return .outside_buffer);
            if (crash) _ = try d.ask(.read, 0, msgs.sector, s.target);
            const n: u32 = @intCast(count);
            break :blk if (op == .read) d.read(first, n, at) else d.write(first, n, at);
        },
        .flush => d.flush(),
        _ => return .unsupported,
    } catch |e| return switch (e) {
        error.OutsideDisk => .outside_disk,
        error.Unsupported => .unsupported,
        else => e,
    };
    // As a bug would: nobody waits for the disk any more.
    if (crash) _ = @as(*volatile u32, @ptrFromInt(msgs.common + 4096)).*;
    return finish(d, token);
}

pub fn main(_: Word) void {
    _ = parent.call(caps.message(msgs.label_start, 0, 0));
    var s: msgs.Start = undefined;
    inline for (@typeInfo(msgs.Start).@"struct".field_names, 0..) |name, i| @field(s, name) = caps.getMR(i);

    const device: virtio.Device = .{
        .common = @ptrFromInt(msgs.common),
        .notify = slice(msgs.notify, s.notify_len),
        .notify_step = @intCast(s.notify_step),
    };
    const memory: []align(16) volatile u8 = @alignCast(slice(msgs.memory, virtio.blk.bytes(msgs.queue_size)));
    var d = Disk.init(device, slice(msgs.own, s.own_len), memory, s.memory, msgs.queue_size, 0) catch |e| @panic(@errorName(e));

    var requests: u64 = 0;
    var m = service.recv();
    while (true) {
        requests += 1;
        const words = [3]Word{ caps.getMR(0), caps.getMR(1), caps.getMR(2) };
        // The words that were not sent are not the client's.
        const op: msgs.Op = if (m.info.get_length() < 3) @fromBackingInt(@intCast(0)) else @fromBackingInt(@intCast(m.info.get_label()));
        const status = serve(&d, &s, op, words, requests == s.crash_at) catch |e| @panic(@errorName(e));
        caps.setMR(0, d.capacity);
        m = service.replyRecv(caps.message(@backingInt(status), 1, 0));
    }
}

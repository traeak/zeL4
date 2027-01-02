// SPDX-License-Identifier: BSD-2-Clause
//
// A child of user/disk (M14 step 2): the driver of a virtio disk. serve.zig
// says what it has.

const rt = @import("rt");
const virtio = @import("virtio");
const msgs = @import("protocol.zig");
const serve = @import("serve.zig");

pub const rt_process = true;
pub const panic = rt.panic;

comptime {
    _ = rt;
    if (msgs.sector != virtio.blk.sector) @compileError("sectors differ");
}

pub fn main(arg: usize) void {
    const s = serve.start(arg);
    const device: virtio.Device = .{
        .common = @ptrFromInt(msgs.common),
        .notify = serve.slice(msgs.notify, s.notify_len),
        .notify_step = @intCast(s.notify_step),
    };
    const memory: []align(16) volatile u8 = @alignCast(serve.slice(msgs.memory, virtio.blk.bytes(msgs.queue_size)));
    var d = virtio.blk.Disk(msgs.queue_size).init(device, serve.slice(msgs.own, s.own_len), memory, s.memory, msgs.queue_size, 0) catch |e| @panic(@errorName(e));
    serve.serveAll(&d, &s, msgs.common + 4096);
}

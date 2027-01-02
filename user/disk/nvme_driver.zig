// SPDX-License-Identifier: BSD-2-Clause
//
// A child of user/disk (M14 step 3): the driver of an NVMe disk. serve.zig
// says what it has.

const rt = @import("rt");
const nvme = @import("nvme");
const msgs = @import("protocol.zig");
const serve = @import("serve.zig");

pub const rt_process = true;
pub const panic = rt.panic;

comptime {
    _ = rt;
    if (msgs.sector != nvme.sector) @compileError("sectors differ");
}

pub fn main(arg: usize) void {
    const s = serve.start(arg);
    const memory: []align(4096) volatile u8 = @alignCast(serve.slice(msgs.memory, nvme.bytes));
    var d = nvme.Disk(msgs.queue_size).init(serve.slice(msgs.common, nvme.registers_len), memory, s.memory, msgs.queue_size, 0) catch |e| @panic(@errorName(e));
    serve.serveAll(&d, &s, msgs.common + nvme.registers_len);
}

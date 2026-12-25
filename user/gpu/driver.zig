// SPDX-License-Identifier: BSD-2-Clause
//
// A child of user/gpu (M15 step 2): the driver of a virtio GPU's first screen. It
// has the device's registers but for the MSI-X table, its interrupt, and the memory
// of its queue. It has no caps of any memory, and can't let the device be a bus
// master. It does one request after the other. What the client says is checked,
// once, on the words the kernel copied.

const sel4 = @import("sel4");
const rt = @import("rt");
const virtio = @import("virtio");
const msgs = @import("protocol.zig");
const caps = sel4.caps;
const Word = caps.Word;
const gpu = virtio.gpu;
const Gpu = gpu.Gpu(msgs.queue_size);

pub const rt_process = true;
pub const panic = rt.panic;

comptime {
    _ = rt;
    if (msgs.slot_interrupt < rt.process.first_free) @compileError("the slot is taken");
    if (msgs.bytes(1, 1) != gpu.pixel_bytes) @compileError("pixels differ");
}

const parent: caps.Endpoint = .from(rt.process.slot_parent);
const service: caps.Endpoint = .from(msgs.slot_service);
const interrupt: caps.Notification = .from(msgs.slot_interrupt);

fn slice(at: usize, len: usize) []volatile u8 {
    return @as([*]volatile u8, @ptrFromInt(at))[0..len];
}

const Display = struct {
    gpu: Gpu,
    width: u32,
    height: u32,
    /// How many buffers the client has: resource n + 1 has buffer n.
    frames: u32,
    /// The one the screen shows, if it shows any.
    on: ?u32 = null,

    fn init(s: *const msgs.Start) !Display {
        const device: virtio.Device = .{
            .common = @ptrFromInt(msgs.common),
            .notify = slice(msgs.notify, s.notify_len),
            .notify_step = @intCast(s.notify_step),
        };
        const memory: []align(16) volatile u8 = @alignCast(slice(msgs.memory, gpu.bytes(msgs.queue_size)));
        var g: Gpu = try .init(device, memory, s.memory, msgs.queue_size, 0);
        if (try finish(&g, try g.ask(.screens)) != .ok) return error.NoScreens;
        const all = g.screen(0) orelse return error.NoScreen;
        const len = msgs.bytes(all.width, all.height);
        const step = msgs.frameBytes(all.width, all.height);
        if (s.data_len < len) return error.TooLarge;
        var d: Display = .{ .gpu = g, .width = all.width, .height = all.height, .frames = if (s.data_len < step + len) 1 else 2 };
        for (0..d.frames) |n| {
            const resource: u32 = @intCast(n + 1);
            try d.must(.{ .create = .{ .resource = resource, .width = d.width, .height = d.height } });
            try d.must(.{ .attach = .{ .resource = resource, .address = s.data + n * step, .len = @intCast(len) } });
        }
        return d;
    }

    /// Sleep until the device has done it.
    fn finish(g: *Gpu, token: u16) !gpu.Status {
        // An interrupt is a hint, and one may be left from before.
        const a = while (true) {
            if (try g.take()) |a| break a;
            _ = interrupt.wait();
        };
        return if (a.token == token) a.status else error.Broken;
    }

    fn must(d: *Display, c: gpu.Command) !void {
        if (try finish(&d.gpu, try d.gpu.ask(c)) != .ok) return error.Refused;
    }

    /// The rectangle these words are, if all of it is on the screen.
    fn part(d: *const Display, words: [4]Word) ?gpu.Rectangle {
        const x, const y, const width, const height = words;
        if (width == 0 or height == 0) return null;
        if (d.width < width or d.width - width < x) return null;
        if (d.height < height or d.height - height < y) return null;
        return .{ .x = @intCast(x), .y = @intCast(y), .width = @intCast(width), .height = @intCast(height) };
    }

    fn show(d: *Display, words: [4]Word, crash: bool) !msgs.Status {
        const r = d.part(words) orelse return .outside;
        const whole = r.width == d.width and r.height == d.height;
        if (d.on == null and !whole) return .empty;
        return d.put(d.on orelse 0, r, crash);
    }

    fn frame(d: *Display, n: Word, crash: bool) !msgs.Status {
        if (d.frames <= n) return .outside;
        return d.put(@intCast(n), .{ .width = d.width, .height = d.height }, crash);
    }

    /// Have the screen show that buffer, with this part of it as it is now.
    fn put(d: *Display, n: u32, r: gpu.Rectangle, crash: bool) !msgs.Status {
        const resource = n + 1;
        const offset = msgs.bytes(d.width, r.y) + msgs.bytes(r.x, 1);
        const copy = try d.gpu.ask(.{ .copy = .{ .resource = resource, .part = r, .offset = offset } });
        // As a bug would: behind the registers there is nothing.
        if (crash) _ = @as(*volatile u32, @ptrFromInt(msgs.common + 4096)).*;
        if (try finish(&d.gpu, copy) != .ok) return .failed;
        if (d.on != n) {
            // Only now, with all of it there.
            try d.must(.{ .show = .{ .screen = 0, .resource = resource, .part = r } });
            d.on = n;
        }
        return if (try finish(&d.gpu, try d.gpu.ask(.{ .flush = .{ .resource = resource, .part = r } })) == .ok) .ok else .failed;
    }
};

fn serve(s: *const msgs.Start) !noreturn {
    var d: Display = try .init(s);
    var requests: u64 = 0;
    var m = service.recv();
    while (true) {
        requests += 1;
        const words = [4]Word{ caps.getMR(0), caps.getMR(1), caps.getMR(2), caps.getMR(3) };
        // The words that were not sent are not the client's.
        const op: msgs.Op = if (m.info.get_length() < 4) @fromBackingInt(@intCast(0)) else @fromBackingInt(@intCast(m.info.get_label()));
        const status: msgs.Status = switch (op) {
            .size => .ok,
            .show => try d.show(words, requests == s.crash_at),
            .frame => try d.frame(words[0], requests == s.crash_at),
            _ => .unsupported,
        };
        caps.setMR(0, d.width);
        caps.setMR(1, d.height);
        m = service.replyRecv(caps.message(@backingInt(status), 2, 0));
    }
}

pub fn main(_: usize) void {
    // What the parent has to say, once the device was given to us.
    _ = parent.call(caps.message(msgs.label_start, 0, 0));
    var s: msgs.Start = undefined;
    inline for (@typeInfo(msgs.Start).@"struct".field_names, 0..) |name, i| @field(s, name) = caps.getMR(i);
    serve(&s) catch |e| @panic(@errorName(e));
}

// SPDX-License-Identifier: BSD-2-Clause
//
// M17: what a program draws on, in the place of a window: the first screen of a
// virtio-gpu whose host passes Vulkan commands on. The program finds the device and maps
// its memory; the backend of the graphics library (vulkan.zig here) is given a pointer to
// this as the window's handle, and all it asks of the host goes through here.
//
// A picture gets to the screen by way of this program: the GPU copies it to memory that
// both see (`pixels`), and `show` copies that to the device. The device could show that
// memory itself, but not with every host's GPU, and does not say so (user/vulkan).
//
// Single-threaded. An answer is waited for by asking the device again and again.

const std = @import("std");
const virtio = @import("virtio");
const venus = @import("venus");
const dma = @import("dma");
pub const picture = @import("picture.zig");
const gpu = virtio.gpu;

pub const width = picture.width;
pub const height = picture.height;
pub const Pixels = [width * height]u32;
pub const pixels_len = 4 * width * height;

pub const queue_size = 16;
/// With room for the commands that have a program for the GPU in them.
pub const Gpu = gpu.GpuFor(queue_size, 1024);

/// The device's numbers for what is made here.
const context = 1;
const answers_resource = 1;
const pixels_resource = 2;
const screen_resource = 3;

/// In the memory for answers, in words.
const answers_at = 0x1000 / 4;
const answers_room = 512;
pub const answers_len = 0x1_0000;
/// All that is needed of the device's memory in the BAR.
pub const shared_len = answers_len + pixels_len;

pub const Error = gpu.Error || venus.WriteError || venus.ReadError || error{
    /// The device says nothing.
    NoAnswer,
    /// It says no.
    NotOk,
    /// The host's memory has to be mapped in another way.
    OtherCaching,
};

pub const Window = struct {
    g: *Gpu,
    /// Of the time stamp counter.
    ticks_per_second: u64,
    /// The device's memory in the BAR, mapped cached: for answers, and behind that for a
    /// picture that is ready. They are there from `begin` and from `seePixels` on.
    answers: *volatile [answers_len / 4]u32,
    pixels: *volatile Pixels,
    /// Memory of ours that the device copies a picture from, of pixels_len bytes.
    memory: dma.Buffer,
    /// How often a picture was shown.
    shown: u32 = 0,
    fences: u64 = 0,

    /// Ask the device for one thing, with nothing else under way.
    fn status(w: *Window, c: gpu.Command) Error!gpu.Status {
        const token = try w.g.ask(c);
        const since: Since = .now(w);
        while (!since.tooLong()) {
            if (try w.g.take()) |a| return if (a.token == token) a.status else error.NoAnswer;
            asm volatile ("pause");
        }
        return error.NoAnswer;
    }

    fn do(w: *Window, c: gpu.Command) Error!void {
        if (try w.status(c) != .ok) return error.NotOk;
    }

    /// Start to talk to the host's Vulkan. One at a time.
    pub fn begin(w: *Window) Error!void {
        try w.do(.{ .begin = .{ .context = context, .kind = venus.kind } });
        errdefer w.do(.{ .end = .{ .context = context } }) catch {};
        try w.do(.{ .allocate = .{ .context = context, .resource = answers_resource, .len = answers_len } });
        errdefer w.do(.{ .destroy = .{ .resource = answers_resource } }) catch {};
        try w.do(.{ .use = .{ .context = context, .resource = answers_resource } });
        try w.do(.{ .map = .{ .resource = answers_resource, .offset = 0 } });
        if (w.g.caching != .cached) return error.OtherCaching;
    }

    /// All that the host's Vulkan still has is gone with this.
    pub fn end(w: *Window) Error!void {
        try w.do(.{ .unmap = .{ .resource = answers_resource } });
        try w.do(.{ .destroy = .{ .resource = answers_resource } });
        try w.do(.{ .end = .{ .context = context } });
    }

    /// For commands with an answer.
    pub fn writer(room: []u32) Error!venus.Writer {
        var w: venus.Writer = .{ .buffer = room };
        try w.answersAt(answers_resource, 4 * answers_at, 4 * answers_room);
        return w;
    }

    /// Have the host do these commands, and fetch the answer, which has this many words.
    pub fn ask(w: *Window, commands: *const venus.Writer, answer: []u32) Error!void {
        const place = w.answers[answers_at..][0..answers_room];
        // Not an answer there could be, in the case that none comes.
        for (place[0..answer.len]) |*word| word.* = 0xffff_ffff;
        w.fences += 1;
        try w.do(.{ .submit = .{ .context = context, .words = commands.words(), .fence = w.fences } });
        for (answer, place[0..answer.len]) |*to, *from| to.* = from.*;
    }

    /// Have the memory of this object of Vulkan's be `pixels`.
    pub fn seePixels(w: *Window, object: u64) Error!void {
        try w.do(.{ .allocate = .{ .context = context, .resource = pixels_resource, .len = pixels_len, .object = object } });
        errdefer w.do(.{ .destroy = .{ .resource = pixels_resource } }) catch {};
        try w.do(.{ .map = .{ .resource = pixels_resource, .offset = answers_len } });
        if (w.g.caching != .cached) return error.OtherCaching;
    }

    pub fn losePixels(w: *Window) Error!void {
        try w.do(.{ .unmap = .{ .resource = pixels_resource } });
        try w.do(.{ .destroy = .{ .resource = pixels_resource } });
    }

    /// The picture that the screen was given last.
    pub fn given(w: *const Window) *volatile Pixels {
        return @ptrCast(@alignCast(w.memory.cpu.ptr));
    }

    /// Have the screen show what is in `pixels` now.
    pub fn show(w: *Window) Error!void {
        const whole: gpu.Rectangle = .{ .width = width, .height = height };
        for (w.given(), w.pixels) |*to, *from| to.* = from.*;
        if (w.shown == 0) {
            try w.do(.{ .create = .{ .resource = screen_resource, .width = width, .height = height } });
            try w.do(.{ .attach = .{ .resource = screen_resource, .address = w.memory.device, .len = pixels_len } });
        }
        try w.do(.{ .copy = .{ .resource = screen_resource, .part = whole, .offset = 0 } });
        if (w.shown == 0) try w.do(.{ .show = .{ .screen = 0, .resource = screen_resource, .part = whole } });
        try w.do(.{ .flush = .{ .resource = screen_resource, .part = whole } });
        w.shown += 1;
    }
};

/// How long something may take: ten seconds.
pub const Since = struct {
    start: u64,
    most: u64,

    pub fn now(w: *const Window) Since {
        return .{ .start = rdtsc(), .most = 10 * w.ticks_per_second };
    }

    pub fn tooLong(s: Since) bool {
        return s.most < rdtsc() - s.start;
    }
};

fn rdtsc() u64 {
    var hi: u32 = undefined;
    const lo = asm volatile ("rdtsc"
        : [lo] "={eax}" (-> u32),
          [hi] "={edx}" (hi),
    );
    return @as(u64, hi) << 32 | lo;
}

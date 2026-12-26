// SPDX-License-Identifier: BSD-2-Clause AND MIT
//
// M17: a backend for zig-nographicsapi on zeL4 and seL4, in the place of its own
// vulkan.zig: Vulkan on the host's GPU, by way of a virtio-gpu (window.zig, user/venus).
// The library is not part of this repository; the build puts its NoGraphicsAPI.zig beside
// this file (test-nographicsapi).
//
// It has the functions that the library's triangle example calls, and a few that go with
// them. Those it does not have don't compile where they are used. Of those it has, what
// can't be done is error.Unsupported where the API has errors, and a panic where it has
// none: nothing is left out silently. So far: no memory, textures or data for programs, no
// depth, no blending, one colour target, one queue, no window of another size.
//
// `DeviceDesc.window` is a *Window. There is one device at a time. Handles come from
// tables here, as there is no allocator; a full one is error.OutOfMemory.
//
// `submitAndPresent` waits until the GPU has drawn the picture, and then has it shown.
// (Without interrupts and threads nobody else could show it later.) So a frame that was
// presented is always complete.
//
// `setErrorCallback` and `report` are taken from the library's own vulkan.zig, which has
// this licence (MIT):
//
// Copyright (c) 2026 Sebastian Aaltonen
// Copyright (c) 2026 Brian Olsen
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in all
// copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
// SOFTWARE.

const std = @import("std");
const assert = std.debug.assert;
const api = @import("NoGraphicsAPI.zig");
const venus = @import("venus");
const window = @import("window");
const Window = window.Window;
const N = venus.number;

const Error = api.Error;

const max_images = 8;
const max_lists = 4;
const max_points = 8;
/// The words of one command buffer.
const list_words = 512;
/// The kinds of queues a GPU can have here, and how many GPUs a host.
const max_families = 16;
const max_gpus = 8;

var error_callback: ?api.ErrorCallback = null;

pub fn setErrorCallback(callback: ?api.ErrorCallback) void {
    error_callback = callback;
}

fn report(is_fatal: bool, comptime format: []const u8, args: anytype) void {
    const callback = error_callback orelse return;
    var buffer: [256]u8 = undefined;
    callback(std.mem.printSentinel(&buffer, format, args, 0) catch "graphics error message too long", is_fatal);
}

fn unsupported(what: []const u8) Error {
    report(false, "not supported on this system: {s}", .{what});
    return error.Unsupported;
}

fn failed(what: []const u8, e: window.Error) Error {
    report(false, "{s}: {s}", .{ what, @errorName(e) });
    return switch (e) {
        error.NoAnswer => error.DeviceLost,
        error.NoRoom, error.TooLong => error.OutOfMemory,
        else => error.DriverError,
    };
}

fn fatal(what: []const u8, reason: []const u8) noreturn {
    report(true, "{s}: {s}", .{ what, reason });
    @panic("the graphics library can't go on");
}

/// For functions without an error.
fn must(what: []const u8, result: window.Error!void) void {
    result catch |e| fatal(what, @errorName(e));
}

/// Room for so many objects.
fn Table(comptime T: type, comptime most: usize) type {
    return struct {
        items: [most]T = undefined,
        used: [most]bool = @splat(false),

        fn add(t: *@This(), value: T) Error!*T {
            for (&t.items, &t.used) |*item, *used| {
                if (used.*) continue;
                used.* = true;
                item.* = value;
                return item;
            }
            return error.OutOfMemory;
        }

        fn remove(t: *@This(), item: *T) void {
            const i = item - &t.items[0];
            assert(t.used[i]);
            t.used[i] = false;
        }
    };
}

pub const TimelineSemaphore = struct {
    device: *Device,
    id: u64,
};

pub const CommandBuffer = struct {
    device: *Device,
    id: u64,
    /// What goes to the host at the end, commands without answers for the most part.
    words: [list_words]u32 = undefined,
    len: usize = 0,
    /// The picture that was acquired with it.
    image: ?u32 = null,

    /// Add to it.
    fn writer(commands: *CommandBuffer) venus.Writer {
        return .{ .buffer = &commands.words, .len = commands.len };
    }
};

pub const CommandPool = struct {
    device: *Device,
    id: u64,
    lists: [max_lists]CommandBuffer = undefined,
    /// How many there are, and how many of these are in use since the last reset.
    made: usize = 0,
    used: usize = 0,
};

pub const RenderView = struct {
    id: u64 = 0,
    size: venus.Size = .{ .width = 0, .height = 0 },
};

pub const Pso = struct {
    device: *Device,
    id: u64,
};

const Image = struct {
    id: u64,
    memory: u64,
    view: RenderView,
};

pub const Device = struct {
    window: *Window,
    caps: api.DeviceCaps = .{},
    name: [256]u8 = @splat(0),
    /// The numbers of Vulkan's objects are never used twice.
    last_id: u64 = 0,
    gpu: u64 = 0,
    family: u32 = 0,
    id: u64 = 0,
    queue: u64 = 0,
    layout: u64 = 0,
    /// Set by each submission to its number, so that it is known when the GPU is done.
    /// (Vulkan's own way to wait for that would hold up the renderer.)
    done: TimelineSemaphore = undefined,
    submitted: u64 = 0,
    format: api.Format = .undefined,
    /// The pictures that are drawn into, and the buffer whose memory is the window's
    /// `pixels`, where each goes in its turn.
    images: [max_images]Image = undefined,
    image_count: u32 = 0,
    next_image: u32 = 0,
    acquired: bool = false,
    buffer: u64 = 0,
    buffer_memory: u64 = 0,
    semaphores: Table(TimelineSemaphore, 16) = .{},
    pools: Table(CommandPool, 8) = .{},
    psos: Table(Pso, 32) = .{},

    fn newId(device: *Device) u64 {
        device.last_id += 1;
        return device.last_id;
    }

    /// Ask for an object with this number.
    fn make(device: *Device, w: *const venus.Writer, command: u32, id: u64) window.Error!void {
        var answer: [venus.made_words]u32 = undefined;
        try device.window.ask(w, &answer);
        try venus.made(&answer, command, id);
    }

    /// Ask for something that gives nothing back.
    fn do(device: *Device, w: *const venus.Writer, command: u32) window.Error!void {
        var answer: [venus.done_words]u32 = undefined;
        try device.window.ask(w, &answer);
        try venus.done(&answer, command);
    }

    fn giveBack(device: *Device, what: venus.Thing, id: u64) void {
        must("giving back", device.tryGiveBack(what, id));
    }

    fn tryGiveBack(device: *Device, what: venus.Thing, id: u64) window.Error!void {
        var w = try Window.writer(&scratch);
        try w.giveBack(device.id, what, id);
        var answer: [venus.gone_words]u32 = undefined;
        try device.window.ask(&w, &answer);
        try venus.gone(&answer, what);
    }
};

var the_device: Device = undefined;
var the_device_is_used = false;
/// For one command, other than those in command buffers.
var scratch: [window.Gpu.max_submission]u32 = undefined;

// Device.

pub fn createDevice(desc: api.DeviceDesc) Error!*Device {
    assert(desc.desired_queue_count != 0);
    assert(desc.desired_swapchain_image_count != 0 and desc.desired_swapchain_image_count <= max_images);
    const handle = desc.window orelse return unsupported("a device without a window");
    if (desc.desired_compute_queue_count != 0 or desc.desired_copy_queue_count != 0) return unsupported("queues of another kind");
    if (desc.swapchain_color_space != .srgb) return unsupported("another colour space");
    const format: api.Format = if (desc.swapchain_format == .undefined) .bgra8_srgb else desc.swapchain_format;
    _ = try toVenus(format);
    if (the_device_is_used) return unsupported("a second device");
    the_device_is_used = true;
    errdefer the_device_is_used = false;

    const device = &the_device;
    device.* = .{ .window = @ptrCast(@alignCast(handle)), .format = format, .image_count = desc.desired_swapchain_image_count };
    device.window.begin() catch |e| return failed("the host's renderer", e);
    // With what was made until then.
    errdefer device.window.end() catch {};
    open(device) catch |e| return failed("opening the GPU", e);
    if (device.id == 0) return unsupported("any of the GPUs there are");
    makePictures(device) catch |e| return failed("pictures for the window", e);
    return device;
}

fn toVenus(format: api.Format) Error!venus.Format {
    return switch (format) {
        .bgra8_srgb => .srgb,
        .bgra8_unorm => .linear,
        else => unsupported("this format"),
    };
}

/// Choose a GPU and open it. If none will do, the device has no number after it.
fn open(device: *Device) window.Error!void {
    const instance = device.newId();
    var w = try Window.writer(&scratch);
    try w.newInstance(instance);
    try device.make(&w, N.create_instance, instance);

    var ids: [max_gpus]u64 = undefined;
    for (&ids) |*id| id.* = device.newId();
    w = try Window.writer(&scratch);
    try w.devices(instance, &ids);
    var listed: [venus.Devices.answerWords(max_gpus)]u32 = undefined;
    try device.window.ask(&w, &listed);
    // The first that is a card of its own, or else the first.
    var chosen: ?venus.Properties = null;
    for (ids[0..try venus.Devices.read(&listed, &ids)]) |id| {
        w = try Window.writer(&scratch);
        try w.properties(id);
        var answer: [venus.Properties.answer_words]u32 = undefined;
        try device.window.ask(&w, &answer);
        const p = try venus.Properties.read(&answer);
        if (p.version.major != 1 or p.version.minor < 3) continue;
        if (chosen != null and p.kind != .discrete) continue;
        chosen = p;
        device.gpu = id;
        if (p.kind == .discrete) break;
    }
    const p = chosen orelse return;

    w = try Window.writer(&scratch);
    try w.queues(device.gpu, max_families);
    var kinds: [venus.Queues.answerWords(max_families)]u32 = undefined;
    try device.window.ask(&w, &kinds);
    device.family = try venus.Queues.read(&kinds, max_families) orelse return;

    const id = device.newId();
    w = try Window.writer(&scratch);
    try w.newDevice(device.gpu, device.family, id);
    try device.make(&w, N.create_device, id);
    device.id = id;
    device.queue = device.newId();
    w = try Window.writer(&scratch);
    try w.getQueue(device.id, device.family, device.queue);
    var got: [venus.queue_words]u32 = undefined;
    try device.window.ask(&w, &got);
    try venus.gotQueue(&got, device.queue);

    @memcpy(device.name[0..p.name_len], p.name());
    device.caps = .{ .device_name = device.name[0 .. device.name.len - 1 :0], .queue_count = 1, .general_queue_count = 1 };

    device.done = try newTimeline(device, 0);
    // With room for the address that a program is given; nothing is given yet.
    const layout = device.newId();
    w = try Window.writer(&scratch);
    try w.newLayout(device.id, .pictures, 8, layout);
    try device.make(&w, N.create_pipeline_layout, layout);
    device.layout = layout;
}

/// Memory for what has these requirements.
fn newMemory(device: *Device, w: *const venus.Writer, command: u32, where: venus.Memories.Where) window.Error!u64 {
    var needs: [venus.Requirements.answer_words]u32 = undefined;
    try device.window.ask(w, &needs);
    const r = try venus.Requirements.read(&needs, command);
    var x = try Window.writer(&scratch);
    try x.memories(device.gpu);
    var memories: [venus.Memories.answer_words]u32 = undefined;
    try device.window.ask(&x, &memories);
    const kind = try venus.Memories.read(&memories, r.kinds, where) orelse return error.Missing;
    const id = device.newId();
    x = try Window.writer(&scratch);
    try x.newMemory(device.id, r.len, kind, id);
    try device.make(&x, N.allocate_memory, id);
    return id;
}

fn makePictures(device: *Device) window.Error!void {
    const size: venus.Size = .{ .width = window.width, .height = window.height };
    const format: venus.Format = if (device.format == .bgra8_srgb) .srgb else .linear;
    for (device.images[0..device.image_count]) |*image| {
        const id = device.newId();
        var w = try Window.writer(&scratch);
        try w.newImage(device.id, size, format, id);
        try device.make(&w, N.create_image, id);
        w = try Window.writer(&scratch);
        try w.imageRequirements(device.id, id);
        const memory = try newMemory(device, &w, N.get_image_memory_requirements, .gpu);
        w = try Window.writer(&scratch);
        try w.bindImage(device.id, id, memory);
        try device.do(&w, N.bind_image_memory);
        const view = device.newId();
        w = try Window.writer(&scratch);
        try w.newView(device.id, id, format, view);
        try device.make(&w, N.create_image_view, view);
        image.* = .{ .id = id, .memory = memory, .view = .{ .id = view, .size = size } };
    }

    device.buffer = device.newId();
    var w = try Window.writer(&scratch);
    try w.newBuffer(device.id, window.pixels_len, device.buffer);
    try device.make(&w, N.create_buffer, device.buffer);
    w = try Window.writer(&scratch);
    try w.requirements(device.id, device.buffer);
    device.buffer_memory = try newMemory(device, &w, N.get_buffer_memory_requirements, .both);
    w = try Window.writer(&scratch);
    try w.bind(device.id, device.buffer, device.buffer_memory);
    try device.do(&w, N.bind_buffer_memory);
    try device.window.seePixels(device.buffer_memory);
}

pub fn destroyDevice(device: *Device) void {
    must("the window's pictures", device.window.losePixels());
    device.giveBack(.buffer, device.buffer);
    device.giveBack(.memory, device.buffer_memory);
    for (device.images[0..device.image_count]) |*image| {
        device.giveBack(.view, image.view.id);
        device.giveBack(.image, image.id);
        device.giveBack(.memory, image.memory);
    }
    device.giveBack(.layout, device.layout);
    device.giveBack(.semaphore, device.done.id);
    must("closing the GPU", close(device));
    // With the instance.
    must("the host's renderer", device.window.end());
    the_device_is_used = false;
}

fn close(device: *Device) window.Error!void {
    var w = try Window.writer(&scratch);
    try w.closeDevice(device.id);
    var answer: [venus.gone_words]u32 = undefined;
    try device.window.ask(&w, &answer);
    try venus.gone(&answer, null);
}

/// Its name and its queues; the rest of it is not filled in.
pub fn getDeviceCaps(device: *const Device) *const api.DeviceCaps {
    return &device.caps;
}

pub fn getDrawableExtent(device: *Device) api.Uint32x2 {
    assert(!device.acquired);
    return .{ .x = window.width, .y = window.height };
}

// Synchronization.

fn newTimeline(device: *Device, value: u64) window.Error!TimelineSemaphore {
    const id = device.newId();
    var w = try Window.writer(&scratch);
    try w.newTimeline(device.id, value, id);
    try device.make(&w, N.create_semaphore, id);
    return .{ .device = device, .id = id };
}

pub fn createTimelineSemaphore(device: *Device, initial_value: u64) Error!*TimelineSemaphore {
    const semaphore = try device.semaphores.add(undefined);
    errdefer device.semaphores.remove(semaphore);
    semaphore.* = newTimeline(device, initial_value) catch |e| return failed("a semaphore", e);
    return semaphore;
}

pub fn destroyTimelineSemaphore(semaphore: *TimelineSemaphore) void {
    semaphore.device.giveBack(.semaphore, semaphore.id);
    semaphore.device.semaphores.remove(semaphore);
}

fn valueOf(semaphore: *const TimelineSemaphore) window.Error!u64 {
    var w = try Window.writer(&scratch);
    try w.timeline(semaphore.device.id, semaphore.id);
    var answer: [venus.timeline_words]u32 = undefined;
    try semaphore.device.window.ask(&w, &answer);
    return venus.timelineAt(&answer);
}

pub fn timelineCompletedValue(semaphore: *const TimelineSemaphore) u64 {
    return valueOf(semaphore) catch |e| fatal("a semaphore's value", @errorName(e));
}

/// Asks until it is reached. After ten seconds the GPU is taken for lost.
pub fn waitTimeline(point: api.TimelinePoint) void {
    const since: window.Since = .now(point.semaphore.device.window);
    while (timelineCompletedValue(point.semaphore) < point.value) {
        if (since.tooLong()) fatal("waiting for the GPU", "it does not get done");
    }
}

pub fn waitIdle(device: *Device) void {
    waitTimeline(.{ .semaphore = &device.done, .value = device.submitted });
}

// Presentation.

/// The pictures are used in turn. None is in use any more: `submitAndPresent` has waited.
/// What was in it before is lost.
pub fn acquire(commands: *CommandBuffer) ?api.SwapchainFrame {
    const device = commands.device;
    assert(!device.acquired and commands.image == null);
    const n = device.next_image;
    device.next_image = (n + 1) % device.image_count;
    device.acquired = true;
    commands.image = n;
    const image = &device.images[n];
    var w = commands.writer();
    must("a command", w.toDraw(commands.id, image.id));
    commands.len = w.len;
    return .{ .render_view = &image.view, .extent = .{ .x = image.view.size.width, .y = image.view.size.height } };
}

pub fn submitAndPresent(device: *Device, desc: api.SubmitDesc) void {
    assert(device.acquired);
    const presented = for (desc.commands) |commands| {
        if (commands.image != null) break commands;
    } else unreachable;
    submitCommands(device, desc);
    waitIdle(device);
    must("the screen", device.window.show());
    presented.image = null;
    device.acquired = false;
}

// Pipelines.

pub fn createGraphicsPso(device: *Device, desc: api.GraphicsPsoDesc) Error!*Pso {
    if (desc.fragment.code.len == 0 or desc.color_targets.len != 1) return unsupported("other than one colour target");
    if (desc.depth_format != .undefined or desc.stencil_format != .undefined) return unsupported("depth and stencil");
    const target = &desc.color_targets[0];
    if (target.blend.enabled or target.write_mask != 0xf) return unsupported("blending and masks");
    if (!std.meta.eql(desc.rasterization, api.RasterizationState{})) return unsupported("other than plain triangles");
    const format = try toVenus(target.format);
    const pso = try device.psos.add(.{ .device = device, .id = device.newId() });
    errdefer device.psos.remove(pso);
    makePipeline(device, desc.vertex, desc.fragment, format, pso.id) catch |e| return failed("a pipeline", e);
    return pso;
}

fn makePipeline(device: *Device, vertex: api.ShaderStage, fragment: api.ShaderStage, format: venus.Format, id: u64) window.Error!void {
    const corner = try newShader(device, vertex);
    // The pipeline does not need them once it is made.
    defer device.giveBack(.shader, corner.shader);
    const pixel = try newShader(device, fragment);
    defer device.giveBack(.shader, pixel.shader);
    var w = try Window.writer(&scratch);
    try w.newPicturePipeline(device.id, corner, pixel, device.layout, null, format, id);
    try device.make(&w, N.create_graphics_pipelines, id);
}

fn newShader(device: *Device, stage: api.ShaderStage) window.Error!venus.Program {
    const spirv = 0x0723_0203;
    const words: []const u32 = @ptrCast(@as([]align(4) const u8, @alignCast(stage.code)));
    assert(5 <= words.len and words[0] == spirv);
    const id = device.newId();
    var w = try Window.writer(&scratch);
    try w.newShader(device.id, words, id);
    try device.make(&w, N.create_shader_module, id);
    return .{ .shader = id, .start = std.mem.span(stage.entry_point) };
}

pub fn destroyPso(pso: *Pso) void {
    pso.device.giveBack(.pipeline, pso.id);
    pso.device.psos.remove(pso);
}

// Command recording. The commands are kept here until `endCommands`.

pub fn createCommandPool(device: *Device, queue_index: u32) Error!*CommandPool {
    assert(queue_index == 0);
    const id = device.newId();
    var w = Window.writer(&scratch) catch unreachable;
    w.newPool(device.id, device.family, id) catch unreachable;
    const pool = try device.pools.add(undefined);
    errdefer device.pools.remove(pool);
    pool.device = device;
    pool.id = id;
    pool.made = 0;
    pool.used = 0;
    device.make(&w, N.create_command_pool, id) catch |e| return failed("a command pool", e);
    return pool;
}

pub fn destroyCommandPool(pool: *CommandPool) void {
    // With its command buffers.
    pool.device.giveBack(.pool, pool.id);
    pool.device.pools.remove(pool);
}

pub fn resetCommandPool(pool: *CommandPool) void {
    for (pool.lists[0..pool.used]) |*commands| assert(commands.image == null);
    must("a command pool", tryReset(pool));
    pool.used = 0;
}

fn tryReset(pool: *CommandPool) window.Error!void {
    var w = try Window.writer(&scratch);
    try w.resetPool(pool.device.id, pool.id);
    try pool.device.do(&w, N.reset_command_pool);
}

pub fn beginCommands(pool: *CommandPool) Error!*CommandBuffer {
    if (pool.used == max_lists) return error.OutOfMemory;
    const commands = &pool.lists[pool.used];
    if (pool.used == pool.made) {
        commands.device = pool.device;
        newList(pool, commands) catch |e| return failed("a command buffer", e);
        pool.made += 1;
    }
    pool.used += 1;
    commands.image = null;
    var w = Window.writer(&commands.words) catch unreachable;
    w.begin(commands.id) catch unreachable;
    commands.len = w.len;
    return commands;
}

fn newList(pool: *CommandPool, commands: *CommandBuffer) window.Error!void {
    commands.id = pool.device.newId();
    var w = try Window.writer(&scratch);
    try w.newList(pool.device.id, pool.id, commands.id);
    // Its answer has a list with one number, which looks the same.
    try pool.device.make(&w, N.allocate_command_buffers, commands.id);
}

/// A picture for the window is copied to where the window finds it.
pub fn endCommands(commands: *CommandBuffer) void {
    must("a command buffer", tryEnd(commands));
}

fn tryEnd(commands: *CommandBuffer) window.Error!void {
    const device = commands.device;
    var w = commands.writer();
    if (commands.image) |n| {
        const image = &device.images[n];
        try w.toCopyFrom(commands.id, image.id);
        try w.copyImage(commands.id, image.id, image.view.size, device.buffer, 0);
        try w.forProcessor(commands.id, .copies);
    }
    try w.end(commands.id);
    var answer: [2 * venus.done_words]u32 = undefined;
    try device.window.ask(&w, &answer);
    try venus.done(answer[0..2], N.begin_command_buffer);
    try venus.done(answer[2..], N.end_command_buffer);
}

pub fn submit(device: *Device, desc: api.SubmitDesc, queue_index: u32) void {
    assert(queue_index == 0);
    for (desc.commands) |commands| assert(commands.image == null);
    submitCommands(device, desc);
}

fn submitCommands(device: *Device, desc: api.SubmitDesc) void {
    must("a submission", trySubmit(device, desc));
}

fn trySubmit(device: *Device, desc: api.SubmitDesc) window.Error!void {
    var lists: [max_points]u64 = undefined;
    var waits: [max_points]venus.Point = undefined;
    if (lists.len < desc.commands.len or waits.len < desc.waits.len) return error.NoRoom;
    for (desc.commands, lists[0..desc.commands.len]) |commands, *id| id.* = commands.id;
    for (desc.waits, waits[0..desc.waits.len]) |from, *to| to.* = .{ .semaphore = from.semaphore.id, .value = from.value };
    var w = try Window.writer(&scratch);
    try w.submitTimed(device.queue, lists[0..desc.commands.len], waits[0..desc.waits.len], &.{
        .{ .semaphore = desc.completion.semaphore.id, .value = desc.completion.value },
        .{ .semaphore = device.done.id, .value = device.submitted + 1 },
    });
    try device.do(&w, N.queue_submit);
    device.submitted += 1;
}

pub fn beginRenderPass(commands: *CommandBuffer, desc: api.RenderingDesc, flags: api.RenderingFlags) void {
    if (desc.colors.len != 1 or desc.depth.render_view != null or desc.stencil.render_view != null) fatal("a render pass", "it can only have one colour");
    if (flags.suspending or flags.resuming) fatal("a render pass", "it can't be in parts");
    const colour = &desc.colors[0];
    if (colour.load != .clear or colour.store != .store) fatal("a render pass", "it can only fill the picture first, and keep it");
    const view = colour.render_view;
    var w = commands.writer();
    must("a command", w.beginPicture(commands.id, view.id, view.size, .{ colour.clear.x, colour.clear.y, colour.clear.z, colour.clear.w }));
    must("a command", w.within(commands.id, view.size));
    commands.len = w.len;
}

pub fn endRenderPass(commands: *CommandBuffer) void {
    var w = commands.writer();
    must("a command", w.endPicture(commands.id));
    commands.len = w.len;
}

pub fn setViewport(commands: *CommandBuffer, viewport: api.Viewport) void {
    var w = commands.writer();
    must("a command", w.viewport(commands.id, @bitCast([6]f32{ viewport.x, viewport.y, viewport.width, viewport.height, viewport.min_depth, viewport.max_depth })));
    commands.len = w.len;
}

pub fn setScissor(commands: *CommandBuffer, scissor: api.Scissor) void {
    var w = commands.writer();
    must("a command", w.scissor(commands.id, .{ @bitCast(scissor.x), @bitCast(scissor.y), scissor.width, scissor.height }));
    commands.len = w.len;
}

pub fn bindPso(commands: *CommandBuffer, pso: *const Pso) void {
    var w = commands.writer();
    must("a command", w.use(commands.id, .pictures, pso.id));
    commands.len = w.len;
}

pub fn draw(commands: *CommandBuffer, root: ?*const anyopaque, args: api.Draw) void {
    if (root != null) fatal("a draw", "programs can't be given data yet");
    var w = commands.writer();
    must("a command", w.draw(commands.id, args.vertex_count, args.instance_count, args.first_vertex, args.first_instance));
    commands.len = w.len;
}

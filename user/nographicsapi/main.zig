// SPDX-License-Identifier: BSD-2-Clause AND MIT
//
// M17: zig-nographicsapi's triangle example on zeL4 and seL4. `triangle` below makes the
// calls of the library's examples/triangle/triangle.zig in their order, with the same
// arguments but for one: what is around the triangle has another colour in each frame, up
// to the last, which is the example's. In the place of its window there is the first screen
// of a virtio-gpu (window.zig), its shaders, compiled from the library's source, are in this
// image, and it stops after some frames. All is made and given back twice.
//
// Before each frame the memory where it will arrive is filled with something else, and
// afterwards what was given to the screen is compared with what there can be (picture.zig).
// What the screen has to show at the end is printed as a number for each row, for tools/shown-check. For QEMU only, with a
// renderer that has Venus. Marker ZEL4-NOGRAPHICSAPI-OK.
//
// The function `triangle` follows the library's example, which has this licence (MIT):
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
const sel4 = @import("sel4");
const cast = sel4.cast;
const rt = @import("rt");
const mem = @import("mem");
const acpi = @import("acpi");
const pci = @import("pci");
const dma = @import("dma");
const virtio = @import("virtio");
const gpu = @import("NoGraphicsAPI");
const window = @import("window");
const Window = window.Window;
const picture = window.picture;
const rowSum = @import("triangle").rowSum;
const caps = sel4.caps;
const t = sel4.types;
const Word = caps.Word;

pub const panic = rt.panic;
/// Calls go deep here, and have much on the stack; past its end is a fault (user/rt).
pub const rt_stack_size: usize = 1024 * 1024;
const print = rt.print;

comptime {
    _ = rt;
}

var failures: u32 = 0;

fn fail(comptime fmt: []const u8, args: anytype) void {
    print("  FAIL: " ++ fmt ++ "\n", args);
    failures += 1;
}

var slot_bits: [62]u64 = undefined;
var entries: [64]mem.Objects.Entry = undefined;
var pieces: [1024]mem.Device.Pieces.Piece = undefined;
var ticks_per_second: u64 = 0;

fn extra(bi: *const t.seL4_BootInfo, id: Word) ?[]const u8 {
    const base: [*]const u8 = @ptrFromInt(@intFromPtr(bi) + t.seL4_BootInfoFrameSize);
    var at: usize = 0;
    while (at < bi.extraLen) {
        const h: *align(1) const t.seL4_BootInfoHeader = @ptrCast(base + at);
        if (h.id == id) return base[at + @sizeOf(t.seL4_BootInfoHeader) .. at + h.len];
        at += h.len;
    }
    return null;
}

const AcpiMapper = struct {
    dev: *mem.Device,
    pub const Error = mem.Device.Error;
    pub fn map(m: AcpiMapper, paddr: u64, len: u64) mem.Device.Error![]const u8 {
        const p = try m.dev.map(paddr, len, t.seL4_CanRead, t.seL4_X86_WriteBack);
        return @volatileCast(p[0..len]);
    }
};

const PciMapper = struct {
    dev: *mem.Device,
    pub const Error = mem.Device.Error;
    pub fn map(m: PciMapper, paddr: u64, len: u64) mem.Device.Error![*]volatile u8 {
        return m.dev.map(paddr, len, t.seL4_AllRights, t.seL4_X86_Uncacheable);
    }
};
const Ecam = pci.Ecam(PciMapper);
const Bus = pci.Bus(Ecam);

const vertex_code align(4) = @embedFile("triangle.vert.spv").*;
const fragment_code align(4) = @embedFile("triangle.frag.spv").*;

/// The library's example, with a picture for each of these colours.
fn triangle(w: *Window, backgrounds: []const u24) !void {
    const device = try gpu.createDevice(.{ .window = w, .swapchain_format = .bgra8_srgb });
    defer gpu.destroyDevice(device);
    print("Using {s}\n", .{gpu.getDeviceCaps(device).device_name});

    const triangle_pso = try gpu.createGraphicsPso(device, .{
        .vertex = .{ .code = &vertex_code, .entry_point = "vertexMain" },
        .fragment = .{ .code = &fragment_code, .entry_point = "fragmentMain" },
        .color_targets = &.{.{ .format = .bgra8_srgb }},
    });
    defer gpu.destroyPso(triangle_pso);

    var latest_completion: gpu.TimelinePoint = .{ .semaphore = try gpu.createTimelineSemaphore(device, 0), .value = 0 };
    defer gpu.destroyTimelineSemaphore(latest_completion.semaphore);
    const command_pools = [_]*gpu.CommandPool{ try gpu.createCommandPool(device, 0), try gpu.createCommandPool(device, 0) };
    defer for (command_pools) |pool| gpu.destroyCommandPool(pool);
    defer gpu.waitIdle(device);

    for (backgrounds) |background| {
        if (2 <= latest_completion.value) gpu.waitTimeline(.{ .semaphore = latest_completion.semaphore, .value = latest_completion.value - 1 });
        const command_pool = command_pools[latest_completion.value % 2];
        gpu.resetCommandPool(command_pool);
        const commands = try gpu.beginCommands(command_pool);
        const frame = gpu.acquire(commands) orelse return error.NoFrame;
        const c = picture.colour(background);
        gpu.beginRenderPass(commands, .{ .colors = &.{.{ .render_view = frame.render_view, .load = .clear, .clear = .{ .x = c[0], .y = c[1], .z = c[2] } }} }, .{});
        gpu.bindPso(commands, triangle_pso);
        gpu.draw(commands, null, .{ .vertex_count = 3 });
        gpu.endRenderPass(commands);
        gpu.endCommands(commands);
        for (w.pixels) |*pixel| pixel.* = nothing;
        const before = w.shown;
        latest_completion.value += 1;
        gpu.submitAndPresent(device, .{ .commands = &.{commands}, .completion = latest_completion });

        // Not of the example.
        const n = picture.wrong(background, w.given());
        print("  frame {d}, on {x:0>6}: {d} pixels wrong\n", .{ latest_completion.value, background, n });
        if (n != 0) fail("expected none", .{});
        if (w.shown != before + 1) fail("shown {d} times", .{w.shown - before});
        const reached = gpu.timelineCompletedValue(latest_completion.semaphore);
        if (reached != latest_completion.value) fail("the semaphore is at {d}", .{reached});
        if (frame.extent.x != picture.width or frame.extent.y != picture.height) fail("a frame of {d} x {d}", .{ frame.extent.x, frame.extent.y });
    }
}

/// What no frame has.
const nothing = 0x5a5a_5a5a;

fn says(message: [:0]const u8, fatal: bool) void {
    print("  the library says{s}: {s}\n", .{ if (fatal) ", and stops" else "", message });
}

fn expectUnsupported(what: []const u8, result: anytype) void {
    if (result) |_| return fail("{s}: it is made", .{what}) else |e| {
        print("{s}: {s}\n", .{ what, @errorName(e) });
        if (e != error.Unsupported) fail("expected Unsupported", .{});
    }
}

/// What the backend does not have, it says.
fn refusals(w: *Window) !void {
    expectUnsupported("without a window", gpu.createDevice(.{}));
    expectUnsupported("a window of another format", gpu.createDevice(.{ .window = w, .swapchain_format = .rgba16_float }));
    const device = try gpu.createDevice(.{ .window = w });
    defer gpu.destroyDevice(device);
    expectUnsupported("a second device", gpu.createDevice(.{ .window = w }));
    const vertex: gpu.ShaderStage = .{ .code = &vertex_code, .entry_point = "vertexMain" };
    const fragment: gpu.ShaderStage = .{ .code = &fragment_code, .entry_point = "fragmentMain" };
    const target: gpu.ColorTargetDesc = .{ .format = .bgra8_srgb };
    expectUnsupported("with depth", gpu.createGraphicsPso(device, .{ .vertex = vertex, .fragment = fragment, .color_targets = &.{target}, .depth_format = .d32_float }));
    expectUnsupported("two colour targets", gpu.createGraphicsPso(device, .{ .vertex = vertex, .fragment = fragment, .color_targets = &.{ target, target } }));
    expectUnsupported("one side only", gpu.createGraphicsPso(device, .{ .vertex = vertex, .fragment = fragment, .color_targets = &.{target}, .rasterization = .{ .cull = .clockwise } }));

    // Without a picture, and only the waiting: for a value that a submission sets, which
    // itself waits for one that is there.
    const a = try gpu.createTimelineSemaphore(device, 7);
    defer gpu.destroyTimelineSemaphore(a);
    const b = try gpu.createTimelineSemaphore(device, 0);
    defer gpu.destroyTimelineSemaphore(b);
    print("semaphores at {d} and {d}\n", .{ gpu.timelineCompletedValue(a), gpu.timelineCompletedValue(b) });
    gpu.submit(device, .{ .waits = &.{.{ .semaphore = a, .value = 7 }}, .completion = .{ .semaphore = b, .value = 0x1_0000_0003 } }, 0);
    gpu.waitTimeline(.{ .semaphore = b, .value = 0x1_0000_0003 });
    const at = [2]u64{ gpu.timelineCompletedValue(a), gpu.timelineCompletedValue(b) };
    print("after a submission at {d} and {x}\n", .{ at[0], at[1] });
    if (at[0] != 7 or at[1] != 0x1_0000_0003) fail("expected 7 and 100000003", .{});
}

var frames: [128]Word = undefined;

fn graphics(dev: *mem.Device, vspace: *mem.VSpace, config: *Ecam, f: pci.Function) !void {
    var bar_room: [6]pci.Bar = undefined;
    const bars = try Bus.bars(config, f, &bar_room);
    const r = try virtio.find(config, f, bars) orelse return error.NotVirtio;
    const shared = try virtio.sharedMemory(config, f, bars, virtio.gpu.blob_memory) orelse return error.NoBlobMemory;
    if (shared.len < window.shared_len) return error.TooSmall;
    const uc = t.seL4_X86_Uncacheable;
    const device: virtio.Device = .{
        .common = @ptrCast(@alignCast(try dev.map(virtio.Regions.address(r.common, bars), r.common.len, t.seL4_AllRights, uc))),
        .notify = (try dev.map(virtio.Regions.address(r.notify, bars), r.notify.len, t.seL4_AllRights, uc))[0..r.notify.len],
        .notify_step = r.notify_step,
    };
    const answers = try dev.map(shared.address, window.answers_len, t.seL4_AllRights, t.seL4_X86_WriteBack);
    const pixels = try dev.map(shared.address + window.answers_len, window.pixels_len, t.seL4_AllRights, t.seL4_X86_WriteBack);

    var bits: [2]u64 = undefined;
    var pool: dma.Pool = try .init(vspace, 18, 0x5000_2000_0000, &bits, &frames);
    const memory = try pool.alloc(window.Gpu.bytes(window.queue_size), .{ .space = null }, .both);
    try device.reset();
    _ = try Bus.allowAllMemory(config, f);
    const feature = virtio.gpu.feature;
    var g: window.Gpu = try .initWith(feature.contexts | feature.blobs | feature.kinds, device, memory.cpu, memory.device, window.queue_size, virtio.no_vector);
    var w: Window = .{
        .g = &g,
        .ticks_per_second = ticks_per_second,
        .answers = @ptrCast(@alignCast(answers)),
        .pixels = @ptrCast(@alignCast(pixels)),
        .memory = try pool.alloc(window.pixels_len, .{ .space = null }, .both),
    };

    gpu.setErrorCallback(says);
    try refusals(&w);
    // The first time not to the end, so that the last picture is another.
    print("the triangle\n", .{});
    try triangle(&w, picture.backgrounds[0..3]);
    print("again\n", .{});
    try triangle(&w, &picture.backgrounds);

    // The device is not reset after this, and keeps showing the last one.
    const shown = w.given();
    for (0..picture.height) |y| {
        var row: [picture.width]u32 = undefined;
        for (&row, shown[y * picture.width ..][0..picture.width]) |*to, *from| to.* = from.*;
        if (y % 8 == 0) print("  screen 0 from row {d}:", .{y});
        print(" {x:0>8}{s}", .{ rowSum(&row), if (y % 8 == 7) "\n" else "" });
    }
}

fn run(bi: *const t.seL4_BootInfo) !void {
    var slots: mem.Slots = .init(0x1000, &slot_bits);
    var n: usize = 0;
    var objects: mem.Objects = .{ .cnode = .from(t.seL4_CapInitThreadCNode), .slots = &slots, .untypeds = &.{} };
    var vspace: mem.VSpace = .{ .root = .from(t.seL4_CapInitThreadVSpace), .objects = &objects };
    var dev: mem.Device = .{
        .vspace = &vspace,
        .pieces = .{ .backend = .{ .objects = &objects }, .list = &pieces },
        .next = 0x6000_0000_0000,
        .end = 0x6001_0000_0000,
    };
    for (bi.untypedList[0 .. bi.untyped.end - bi.untyped.start], 0..) |u, i| {
        const cap = bi.untyped.start + i;
        const bits = cast(u6, u.sizeBits);
        if (u.isDevice != 0) {
            try dev.pieces.add(cap, u.paddr, bits);
        } else if (0x1000000 <= u.paddr and n < entries.len) {
            entries[n] = .{ .cap = .from(cap), .ut = .{ .paddr = u.paddr, .size_bits = bits } };
            n += 1;
        }
    }
    objects.untypeds = entries[0..n];

    const rsdp = extra(bi, t.SEL4_BOOTINFO_HEADER_X86_ACPI_RSDP) orelse return error.NoRsdp;
    const tables: acpi.Tables(AcpiMapper) = try .init(.{ .dev = &dev }, rsdp);
    const mcfg: acpi.Mcfg = try .parse(try tables.find("MCFG") orelse return error.NoMcfg);
    const place = for (0..mcfg.count()) |i| {
        const e = try mcfg.get(i);
        if (e.segment == 0 and e.first_bus == 0) break e;
    } else return error.NoSegment0;
    var config: Ecam = .{ .mapper = .{ .dev = &dev }, .base = place.base, .first_bus = place.first_bus, .last_bus = place.last_bus };

    var walk: Bus.Walk = .init(&config);
    const f = while (try walk.next()) |f| {
        if (f.vendor == virtio.vendor and f.device == virtio.gpu.device_id) break f;
    } else return error.NoGpu;
    print("a virtio GPU\n", .{});
    try graphics(&dev, &vspace, &config, f);
}

pub fn main(bi: *const t.seL4_BootInfo) void {
    const mhz: u64 = if (extra(bi, t.SEL4_BOOTINFO_HEADER_X86_TSC_FREQ)) |b| std.mem.readInt(u32, b[0..4], .little) else 3000;
    ticks_per_second = mhz * 1_000_000;
    print("ZEL4-NOGRAPHICSAPI-BEGIN\n", .{});
    run(bi) catch |e| fail("error.{s}", .{@errorName(e)});
    print("ZEL4-NOGRAPHICSAPI-END failures={d}\n", .{failures});
    if (failures == 0) print("ZEL4-NOGRAPHICSAPI-OK\n", .{});
}

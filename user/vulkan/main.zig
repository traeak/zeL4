// SPDX-License-Identifier: BSD-2-Clause
//
// M16: Vulkan on the host's GPU, by commands that QEMU's virtio-gpu passes on
// (user/virtio, user/venus). It makes a context, has the host allocate memory for
// answers, which appears in a BAR of the device, and asks which version of Vulkan
// there is. Then it makes an instance and lists the GPUs. tools/gpu-check compares
// their IDs with those the host has. It has the first one fill a part of a buffer, in
// memory that the host allocates for Vulkan and that we see too, twice, and looks at
// all of that memory. Then a program for the GPU (M17, fillwords.slang) computes what
// goes there, twice. Two more draw a triangle into a picture in the GPU's own memory
// (triangle.slang), which is copied to the memory that we see (triangle.zig checks it),
// twice too. Then it submits something that is no command: the device says ok to it, and
// that context answers nothing any more. From then on a fence may be
// reached or not (the renderer's process for the context has ended), so there the
// answer is waited for in the memory, for a second. A new context draws both triangles
// again and leaves them on the device's two screens: the first copied to the device by the
// processor, the second straight from the memory that the GPU wrote. What was read of them
// here (of the second also what is in the memory before it) is printed as a number for
// each row, and tools/shown-check compares the screens
// with that. The version differs between hosts
// and is checked, not printed; the GPUs are printed, and are the same for both kernels
// on one host. For QEMU only, with a renderer that has Venus
// (zig build virglrenderer). Marker ZEL4-VULKAN-OK.

const std = @import("std");
const sel4 = @import("sel4");
const cast = sel4.cast;
const rt = @import("rt");
const mem = @import("mem");
const acpi = @import("acpi");
const pci = @import("pci");
const dma = @import("dma");
const virtio = @import("virtio");
const venus = @import("venus");
const triangle = @import("triangle.zig");
const caps = sel4.caps;
const t = sel4.types;
const Word = caps.Word;
const gpu = virtio.gpu;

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

fn expectEq(what: []const u8, got: u64, want: u64) void {
    print("{s}: {d}\n", .{ what, got });
    if (got != want) fail("expected {d}", .{want});
}

var slot_bits: [62]u64 = undefined;
var entries: [64]mem.Objects.Entry = undefined;
var pieces: [1024]mem.Device.Pieces.Piece = undefined;
/// Ticks of the time stamp counter in a second.
var second: u64 = 0;

fn rdtsc() u64 {
    var hi: u32 = undefined;
    const lo = asm volatile ("rdtsc"
        : [lo] "={eax}" (-> u32),
          [hi] "={edx}" (hi),
    );
    return @as(u64, hi) << 32 | lo;
}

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

const queue_size = 16;
/// With room for the commands that have a program for the GPU in them.
const Gpu = gpu.GpuFor(queue_size, 1024);

/// Ask for one thing with nothing else under way. A device that says nothing for
/// ten seconds has failed.
fn status(g: *Gpu, c: gpu.Command) !gpu.Status {
    const token = try g.ask(c);
    const start = rdtsc();
    while (rdtsc() - start < 10 * second) {
        if (try g.take()) |a| return if (a.token == token) a.status else error.OtherToken;
        asm volatile ("pause");
    }
    return error.NoAnswer;
}

fn expectSays(what: []const u8, g: *Gpu, c: gpu.Command, want: gpu.Status) !void {
    const s = try status(g, c);
    print("{s}: {s}\n", .{ what, @tagName(s) });
    if (s != want) fail("expected {s}", .{@tagName(want)});
}

/// The one in use, and its resource.
const context = 1;
const resource = 1;
const answers_len = 0x1_0000;
/// The same for the memory that the GPU writes, behind it.
const seen_resource = 2;
const seen_len = 0x1_0000;
/// In the memory for answers, in words: not at its start.
const answer_at = 0x1000 / 4;
const answer_room = 512;
const nothing = 0xa5a5_a5a5;

const Host = struct {
    g: *Gpu,
    /// As the host and we see it.
    answers: *volatile [answers_len / 4]u32,
    fences: u64 = 0,

    /// Make the context and its memory for answers.
    fn begin(h: *Host, what: []const u8) !void {
        print("{s}\n", .{what});
        try expectSays("  made", h.g, .{ .begin = .{ .context = context, .kind = venus.kind } }, .ok);
        try expectSays("  memory from the host", h.g, .{ .allocate = .{ .context = context, .resource = resource, .len = answers_len } }, .ok);
        try expectSays("  for its use", h.g, .{ .use = .{ .context = context, .resource = resource } }, .ok);
        try expectSays("  and to be seen here", h.g, .{ .map = .{ .resource = resource, .offset = 0 } }, .ok);
        print("  how to cache it: {s}\n", .{@tagName(h.g.caching)});
        // The mapping is made for that, before.
        if (h.g.caching != .cached) return error.OtherCaching;
        // New memory is zero: what is there from before would be another's.
        expectEq("  words in it that are not 0", others(h.answers, 0), 0);
    }

    fn end(h: *Host) !void {
        try expectSays("  taken from here", h.g, .{ .unmap = .{ .resource = resource } }, .ok);
        try expectSays("  given back", h.g, .{ .destroy = .{ .resource = resource } }, .ok);
        try expectSays("  ended", h.g, .{ .end = .{ .context = context } }, .ok);
    }

    fn submit(h: *Host, words: []const u32, by: By) !gpu.Status {
        h.fences += 1;
        return status(h.g, .{ .submit = .{ .context = context, .words = words, .fence = if (by == .fence) h.fences else null } });
    }

    /// Ask for something else, with a fence, and copy as much of the answer as there
    /// can be. The rest of the memory is to stay as it is.
    fn ask(h: *Host, w: *const venus.Writer, answer: []u32) !void {
        for (h.answers) |*word| word.* = nothing;
        if (try h.submit(w.words(), .fence) != .ok) return error.NotOk;
        for (answer, h.answers[answer_at..][0..answer.len]) |*to, *from| to.* = from.*;
        const around = others(h.answers[0..answer_at], nothing) + others(h.answers[answer_at + answer.len ..], nothing);
        if (around != 0) fail("{d} words changed around the answer", .{around});
    }

    /// Ask for an object with this number.
    fn make(h: *Host, w: *const venus.Writer, command: u32, id: u64) !void {
        var answer: [venus.made_words]u32 = undefined;
        try h.ask(w, &answer);
        try venus.made(&answer, command, id);
    }

    /// Ask for something that gives nothing back.
    fn do(h: *Host, w: *const venus.Writer, command: u32) !void {
        var answer: [venus.done_words]u32 = undefined;
        try h.ask(w, &answer);
        try venus.done(&answer, command);
    }

    /// The commands for an answer in the memory.
    fn writer(room: []u32) !venus.Writer {
        var w: venus.Writer = .{ .buffer = room };
        try w.answersAt(resource, 4 * answer_at, 4 * answer_room);
        return w;
    }

    /// Ask for the version, and wait for the answer, in the memory only so long.
    /// The memory is filled with something else before.
    fn version(h: *Host, by: By, seconds: u64) !?venus.Version {
        for (h.answers) |*w| w.* = nothing;
        var room: [32]u32 = undefined;
        var w = try writer(&room);
        try w.version();
        const s = try h.submit(w.words(), by);
        print("  asked for the version, to wait for {s}: {s}\n", .{ if (by == .fence) "the fence" else "the memory", @tagName(s) });
        if (s != .ok) return error.NotOk;
        // With the fence it is there now. Its last word is written last.
        const start = rdtsc();
        if (by == .memory) while (h.answers[answer_at + venus.Version.answer_words - 1] == nothing and rdtsc() - start < seconds * second) asm volatile ("pause");
        var answer: [venus.Version.answer_words]u32 = undefined;
        for (&answer, h.answers[answer_at..][0..answer.len]) |*to, *from| to.* = from.*;
        const changed = others(h.answers, nothing);
        if (changed == 0) return null;
        expectEq("  words of answer", changed, answer.len);
        return try venus.Version.read(&answer);
    }
};

/// How an answer is waited for.
const By = enum { fence, memory };

/// How many words are not this one.
fn others(list: []const volatile u32, but: u32) usize {
    var n: usize = 0;
    for (list) |*w| n += @intFromBool(w.* != but);
    return n;
}

fn checkVersion(v: ?venus.Version) void {
    const got = v orelse return fail("no answer", .{});
    // Venus needs 1.1, and there is no 2.
    expectEq("  Vulkan 1", got.major, 1);
    expectEq("  and at least 1.1", @intFromBool(1 <= got.minor), 1);
}

/// The host's GPUs that Vulkan can use; the number of the first.
fn gpus(h: *Host) !u64 {
    const instance = 1;
    const ids = [_]u64{ 0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17 };
    var room: [64]u32 = undefined;

    var w = try Host.writer(&room);
    try w.newInstance(instance);
    try h.make(&w, venus.number.create_instance, instance);
    print("an instance\n", .{});

    w = try Host.writer(&room);
    try w.devices(instance, &ids);
    var listed: [venus.Devices.answerWords(ids.len)]u32 = undefined;
    try h.ask(&w, &listed);
    const n = try venus.Devices.read(&listed, &ids);
    // tools/gpu-check reads these lines.
    print("GPUs: {d}\n", .{n});
    if (n == 0) return error.NoGpuForVulkan;
    for (ids[0..n]) |id| {
        w = try Host.writer(&room);
        try w.properties(id);
        var answer: [venus.Properties.answer_words]u32 = undefined;
        try h.ask(&w, &answer);
        const p = try venus.Properties.read(&answer);
        print("  GPU {x:0>4}:{x:0>4} {s} \"{s}\"\n", .{ p.vendor, p.device, @tagName(p.kind), p.name() });
        // The instance is for 1.3; addresses of buffers need 1.2.
        if (p.version.major != 1 or p.version.minor < 3) fail("Vulkan {d}.{d}", .{ p.version.major, p.version.minor });
    }
    return ids[0];
}

/// The part that the GPU fills, in words.
const filled_at = 0x1000 / 4;
const filled_len = 0x2000 / 4;
const Seen = [seen_len / 4]u32;

/// What is in a word before the GPU writes there: each another number.
fn first(i: usize) u32 {
    return 0x1357_0000 + cast(u32, i);
}

/// What has to be in the memory: in a part of it what the GPU writes there, and
/// everywhere else what was there first.
const Want = struct {
    at: usize = filled_at,
    len: usize = filled_len,
    what: What,

    const What = union(enum) {
        first,
        /// The same word everywhere.
        word: u32,
        /// What fillwords.slang computes with this.
        computed: u32,
        /// What triangle.slang draws with these.
        drawn: *const triangle.Corners,
    };

    fn right(want: Want, i: usize, word: u32) bool {
        return switch (want.what) {
            .first => word == first(want.at + i),
            .word => |same| word == same,
            .computed => |seed| word == cast(u32, i) *% 0x9e37_79b1 ^ seed,
            .drawn => |corners| triangle.canBe(corners, i % triangle.width, i / triangle.width, word),
        };
    }
};

/// How many words are not as they have to be, in the part and around it.
fn wrong(seen: *const volatile Seen, want: Want) struct { part: usize, around: usize } {
    var part: usize = 0;
    var around: usize = 0;
    for (seen, 0..) |*w, i| {
        const word = w.*;
        if (want.at <= i and i < want.at + want.len) {
            part += @intFromBool(!want.right(i - want.at, word));
        } else {
            around += @intFromBool(word != first(i));
        }
    }
    return .{ .part = part, .around = around };
}

fn expectSeen(what: []const u8, seen: *const volatile Seen, want: Want) void {
    const n = wrong(seen, want);
    print("{s}: {d} words wrong in the part, {d} around it\n", .{ what, n.part, n.around });
    if (n.part != 0 or n.around != 0) fail("expected none", .{});
}

/// The numbers of the objects of the device.
const its = struct {
    const device = 0x20;
    const queue = 0x21;
    const buffer = 0x22;
    const memory = 0x23;
    const pool = 0x24;
    const list = 0x25;
    const fence = 0x26;
    const shader = 0x27;
    const layout = 0x28;
    const pipeline = 0x29;
    const image = 0x2a;
    const image_memory = 0x2b;
    const view = 0x2c;
    const picture_shader = 0x2d;
    const picture_layout = 0x2e;
    const picture_pipeline = 0x2f;
};
/// For one submission.
var submission: [Gpu.max_submission]u32 = undefined;

/// Open a GPU, and make what it needs to write memory that is seen here.
fn open(h: *Host, on: u64, seen: *volatile Seen) !void {
    const N = venus.number;
    const most = 16;
    var w = try Host.writer(&submission);
    try w.queues(on, most);
    var kinds: [venus.Queues.answerWords(most)]u32 = undefined;
    try h.ask(&w, &kinds);
    const family = try venus.Queues.read(&kinds, most) orelse return error.NoQueue;

    w = try Host.writer(&submission);
    try w.newDevice(on, family, its.device);
    try h.make(&w, N.create_device, its.device);
    w = try Host.writer(&submission);
    try w.getQueue(its.device, family, its.queue);
    var got: [venus.queue_words]u32 = undefined;
    try h.ask(&w, &got);
    try venus.gotQueue(&got, its.queue);
    print("a device and its queue\n", .{});

    w = try Host.writer(&submission);
    try w.newBuffer(its.device, seen_len, its.buffer);
    try h.make(&w, N.create_buffer, its.buffer);
    w = try Host.writer(&submission);
    try w.requirements(its.device, its.buffer);
    var needs: [venus.Requirements.answer_words]u32 = undefined;
    try h.ask(&w, &needs);
    const r = try venus.Requirements.read(&needs, N.get_buffer_memory_requirements);
    if (r.len < seen_len) return error.BufferTooSmall;
    w = try Host.writer(&submission);
    try w.memories(on);
    var memories: [venus.Memories.answer_words]u32 = undefined;
    try h.ask(&w, &memories);
    const kind = try venus.Memories.read(&memories, r.kinds, .both) orelse return error.NoMemoryForBoth;
    w = try Host.writer(&submission);
    try w.newMemory(its.device, r.len, kind, its.memory);
    try h.make(&w, N.allocate_memory, its.memory);
    w = try Host.writer(&submission);
    try w.bind(its.device, its.buffer, its.memory);
    try h.do(&w, N.bind_buffer_memory);
    print("a buffer and its memory\n", .{});
    try expectSays("  as a resource", h.g, .{ .allocate = .{ .context = context, .resource = seen_resource, .len = seen_len, .object = its.memory } }, .ok);
    try expectSays("  to be seen here", h.g, .{ .map = .{ .resource = seen_resource, .offset = answers_len } }, .ok);
    print("  how to cache it: {s}\n", .{@tagName(h.g.caching)});
    if (h.g.caching != .cached) return error.OtherCaching;
    for (seen, 0..) |*word, i| word.* = first(i);

    w = try Host.writer(&submission);
    try w.newPool(its.device, family, its.pool);
    try h.make(&w, N.create_command_pool, its.pool);
    w = try Host.writer(&submission);
    try w.newList(its.device, its.pool, its.list);
    // Its answer has a list with one number, which looks the same.
    try h.make(&w, N.allocate_command_buffers, its.list);
    w = try Host.writer(&submission);
    try w.newFence(its.device, its.fence);
    try h.make(&w, N.create_fence, its.fence);
}

/// Have the GPU do the list that w writes, and look at the memory before and after.
fn do(h: *Host, w: *const venus.Writer, seen: *const volatile Seen, before: Want, after: Want) !void {
    const N = venus.number;
    var written: [2 * venus.done_words]u32 = undefined;
    try h.ask(w, &written);
    try venus.done(written[0..2], N.begin_command_buffer);
    try venus.done(written[2..], N.end_command_buffer);
    expectSeen("  before it is told to", seen, before);
    var x = try Host.writer(&submission);
    try x.reached(its.device, its.fence);
    if (try isReached(h, &x)) fail("the fence is reached before", .{});

    x = try Host.writer(&submission);
    try x.submit(its.queue, its.list, its.fence);
    try h.do(&x, N.queue_submit);
    x = try Host.writer(&submission);
    try x.reached(its.device, its.fence);
    const start = rdtsc();
    while (!try isReached(h, &x)) if (10 * second < rdtsc() - start) return error.FenceNotReached;
    expectSeen("  when the fence is reached", seen, after);
    x = try Host.writer(&submission);
    try x.reset(its.device, its.fence);
    try h.do(&x, N.reset_fences);
}

/// Have the GPU fill the part, with one word and then with another.
fn fill(h: *Host, seen: *const volatile Seen) !Want {
    var before: Want = .{ .what = .first };
    for ([_]u32{ 0x2233_4455, 0xcafe_f00d }) |word| {
        print("the GPU is to write {x}\n", .{word});
        var w = try Host.writer(&submission);
        try w.begin(its.list);
        try w.fill(its.list, its.buffer, 4 * filled_at, 4 * filled_len, word);
        try w.forProcessor(its.list, .copies);
        try w.end(its.list);
        try do(h, &w, seen, before, .{ .what = .{ .word = word } });
        before = .{ .what = .{ .word = word } };
    }
    return before;
}

/// The program for the GPU, and how many words one group of it writes.
const program align(4) = @embedFile("fillwords.spv").*;
const group = 64;

/// Have a program compute what goes to the part, with one number and then with another.
fn compute(h: *Host, seen: *const volatile Seen, there: Want) !void {
    const N = venus.number;
    var w = try Host.writer(&submission);
    try w.newShader(its.device, std.mem.bytesAsSlice(u32, &program), its.shader);
    try h.make(&w, N.create_shader_module, its.shader);
    // The address of the part, the number, and a word that fills it up to 16 bytes.
    w = try Host.writer(&submission);
    try w.newLayout(its.device, .computing, 16, its.layout);
    try h.make(&w, N.create_pipeline_layout, its.layout);
    w = try Host.writer(&submission);
    try w.newComputePipeline(its.device, its.shader, its.layout, its.pipeline);
    try h.make(&w, N.create_compute_pipelines, its.pipeline);
    print("a program for the GPU, {d} words\n", .{program.len / 4});
    w = try Host.writer(&submission);
    try w.address(its.device, its.buffer);
    var answer: [venus.address_words]u32 = undefined;
    try h.ask(&w, &answer);
    const part = try venus.addressOf(&answer) + 4 * filled_at;

    var before = there;
    for ([_]u32{ 0x0bad_cafe, 0x7123_4567 }) |seed| {
        print("the GPU is to compute with {x}\n", .{seed});
        w = try Host.writer(&submission);
        try w.begin(its.list);
        try w.use(its.list, .computing, its.pipeline);
        try w.give(its.list, its.layout, .computing, &.{ @truncate(part), cast(u32, part >> 32), seed, 0 });
        try w.compute(its.list, filled_len / group);
        try w.forProcessor(its.list, .computing);
        try w.end(its.list);
        try do(h, &w, seen, before, .{ .what = .{ .computed = seed } });
        before = .{ .what = .{ .computed = seed } };
    }
}

/// The programs that draw, and where in the memory the picture goes, in words.
const drawing align(4) = @embedFile("triangle.spv").*;
const picture_at = triangle.above * triangle.width;
const picture_size: venus.Size = .{ .width = triangle.width, .height = triangle.height };

/// The device's screens, which show what is drawn.
const Screens = struct {
    h: *Host,
    /// For the picture that is copied to the device.
    memory: dma.Buffer,

    const row_bytes = 4 * triangle.width;
    const bytes = row_bytes * triangle.height;
    const whole: gpu.Rectangle = .{ .width = triangle.width, .height = triangle.height };
    const copy = 3;
    const Pixels = [triangle.width * triangle.height]u32;

    fn show(s: *const Screens, n: usize, seen: *const volatile Seen) !void {
        // All that the screen is to show.
        const at: usize = if (n == 0) picture_at else 0;
        for (0..(picture_at - at) / triangle.width + triangle.height) |y| {
            var row: [triangle.width]u32 = undefined;
            for (&row, seen[at + y * triangle.width ..][0..triangle.width]) |*to, *from| to.* = from.*;
            // tools/shown-check reads these lines.
            if (y % 8 == 0) print("  screen {d} from row {d}:", .{ n, y });
            print(" {x:0>8}{s}", .{ triangle.rowSum(&row), if (y % 8 == 7) "\n" else "" });
        }
        try if (n == 0) s.copied(seen) else s.direct();
    }

    /// By a resource of the device's own.
    fn copied(s: *const Screens, seen: *const volatile Seen) !void {
        const g = s.h.g;
        const pixels: *volatile Pixels = @ptrCast(@alignCast(s.memory.cpu.ptr));
        for (pixels, seen[picture_at..][0..pixels.len]) |*to, *from| to.* = from.*;
        try expectSays("  a picture of the device's", g, .{ .create = .{ .resource = copy, .width = whole.width, .height = whole.height } }, .ok);
        try expectSays("  with memory of ours", g, .{ .attach = .{ .resource = copy, .address = s.memory.device, .len = bytes } }, .ok);
        try expectSays("  copied", g, .{ .copy = .{ .resource = copy, .part = whole, .offset = 0 } }, .ok);
        try expectSays("  on the first screen", g, .{ .show = .{ .screen = 0, .resource = copy, .part = whole } }, .ok);
        try expectSays("  to be seen", g, .{ .flush = .{ .resource = copy, .part = whole } }, .ok);
    }

    /// The memory that the GPU wrote. That the device says ok does not mean that the
    /// host's driver can show it.
    fn direct(s: *const Screens) !void {
        const g = s.h.g;
        var c: gpu.Command = .{ .show_memory = .{ .screen = 2, .resource = seen_resource, .width = whole.width, .height = triangle.above + whole.height, .row_bytes = row_bytes } };
        try expectSays("  the GPU's memory on a third screen", g, c, .no_such_screen);
        c.show_memory.screen = 1;
        c.show_memory.offset = seen_len - row_bytes * c.show_memory.height + 4;
        try expectSays("  more than there is on the second", g, c, .bad_parameter);
        c.show_memory.offset = 0;
        try expectSays("  the picture there, and what is before it", g, c, .ok);
        try expectSays("  to be seen", g, .{ .flush = .{ .resource = seen_resource, .part = .{ .width = whole.width, .height = c.show_memory.height } } }, .ok);
    }
};

/// Have the GPU draw into a picture of its own and copy that to memory that is seen here.
fn draw(h: *Host, on: u64, seen: *volatile Seen, screens: ?*const Screens) !void {
    const N = venus.number;
    var w = try Host.writer(&submission);
    try w.newImage(its.device, picture_size, .linear, its.image);
    try h.make(&w, N.create_image, its.image);
    w = try Host.writer(&submission);
    try w.imageRequirements(its.device, its.image);
    var needs: [venus.Requirements.answer_words]u32 = undefined;
    try h.ask(&w, &needs);
    const r = try venus.Requirements.read(&needs, N.get_image_memory_requirements);
    w = try Host.writer(&submission);
    try w.memories(on);
    var memories: [venus.Memories.answer_words]u32 = undefined;
    try h.ask(&w, &memories);
    const kind = try venus.Memories.read(&memories, r.kinds, .gpu) orelse return error.NoMemoryForPictures;
    w = try Host.writer(&submission);
    try w.newMemory(its.device, r.len, kind, its.image_memory);
    try h.make(&w, N.allocate_memory, its.image_memory);
    w = try Host.writer(&submission);
    try w.bindImage(its.device, its.image, its.image_memory);
    try h.do(&w, N.bind_image_memory);
    w = try Host.writer(&submission);
    try w.newView(its.device, its.image, .linear, its.view);
    try h.make(&w, N.create_image_view, its.view);
    print("a picture of {d} x {d}, in the GPU's memory\n", .{ triangle.width, triangle.height });

    w = try Host.writer(&submission);
    try w.newShader(its.device, std.mem.bytesAsSlice(u32, &drawing), its.picture_shader);
    try h.make(&w, N.create_shader_module, its.picture_shader);
    w = try Host.writer(&submission);
    try w.newLayout(its.device, .pictures, 24, its.picture_layout);
    try h.make(&w, N.create_pipeline_layout, its.picture_layout);
    w = try Host.writer(&submission);
    const corner: venus.Program = .{ .shader = its.picture_shader, .start = "corner" };
    const pixel: venus.Program = .{ .shader = its.picture_shader, .start = "pixel" };
    try w.newPicturePipeline(its.device, corner, pixel, its.picture_layout, picture_size, .linear, its.picture_pipeline);
    try h.make(&w, N.create_graphics_pipelines, its.picture_pipeline);
    print("programs that draw, {d} words\n", .{drawing.len / 4});

    // The GPU has nothing to do now, so the memory is ours to write.
    for (seen, 0..) |*word, i| word.* = first(i);
    var before: Want = .{ .what = .first };
    for (&triangle.drawn, 0..) |*corners, n| {
        print("the GPU is to draw a triangle, its red corner at {d}, {d}\n", .{ corners[0][0], corners[0][1] });
        w = try Host.writer(&submission);
        try w.begin(its.list);
        try w.toDraw(its.list, its.image);
        try w.beginPicture(its.list, its.view, picture_size, triangle.backgroundColour());
        try w.use(its.list, .pictures, its.picture_pipeline);
        try w.give(its.list, its.picture_layout, .pictures, &triangle.given(corners));
        try w.draw(its.list, 3, 1, 0, 0);
        try w.endPicture(its.list);
        try w.toCopyFrom(its.list, its.image);
        try w.copyImage(its.list, its.image, picture_size, its.buffer, 4 * picture_at);
        try w.forProcessor(its.list, .copies);
        try w.end(its.list);
        const after: Want = .{ .at = picture_at, .len = triangle.width * triangle.height, .what = .{ .drawn = corners } };
        try do(h, &w, seen, before, after);
        before = after;
        if (screens) |s| try s.show(n, seen);
    }
}

fn isReached(h: *Host, w: *const venus.Writer) !bool {
    var answer: [venus.reached_words]u32 = undefined;
    try h.ask(w, &answer);
    return venus.isReached(&answer);
}

var frames: [32]Word = undefined;

fn vulkan(dev: *mem.Device, vspace: *mem.VSpace, config: *Ecam, f: pci.Function) !void {
    var bar_room: [6]pci.Bar = undefined;
    const bars = try Bus.bars(config, f, &bar_room);
    const r = try virtio.find(config, f, bars) orelse return error.NotVirtio;
    const shared = try virtio.sharedMemory(config, f, bars, gpu.blob_memory) orelse return error.NoBlobMemory;
    print("  memory in a BAR for what the host allocates: {d} MiB\n", .{shared.len >> 20});
    if (shared.len < answers_len + seen_len) return error.TooSmall;

    const uc = t.seL4_X86_Uncacheable;
    const device: virtio.Device = .{
        .common = @ptrCast(@alignCast(try dev.map(virtio.Regions.address(r.common, bars), r.common.len, t.seL4_AllRights, uc))),
        .notify = (try dev.map(virtio.Regions.address(r.notify, bars), r.notify.len, t.seL4_AllRights, uc))[0..r.notify.len],
        .notify_step = r.notify_step,
    };
    // It is the host's ordinary memory, cached there, and so is what the GPU writes: a
    // kind of memory is chosen for that.
    const answers = try dev.map(shared.address, answers_len, t.seL4_AllRights, t.seL4_X86_WriteBack);
    const seen = try dev.map(shared.address + answers_len, seen_len, t.seL4_AllRights, t.seL4_X86_WriteBack);

    var bits: [1]u64 = undefined;
    var pool: dma.Pool = try .init(vspace, 17, 0x5000_2000_0000, &bits, &frames);
    const memory = try pool.alloc(Gpu.bytes(queue_size), .{ .space = null }, .both);
    try device.reset();
    _ = try Bus.allowAllMemory(config, f);
    const needed = gpu.feature.contexts | gpu.feature.blobs | gpu.feature.kinds;
    var g: Gpu = try .initWith(needed, device, memory.cpu, memory.device, queue_size, virtio.no_vector);

    const found = for (0..8) |i| {
        if (try status(&g, .{ .kind = cast(u32, i) }) != .ok) continue;
        if (g.offered.?.number == venus.kind) break true;
    } else false;
    print("contexts for Venus: {s}\n", .{if (found) "offered" else "not offered"});
    if (!found) return error.NoVenus;

    var h: Host = .{ .g = &g, .answers = @ptrCast(@alignCast(answers)) };
    try h.begin("a context");
    checkVersion(try h.version(.fence, 10));
    checkVersion(try h.version(.memory, 10));

    const memory_seen: *volatile Seen = @ptrCast(@alignCast(seen));
    const on = try gpus(&h);
    try open(&h, on, memory_seen);
    try compute(&h, memory_seen, try fill(&h, memory_seen));
    try draw(&h, on, memory_seen, null);
    try expectSays("  taken from here", h.g, .{ .unmap = .{ .resource = seen_resource } }, .ok);
    try expectSays("  given back", h.g, .{ .destroy = .{ .resource = seen_resource } }, .ok);

    // No such command.
    const s = try h.submit(&.{ 999, 0 }, .memory);
    print("what is no command: {s}\n", .{@tagName(s)});
    if (try h.version(.memory, 1) != null) fail("the context goes on", .{}) else print("  no answer\n", .{});
    try h.end();

    try h.begin("another context");
    checkVersion(try h.version(.fence, 10));
    const again = try gpus(&h);
    try open(&h, again, memory_seen);
    // The device is not reset after this, and keeps showing them.
    try draw(&h, again, memory_seen, &.{ .h = &h, .memory = try pool.alloc(Screens.bytes, .{ .space = null }, .both) });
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
    const window = for (0..mcfg.count()) |i| {
        const e = try mcfg.get(i);
        if (e.segment == 0 and e.first_bus == 0) break e;
    } else return error.NoSegment0;
    var config: Ecam = .{ .mapper = .{ .dev = &dev }, .base = window.base, .first_bus = window.first_bus, .last_bus = window.last_bus };

    var walk: Bus.Walk = .init(&config);
    const f = while (try walk.next()) |f| {
        if (f.vendor == virtio.vendor and f.device == gpu.device_id) break f;
    } else return error.NoGpu;
    print("a virtio GPU\n", .{});
    try vulkan(&dev, &vspace, &config, f);
}

pub fn main(bi: *const t.seL4_BootInfo) void {
    const mhz: u64 = if (extra(bi, t.SEL4_BOOTINFO_HEADER_X86_TSC_FREQ)) |b| std.mem.readInt(u32, b[0..4], .little) else 3000;
    second = mhz * 1_000_000;
    print("ZEL4-VULKAN-BEGIN\n", .{});
    run(bi) catch |e| fail("error.{s}", .{@errorName(e)});
    print("ZEL4-VULKAN-END failures={d}\n", .{failures});
    if (failures == 0) print("ZEL4-VULKAN-OK\n", .{});
}

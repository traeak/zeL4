// SPDX-License-Identifier: BSD-2-Clause
//
// M16: Vulkan on the host's GPU, by commands that QEMU's virtio-gpu passes on
// (user/virtio, user/venus). It makes a context, has the host allocate memory for
// answers, which appears in a BAR of the device, and asks which version of Vulkan
// there is. Then it makes an instance and lists the GPUs. tools/gpu-check compares
// their IDs with those the host has. Then it submits something that is no command: the device says ok to it,
// and that context answers nothing any more; a new one does. From then on a fence
// may be reached or not (the renderer's process for the context has ended), so
// there the answer is waited for in the memory, for a second. The version differs
// between hosts and is checked, not printed; the GPUs are printed, and are the same for
// both kernels on one host. For QEMU only, with a renderer that has Venus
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
const caps = sel4.caps;
const t = sel4.types;
const Word = caps.Word;
const gpu = virtio.gpu;

pub const panic = rt.panic;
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
const Gpu = gpu.Gpu(queue_size);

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

/// The host's GPUs that Vulkan can use.
fn gpus(h: *Host) !void {
    const instance = 1;
    const ids = [_]u64{ 0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17 };
    var room: [64]u32 = undefined;

    var w = try Host.writer(&room);
    try w.instance(instance);
    var made: [venus.Instance.answer_words]u32 = undefined;
    try h.ask(&w, &made);
    try venus.Instance.read(&made, instance);
    print("an instance\n", .{});

    w = try Host.writer(&room);
    try w.devices(instance, &ids);
    var listed: [venus.Devices.answerWords(ids.len)]u32 = undefined;
    try h.ask(&w, &listed);
    const n = try venus.Devices.read(&listed, &ids);
    // tools/gpu-check reads these lines.
    print("GPUs: {d}\n", .{n});
    if (n == 0) fail("no GPU", .{});
    for (ids[0..n]) |id| {
        w = try Host.writer(&room);
        try w.properties(id);
        var answer: [venus.Properties.answer_words]u32 = undefined;
        try h.ask(&w, &answer);
        const p = try venus.Properties.read(&answer);
        print("  GPU {x:0>4}:{x:0>4} {s} \"{s}\"\n", .{ p.vendor, p.device, @tagName(p.kind), p.name() });
        if (p.version.major != 1 or p.version.minor < 1) fail("Vulkan {d}.{d}", .{ p.version.major, p.version.minor });
    }
}

var frames: [16]Word = undefined;

fn vulkan(dev: *mem.Device, vspace: *mem.VSpace, config: *Ecam, f: pci.Function) !void {
    var bar_room: [6]pci.Bar = undefined;
    const bars = try Bus.bars(config, f, &bar_room);
    const r = try virtio.find(config, f, bars) orelse return error.NotVirtio;
    const shared = try virtio.sharedMemory(config, f, bars, gpu.blob_memory) orelse return error.NoBlobMemory;
    print("  memory in a BAR for what the host allocates: {d} MiB\n", .{shared.len >> 20});
    if (shared.len < answers_len) return error.TooSmall;

    const uc = t.seL4_X86_Uncacheable;
    const device: virtio.Device = .{
        .common = @ptrCast(@alignCast(try dev.map(virtio.Regions.address(r.common, bars), r.common.len, t.seL4_AllRights, uc))),
        .notify = (try dev.map(virtio.Regions.address(r.notify, bars), r.notify.len, t.seL4_AllRights, uc))[0..r.notify.len],
        .notify_step = r.notify_step,
    };
    // It is the host's ordinary memory, cached there.
    const answers = try dev.map(shared.address, answers_len, t.seL4_AllRights, t.seL4_X86_WriteBack);

    var bits: [1]u64 = undefined;
    var pool: dma.Pool = try .init(vspace, 16, 0x5000_2000_0000, &bits, &frames);
    const memory = try pool.alloc(gpu.bytes(queue_size), .{ .space = null }, .both);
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

    try gpus(&h);

    // No such command.
    const s = try h.submit(&.{ 999, 0 }, .memory);
    print("what is no command: {s}\n", .{@tagName(s)});
    if (try h.version(.memory, 1) != null) fail("the context goes on", .{}) else print("  no answer\n", .{});
    try h.end();

    try h.begin("another context");
    checkVersion(try h.version(.fence, 10));
    try h.end();
    try device.reset();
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

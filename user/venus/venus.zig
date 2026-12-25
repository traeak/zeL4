// SPDX-License-Identifier: BSD-2-Clause
//
// Vulkan commands as QEMU's virtio-gpu passes them on to the host's renderer, a
// protocol called Venus (M16). Written by hand for the commands that are used
// here, from the names and members of the Vulkan specification and from what the
// renderer accepts (wire format 1; tools/venus-check looks for that).
//
// All is in words of 32 bits, the lowest byte first. A command is its number, flags
// (1: with an answer), and its parameters in order. Numbers of 64 bits and sizes
// have two words, the lower one first. A pointer is a size, 0 or 1, and then what it
// points to, if that goes this way. An answer has the number of the command, its
// result if Vulkan gives one, and what it gives back.
//
// Vulkan's objects go by numbers that this side chooses, other than 0, each once in
// a context.
//
// Pure, with host tests. An answer is memory the host can write: it is to be copied
// before it is read here.

const std = @import("std");

/// The kind of context this is for.
pub const kind = 4;

/// The commands' numbers.
pub const number = struct {
    pub const create_instance = 0;
    pub const enumerate_physical_devices = 2;
    pub const get_physical_device_properties = 6;
    pub const get_physical_device_queue_family_properties = 7;
    pub const get_physical_device_memory_properties = 8;
    pub const create_device = 11;
    pub const queue_submit = 18;
    pub const allocate_memory = 21;
    pub const bind_buffer_memory = 28;
    pub const get_buffer_memory_requirements = 30;
    pub const create_fence = 35;
    pub const reset_fences = 37;
    pub const get_fence_status = 38;
    pub const create_buffer = 50;
    pub const create_command_pool = 85;
    pub const allocate_command_buffers = 88;
    pub const begin_command_buffer = 90;
    pub const end_command_buffer = 91;
    pub const cmd_fill_buffer = 118;
    pub const cmd_pipeline_barrier = 126;
    pub const enumerate_instance_version = 137;
    pub const get_device_queue_2 = 155;
    pub const set_reply_command_stream = 178;
};

/// The structures' numbers. Each begins with its own and a pointer to more.
const structure = struct {
    const instance_create_info = 1;
    const device_queue_create_info = 2;
    const device_create_info = 3;
    const submit_info = 4;
    const memory_allocate_info = 5;
    const fence_create_info = 8;
    const buffer_create_info = 12;
    const command_pool_create_info = 39;
    const command_buffer_allocate_info = 40;
    const command_buffer_begin_info = 42;
    const memory_barrier = 46;
    const device_queue_info_2 = 1000145003;
    /// Venus's own.
    const device_queue_timeline_info = 1000384005;
};

pub const WriteError = error{NoRoom};

/// Puts commands in a buffer. One that does not fit leaves nothing.
pub const Writer = struct {
    buffer: []u32,
    len: usize = 0,

    pub fn words(w: *const Writer) []const u32 {
        return w.buffer[0..w.len];
    }

    fn put(w: *Writer, list: []const u32) WriteError!void {
        if (w.buffer.len - w.len < list.len) return error.NoRoom;
        @memcpy(w.buffer[w.len..][0..list.len], list);
        w.len += list.len;
    }

    /// Where answers go from here on, one behind the other: into a resource that
    /// the host has allocated.
    pub fn answersAt(w: *Writer, resource: u32, offset: u64, len: u64) WriteError!void {
        try w.put(&(.{ number.set_reply_command_stream, 0 } ++ long(1) ++ .{resource} ++ long(offset) ++ long(len)));
    }

    /// Which version of Vulkan the host has.
    pub fn version(w: *Writer) WriteError!void {
        try w.put(&(.{ number.enumerate_instance_version, 1 } ++ long(1)));
    }

    /// Make an instance of Vulkan 1.1, with no layers and no extensions. A context
    /// can have one.
    pub fn newInstance(w: *Writer, id: u64) WriteError!void {
        const info = .{ structure.instance_create_info, 0, 0, 0 } ++ // no more structures, no flags
            long(0) ++ // about the program: nothing, which stands for 1.1
            .{0} ++ long(0) ++ .{0} ++ long(0); // layers, extensions
        try w.put(&(.{ number.create_instance, 1 } ++ long(1) ++ info ++ long(0) ++ long(1) ++ long(id)));
    }

    /// Make an object of a device, or of a GPU, with no allocator of our own.
    fn create(w: *Writer, command: u32, of: u64, info: []const u32, id: u64) WriteError!void {
        const start = w.len;
        errdefer w.len = start;
        try w.put(&(.{ command, 1 } ++ long(of) ++ long(1)));
        try w.put(info);
        try w.put(&(long(0) ++ long(1) ++ long(id)));
    }

    /// Which GPUs there are. They get these numbers, in order.
    pub fn devices(w: *Writer, of_instance: u64, ids: []const u64) WriteError!void {
        const start = w.len;
        errdefer w.len = start;
        try w.put(&(.{ number.enumerate_physical_devices, 1 } ++ long(of_instance) ++ long(1) ++ .{@as(u32, @intCast(ids.len))} ++ long(ids.len)));
        for (ids) |id| try w.put(&long(id));
    }

    /// What a GPU is.
    pub fn properties(w: *Writer, device: u64) WriteError!void {
        try w.put(&(.{ number.get_physical_device_properties, 1 } ++ long(device) ++ long(1)));
    }

    /// The kinds of queues a GPU has, at most so many.
    pub fn queues(w: *Writer, gpu: u64, most: u32) WriteError!void {
        try w.put(&(.{ number.get_physical_device_queue_family_properties, 1 } ++ long(gpu) ++ long(1) ++ .{most} ++ long(most)));
    }

    /// The kinds of memory a GPU has.
    pub fn memories(w: *Writer, gpu: u64) WriteError!void {
        try w.put(&(.{ number.get_physical_device_memory_properties, 1 } ++ long(gpu) ++ long(1) ++ long(Memories.most) ++ long(Memories.most_heaps)));
    }

    /// Open a GPU, with one queue of this kind.
    pub fn newDevice(w: *Writer, gpu: u64, family: u32, id: u64) WriteError!void {
        const one: f32 = 1;
        const its_queue = .{ structure.device_queue_create_info, 0, 0, 0, family, 1 } ++ long(1) ++ .{@as(u32, @bitCast(one))};
        const info = .{ structure.device_create_info, 0, 0, 0, 1 } ++ long(1) ++ its_queue ++
            .{0} ++ long(0) ++ .{0} ++ long(0) ++ long(0); // layers, extensions, features
        try w.create(number.create_device, gpu, &info, id);
    }

    /// The queue of a device. A submission to virtio-gpu could wait for it as line 1
    /// of the context; the renderer wants to have a number for that.
    pub fn getQueue(w: *Writer, of_device: u64, family: u32, id: u64) WriteError!void {
        const line = .{ structure.device_queue_timeline_info, 0, 0, 1 };
        const info = .{structure.device_queue_info_2} ++ long(1) ++ line ++ .{ 0, family, 0 };
        try w.put(&(.{ number.get_device_queue_2, 1 } ++ long(of_device) ++ long(1) ++ info ++ long(1) ++ long(id)));
    }

    /// A buffer that commands can write to, without memory.
    pub fn newBuffer(w: *Writer, of_device: u64, len: u64, id: u64) WriteError!void {
        const copies_to = 2;
        const info = .{ structure.buffer_create_info, 0, 0, 0 } ++ long(len) ++ .{ copies_to, 0, 0 } ++ long(0);
        try w.create(number.create_buffer, of_device, &info, id);
    }

    /// What memory a buffer needs.
    pub fn requirements(w: *Writer, of_device: u64, buffer: u64) WriteError!void {
        try w.put(&(.{ number.get_buffer_memory_requirements, 1 } ++ long(of_device) ++ long(buffer) ++ long(1)));
    }

    /// Memory of a kind. If the processor can see that kind, the renderer makes it so
    /// that virtio-gpu can allocate a resource of it.
    pub fn newMemory(w: *Writer, of_device: u64, len: u64, of_kind: u32, id: u64) WriteError!void {
        try w.create(number.allocate_memory, of_device, &(.{ structure.memory_allocate_info, 0, 0 } ++ long(len) ++ .{of_kind}), id);
    }

    /// Give a buffer its memory.
    pub fn bind(w: *Writer, of_device: u64, buffer: u64, to_memory: u64) WriteError!void {
        try w.put(&(.{ number.bind_buffer_memory, 1 } ++ long(of_device) ++ long(buffer) ++ long(to_memory) ++ long(0)));
    }

    /// Where lists of commands for queues of a kind come from. They can be written
    /// again.
    pub fn newPool(w: *Writer, of_device: u64, family: u32, id: u64) WriteError!void {
        const written_again = 2;
        try w.create(number.create_command_pool, of_device, &.{ structure.command_pool_create_info, 0, 0, written_again, family }, id);
    }

    /// A list of commands.
    pub fn newList(w: *Writer, of_device: u64, from_pool: u64, id: u64) WriteError!void {
        const info = .{ structure.command_buffer_allocate_info, 0, 0 } ++ long(from_pool) ++ .{ 0, 1 };
        try w.put(&(.{ number.allocate_command_buffers, 1 } ++ long(of_device) ++ long(1) ++ info ++ long(1) ++ long(id)));
    }

    /// Start to write a list, which is submitted once.
    pub fn begin(w: *Writer, to_list: u64) WriteError!void {
        const once = 1;
        try w.put(&(.{ number.begin_command_buffer, 1 } ++ long(to_list) ++ long(1) ++ .{ structure.command_buffer_begin_info, 0, 0, once } ++ long(0)));
    }

    /// In a list: fill a part of a buffer with a word. No answer.
    pub fn fill(w: *Writer, to_list: u64, buffer: u64, offset: u64, len: u64, word: u32) WriteError!void {
        try w.put(&(.{ number.cmd_fill_buffer, 0 } ++ long(to_list) ++ long(buffer) ++ long(offset) ++ long(len) ++ .{word}));
    }

    /// In a list: what was written before is for the processor to read, when the fence
    /// is reached. No answer.
    pub fn forProcessor(w: *Writer, to_list: u64) WriteError!void {
        const transfer = 0x1000;
        const processor = 0x4000;
        const written = 0x1000;
        const read = 0x2000;
        try w.put(&(.{ number.cmd_pipeline_barrier, 0 } ++ long(to_list) ++ .{ transfer, processor, 0 } ++
            .{1} ++ long(1) ++ .{ structure.memory_barrier, 0, 0, written, read } ++
            .{0} ++ long(0) ++ .{0} ++ long(0))); // for buffers and for images
    }

    pub fn end(w: *Writer, to_list: u64) WriteError!void {
        try w.put(&(.{ number.end_command_buffer, 1 } ++ long(to_list)));
    }

    /// A fence that is not reached.
    pub fn newFence(w: *Writer, of_device: u64, id: u64) WriteError!void {
        try w.create(number.create_fence, of_device, &.{ structure.fence_create_info, 0, 0, 0 }, id);
    }

    /// Have the GPU do a list. The fence is reached when it has.
    pub fn submit(w: *Writer, to_queue: u64, the_list: u64, then_fence: u64) WriteError!void {
        const info = .{ structure.submit_info, 0, 0 } ++ .{0} ++ long(0) ++ long(0) ++ // waits for nothing
            .{1} ++ long(1) ++ long(the_list) ++ .{0} ++ long(0);
        try w.put(&(.{ number.queue_submit, 1 } ++ long(to_queue) ++ .{1} ++ long(1) ++ info ++ long(then_fence)));
    }

    /// Whether a fence is reached.
    pub fn reached(w: *Writer, of_device: u64, the_fence: u64) WriteError!void {
        try w.put(&(.{ number.get_fence_status, 1 } ++ long(of_device) ++ long(the_fence)));
    }

    /// Use a fence again.
    pub fn reset(w: *Writer, of_device: u64, the_fence: u64) WriteError!void {
        try w.put(&(.{ number.reset_fences, 1 } ++ long(of_device) ++ .{1} ++ long(1) ++ long(the_fence)));
    }

    /// Any words, for tests.
    pub fn other(w: *Writer, list: []const u32) WriteError!void {
        try w.put(list);
    }
};

fn long(x: u64) [2]u32 {
    return .{ @truncate(x), @intCast(x >> 32) };
}

pub const ReadError = error{
    /// It ends before it is complete.
    CutShort,
    /// Not the answer to that command.
    OtherAnswer,
    /// Vulkan said no.
    Refused,
    /// It does not have what was asked for.
    Missing,
};

pub const Version = struct {
    major: u7,
    minor: u10,
    patch: u12,

    /// How many words of an answer it takes.
    pub const answer_words = 5;

    pub fn read(answer: []const u32) ReadError!Version {
        var r: Reader = .{ .rest = answer };
        try r.answerTo(number.enumerate_instance_version);
        if (try r.word() != 0) return error.Refused;
        try r.expect(1);
        return .from(try r.word());
    }

    fn from(v: u32) Version {
        return .{ .major = @truncate(v >> 22), .minor = @truncate(v >> 12), .patch = @truncate(v) };
    }
};

/// Takes an answer apart from the front.
const Reader = struct {
    rest: []const u32,

    fn take(r: *Reader, n: usize) ReadError![]const u32 {
        if (r.rest.len < n) return error.CutShort;
        defer r.rest = r.rest[n..];
        return r.rest[0..n];
    }

    fn word(r: *Reader) ReadError!u32 {
        return (try r.take(1))[0];
    }

    fn longWord(r: *Reader) ReadError!u64 {
        const two = try r.take(2);
        return @as(u64, two[1]) << 32 | two[0];
    }

    fn answerTo(r: *Reader, command: u32) ReadError!void {
        if (try r.word() != command) return error.OtherAnswer;
    }

    /// A number of 64 bits, such as a size, that can only be this one.
    fn expect(r: *Reader, x: u64) ReadError!void {
        if (!std.mem.eql(u32, try r.take(2), &long(x))) return error.Missing;
    }
};

/// The answer to a command that makes an object with this number.
pub const made_words = 6;
pub fn made(answer: []const u32, command: u32, id: u64) ReadError!void {
    var r: Reader = .{ .rest = answer };
    try r.answerTo(command);
    if (try r.word() != 0) return error.Refused;
    try r.expect(1);
    try r.expect(id);
}

/// The answer to `getQueue`, which can't be refused.
pub const queue_words = 5;
pub fn gotQueue(answer: []const u32, id: u64) ReadError!void {
    var r: Reader = .{ .rest = answer };
    try r.answerTo(number.get_device_queue_2);
    try r.expect(1);
    try r.expect(id);
}

/// The answer to a command that gives nothing back.
pub const done_words = 2;
pub fn done(answer: []const u32, command: u32) ReadError!void {
    var r: Reader = .{ .rest = answer };
    try r.answerTo(command);
    if (try r.word() != 0) return error.Refused;
}

/// The answer to `reached`.
pub const reached_words = 2;
pub fn isReached(answer: []const u32) ReadError!bool {
    var r: Reader = .{ .rest = answer };
    try r.answerTo(number.get_fence_status);
    return switch (try r.word()) {
        0 => true,
        1 => false,
        else => error.Refused,
    };
}

/// The answer to `queues`.
pub const Queues = struct {
    pub fn answerWords(most: usize) usize {
        return 6 + 6 * most;
    }

    /// The first kind that can copy, if there is one.
    pub fn read(answer: []const u32, most: u32) ReadError!?u32 {
        // Queues for pictures or for computing can copy too, whether they say so or not.
        const pictures = 1;
        const computing = 2;
        const copies = 4;
        var r: Reader = .{ .rest = answer };
        try r.answerTo(number.get_physical_device_queue_family_properties);
        try r.expect(1);
        const n = try r.word();
        if (most < n) return error.Missing;
        try r.expect(n);
        for (0..n) |i| {
            const family = try r.take(6);
            if (family[0] & (@as(u32, pictures) | computing | copies) != 0 and family[1] != 0) return @intCast(i);
        }
        return null;
    }
};

/// The answer to `requirements`.
pub const Requirements = struct {
    len: u64,
    alignment: u64,
    /// A bit for each kind of memory that will do.
    kinds: u32,

    pub const answer_words = 8;

    pub fn read(answer: []const u32) ReadError!Requirements {
        var r: Reader = .{ .rest = answer };
        try r.answerTo(number.get_buffer_memory_requirements);
        try r.expect(1);
        return .{ .len = try r.longWord(), .alignment = try r.longWord(), .kinds = try r.word() };
    }
};

/// The answer to `memories`.
pub const Memories = struct {
    const most = 32;
    const most_heaps = 16;
    pub const answer_words = 1 + 2 + 1 + 2 + 2 * most + 1 + 2 + 3 * most_heaps;

    /// The first of these kinds that the processor can see, through its cache, and
    /// where neither side has to do something for the other to see what it wrote.
    pub fn read(answer: []const u32, kinds: u32) ReadError!?u32 {
        const visible = 2;
        const coherent = 4;
        const cached = 8;
        const all: u32 = visible | coherent | cached;
        var r: Reader = .{ .rest = answer };
        try r.answerTo(number.get_physical_device_memory_properties);
        try r.expect(1);
        const n = try r.word();
        if (most < n) return error.Missing;
        try r.expect(most);
        const list = try r.take(2 * most);
        if (most_heaps < try r.word()) return error.Missing;
        try r.expect(most_heaps);
        _ = try r.take(3 * most_heaps);
        for (0..n) |i| {
            if (kinds >> @intCast(i) & 1 != 0 and list[2 * i] & all == all) return @intCast(i);
        }
        return null;
    }
};

/// The answer to `devices`.
pub const Devices = struct {
    pub fn answerWords(asked: usize) usize {
        return 7 + 2 * asked;
    }

    /// How many of these there are. If there are more GPUs than were asked for, it is
    /// all of them.
    pub fn read(answer: []const u32, ids: []const u64) ReadError!usize {
        const incomplete = 5;
        var r: Reader = .{ .rest = answer };
        try r.answerTo(number.enumerate_physical_devices);
        const result = try r.word();
        if (result != 0 and result != incomplete) return error.Refused;
        try r.expect(1);
        const n = try r.word();
        if (ids.len < n) return error.Missing;
        try r.expect(n);
        for (ids[0..n]) |id| try r.expect(id);
        return n;
    }
};

/// What a GPU is: the answer to `properties`.
pub const Properties = struct {
    version: Version,
    /// Those of PCI, for a GPU on PCI. Others have a number over 0xffff.
    vendor: u32,
    device: u32,
    kind: Kind,
    name_room: [name_bytes]u8,
    name_len: usize,

    pub const Kind = enum { other, integrated, discrete, virtual, processor };

    const name_bytes = 256;
    const uuid_bytes = 16;
    /// The limits, which are not read, and five words that are yes or no.
    const limits_words = 135;
    const flags_words = 5;
    pub const answer_words = 1 + 2 + 5 + (2 + name_bytes / 4) + (2 + uuid_bytes / 4) + limits_words + flags_words;

    pub fn read(answer: []const u32) ReadError!Properties {
        var r: Reader = .{ .rest = answer };
        try r.answerTo(number.get_physical_device_properties);
        try r.expect(1);
        const version: Version = .from(try r.word());
        _ = try r.word(); // the driver's version, each in its own way
        const vendor = try r.word();
        const device = try r.word();
        const what = try r.word();
        if (@typeInfo(Kind).@"enum".field_names.len <= what) return error.Missing;
        try r.expect(name_bytes);
        var p: Properties = .{ .version = version, .vendor = vendor, .device = device, .kind = @fromBackingInt(@as(@typeInfo(Kind).@"enum".tag_type, @intCast(what))), .name_room = undefined, .name_len = 0 };
        for (try r.take(name_bytes / 4), 0..) |w, i| std.mem.writeInt(u32, p.name_room[4 * i ..][0..4], w, .little);
        p.name_len = std.mem.indexOfScalar(u8, &p.name_room, 0) orelse return error.Missing;
        // It is to be printed.
        for (p.name_room[0..p.name_len]) |*c| if (c.* < ' ' or 0x7e < c.*) {
            c.* = '?';
        };
        try r.expect(uuid_bytes);
        _ = try r.take(uuid_bytes / 4 + limits_words);
        // Were the limits longer or shorter, something else would be here.
        for (try r.take(flags_words)) |w| if (1 < w) return error.Missing;
        return p;
    }

    pub fn name(p: *const Properties) []const u8 {
        return p.name_room[0..p.name_len];
    }
};

// ---- host tests ----

const expectEqual = std.testing.expectEqual;
const expectEqualSlices = std.testing.expectEqualSlices;
const expectError = std.testing.expectError;

test "commands" {
    var room: [13]u32 = undefined;
    var w: Writer = .{ .buffer = &room };
    try w.answersAt(7, 0x1_0000_1000, 0x2_0000_0100);
    try expectEqualSlices(u32, &.{ 178, 0, 1, 0, 7, 0x1000, 1, 0x100, 2 }, w.words());
    try w.version();
    try expectEqualSlices(u32, &.{ 137, 1, 1, 0 }, w.words()[9..]);
    try expectError(error.NoRoom, w.version());
    try expectError(error.NoRoom, w.other(&.{0}));
    try expectEqual(13, w.words().len);
    // One that fits only in part leaves nothing.
    var small: Writer = .{ .buffer = room[0..8] };
    try expectError(error.NoRoom, small.answersAt(1, 0, 0));
    try expectEqual(0, small.words().len);
}

test "commands for an instance" {
    var room: [64]u32 = undefined;
    var w: Writer = .{ .buffer = &room };
    try w.newInstance(0x5_0000_0001);
    // Its number, with an answer; the information is there: its structure's number,
    // no other structure, no flags, nothing about the program, no layers and no
    // extensions; no allocator; and room for the instance, with its number.
    try expectEqualSlices(u32, &.{ 0, 1, 1, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 1, 5 }, w.words());
    w.len = 0;
    try w.devices(1, &.{ 0x10, 0x2_0000_0011 });
    try expectEqualSlices(u32, &.{ 2, 1, 1, 0, 1, 0, 2, 2, 0, 0x10, 0, 0x11, 2 }, w.words());
    w.len = 0;
    try w.properties(0x3_0000_0010);
    try expectEqualSlices(u32, &.{ 6, 1, 0x10, 3, 1, 0 }, w.words());
    // One that fits only in part leaves nothing.
    var small: Writer = .{ .buffer = room[0..12] };
    try expectError(error.NoRoom, small.devices(1, &.{ 1, 2 }));
    try expectEqual(0, small.words().len);
}

test "the instance" {
    const good = [_]u32{ 0, 0, 1, 0, 7, 2 };
    const id = 0x2_0000_0007;
    try made(&good, 0, id);
    try expectEqual(good.len, made_words);
    for (0..good.len) |n| try expectError(error.CutShort, made(good[0..n], 0, id));
    try expectError(error.Missing, made(&good, 0, 7));
    try expectError(error.OtherAnswer, made(&.{ 1, 0, 1, 0, 7, 2 }, 0, id));
    try expectError(error.Refused, made(&.{ 0, 0xffff_fffd, 1, 0, 7, 2 }, 0, id));
    try expectError(error.Missing, made(&.{ 0, 0, 0, 0, 7, 2 }, 0, id));
}

test "commands for a device" {
    var room: [14 * 48]u32 = undefined;
    // Each with the words it has to have. IDs have a high half too.
    const gpu = 0x1_0000_0010;
    const dev = 0x2_0000_0020;
    const Case = struct { []const u32, WriteError!void };
    var w: [14]Writer = undefined;
    for (&w, 0..) |*x, i| x.* = .{ .buffer = room[i * 48 ..][0..48] };
    const cases = [_]Case{
        .{ &.{ 7, 1, 0x10, 1, 1, 0, 3, 3, 0 }, w[0].queues(gpu, 3) },
        .{ &.{ 8, 1, 0x10, 1, 1, 0, 32, 0, 16, 0 }, w[1].memories(gpu) },
        // One kind of queue, one of it with priority 1.0; no layers, extensions, features.
        .{ &.{ 11, 1, 0x10, 1, 1, 0, 3, 0, 0, 0, 1, 1, 0, 2, 0, 0, 0, 5, 1, 1, 0, 0x3f80_0000, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0x20, 2 }, w[2].newDevice(gpu, 5, dev) },
        .{ &.{ 155, 1, 0x20, 2, 1, 0, 1000145003, 1, 0, 1000384005, 0, 0, 1, 0, 5, 0, 1, 0, 0x30, 3 }, w[3].getQueue(dev, 5, 0x3_0000_0030) },
        .{ &.{ 50, 1, 0x20, 2, 1, 0, 12, 0, 0, 0, 0x1000, 9, 2, 0, 0, 0, 0, 0, 0, 1, 0, 0x40, 4 }, w[4].newBuffer(dev, 0x9_0000_1000, 0x4_0000_0040) },
        .{ &.{ 30, 1, 0x20, 2, 0x40, 4, 1, 0 }, w[5].requirements(dev, 0x4_0000_0040) },
        .{ &.{ 21, 1, 0x20, 2, 1, 0, 5, 0, 0, 0x1000, 9, 6, 0, 0, 1, 0, 0x50, 5 }, w[6].newMemory(dev, 0x9_0000_1000, 6, 0x5_0000_0050) },
        .{ &.{ 28, 1, 0x20, 2, 0x40, 4, 0x50, 5, 0, 0 }, w[7].bind(dev, 0x4_0000_0040, 0x5_0000_0050) },
        .{ &.{ 85, 1, 0x20, 2, 1, 0, 39, 0, 0, 2, 5, 0, 0, 1, 0, 0x60, 6 }, w[8].newPool(dev, 5, 0x6_0000_0060) },
        .{ &.{ 88, 1, 0x20, 2, 1, 0, 40, 0, 0, 0x60, 6, 0, 1, 1, 0, 0x70, 7 }, w[9].newList(dev, 0x6_0000_0060, 0x7_0000_0070) },
        .{ &.{ 35, 1, 0x20, 2, 1, 0, 8, 0, 0, 0, 0, 0, 1, 0, 0x80, 8 }, w[10].newFence(dev, 0x8_0000_0080) },
        .{ &.{ 18, 1, 0x30, 3, 1, 1, 0, 4, 0, 0, 0, 0, 0, 0, 0, 1, 1, 0, 0x70, 7, 0, 0, 0, 0x80, 8 }, w[11].submit(0x3_0000_0030, 0x7_0000_0070, 0x8_0000_0080) },
        .{ &.{ 38, 1, 0x20, 2, 0x80, 8 }, w[12].reached(dev, 0x8_0000_0080) },
        .{ &.{ 37, 1, 0x20, 2, 1, 1, 0, 0x80, 8 }, w[13].reset(dev, 0x8_0000_0080) },
    };
    for (cases, w[0..cases.len]) |c, *x| {
        try c[1];
        try expectEqualSlices(u32, c[0], x.words());
    }
    // One that fits only in part leaves nothing.
    var small: Writer = .{ .buffer = room[0..15] };
    try expectError(error.NoRoom, small.newFence(dev, 1));
    try expectEqual(0, small.words().len);
}

test "a list" {
    var room: [64]u32 = undefined;
    var w: Writer = .{ .buffer = &room };
    const id = 0x7_0000_0070;
    try w.begin(id);
    try expectEqualSlices(u32, &.{ 90, 1, 0x70, 7, 1, 0, 42, 0, 0, 1, 0, 0 }, w.words());
    w.len = 0;
    try w.fill(id, 0x4_0000_0040, 0x1_0000_2000, 0x2_0000_3000, 0xcafe);
    try expectEqualSlices(u32, &.{ 118, 0, 0x70, 7, 0x40, 4, 0x2000, 1, 0x3000, 2, 0xcafe }, w.words());
    w.len = 0;
    try w.forProcessor(id);
    try expectEqualSlices(u32, &.{ 126, 0, 0x70, 7, 0x1000, 0x4000, 0, 1, 1, 0, 46, 0, 0, 0x1000, 0x2000, 0, 0, 0, 0, 0, 0 }, w.words());
    w.len = 0;
    try w.end(id);
    try expectEqualSlices(u32, &.{ 91, 1, 0x70, 7 }, w.words());
}

test "answers of a device" {
    const id = 0x3_0000_0030;
    try gotQueue(&.{ 155, 1, 0, 0x30, 3 }, id);
    try expectError(error.OtherAnswer, gotQueue(&.{ 154, 1, 0, 0x30, 3 }, id));
    try expectError(error.Missing, gotQueue(&.{ 155, 0, 0, 0x30, 3 }, id));
    try expectError(error.Missing, gotQueue(&.{ 155, 1, 0, 0x30, 0 }, id));
    try expectError(error.CutShort, gotQueue(&.{ 155, 1, 0, 0x30 }, id));

    try done(&.{ 18, 0 }, 18);
    try expectError(error.Refused, done(&.{ 18, 1 }, 18));
    try expectError(error.OtherAnswer, done(&.{ 28, 0 }, 18));
    try expectError(error.CutShort, done(&.{18}, 18));

    try expectEqual(true, try isReached(&.{ 38, 0 }));
    try expectEqual(false, try isReached(&.{ 38, 1 }));
    // The GPU was lost.
    try expectError(error.Refused, isReached(&.{ 38, 0xffff_fffc }));
    try expectError(error.OtherAnswer, isReached(&.{ 37, 0 }));
    try expectError(error.CutShort, isReached(&.{38}));

    const needs = [_]u32{ 30, 1, 0, 0x1000, 2, 0x100, 3, 0x81 };
    try expectEqual(needs.len, Requirements.answer_words);
    try expectEqual(Requirements{ .len = 0x2_0000_1000, .alignment = 0x3_0000_0100, .kinds = 0x81 }, try Requirements.read(&needs));
    for (0..needs.len) |n| try expectError(error.CutShort, Requirements.read(needs[0..n]));
    try expectError(error.OtherAnswer, Requirements.read(&.{ 28, 1, 0, 0, 0, 0, 0, 0 }));
    try expectError(error.Missing, Requirements.read(&.{ 30, 0, 0, 0, 0, 0, 0, 0 }));
}

test "kinds of queues" {
    // Video only, one without queues, and one for computing.
    const good = [_]u32{ 7, 1, 0, 3, 3, 0 } ++ [_]u32{ 0x20, 1, 0, 1, 1, 1 } ++ [_]u32{ 1, 0, 0, 1, 1, 1 } ++ [_]u32{ 2, 4, 64, 1, 1, 1 };
    try expectEqual(good.len, Queues.answerWords(3));
    try expectEqual(2, try Queues.read(&good, 3));
    try expectEqual(2, try Queues.read(&good, 16));
    for (0..good.len) |n| try expectError(error.CutShort, Queues.read(good[0..n], 3));
    var none = good;
    none[18] = 0x20;
    try expectEqual(null, try Queues.read(&none, 3));
    try expectError(error.Missing, Queues.read(&good, 2));
    for ([_]struct { usize, u32, ReadError }{ .{ 0, 8, error.OtherAnswer }, .{ 1, 0, error.Missing }, .{ 4, 2, error.Missing } }) |b| {
        var a = good;
        a[b[0]] = b[1];
        try expectError(b[2], Queues.read(&a, 3));
    }
}

test "kinds of memory" {
    var good: [Memories.answer_words]u32 = @splat(0);
    @memcpy(good[0..6], &[_]u32{ 8, 1, 0, 4, 32, 0 });
    // The GPU's own; seen, but not through the cache; with it but not coherent; all.
    for ([_]u32{ 1, 6, 0xa, 0xe, 0xe }, 0..) |flags, i| good[6 + 2 * i] = flags;
    @memcpy(good[70..73], &[_]u32{ 2, 16, 0 });
    try expectEqual(3, try Memories.read(&good, 0xffff_ffff));
    // Not one that will do, and one behind the last.
    try expectEqual(null, try Memories.read(&good, 0xffff_fff7));
    for (0..good.len) |n| try expectError(error.CutShort, Memories.read(good[0..n], 0xffff_ffff));
    for ([_]struct { usize, u32, ReadError }{ .{ 0, 7, error.OtherAnswer }, .{ 1, 0, error.Missing }, .{ 3, 33, error.Missing }, .{ 4, 31, error.Missing }, .{ 70, 17, error.Missing }, .{ 71, 15, error.Missing } }) |b| {
        var a = good;
        a[b[0]] = b[1];
        try expectError(b[2], Memories.read(&a, 0xffff_ffff));
    }
}

test "the GPUs" {
    const ids = [_]u64{ 0x10, 0x11, 0x12 };
    const good = [_]u32{ 2, 0, 1, 0, 2, 2, 0, 0x10, 0, 0x11, 0 };
    try expectEqual(good.len, Devices.answerWords(2));
    try expectEqual(2, try Devices.read(&good, &ids));
    // More than were asked for.
    var more = good;
    more[1] = 5;
    try expectEqual(2, try Devices.read(&more, ids[0..2]));
    for (0..good.len) |n| try expectError(error.CutShort, Devices.read(good[0..n], &ids));
    // None.
    try expectEqual(0, try Devices.read(&.{ 2, 0, 1, 0, 0, 0, 0 }, &ids));
    // More than there is room for, another number of numbers, another GPU.
    try expectError(error.Missing, Devices.read(&good, ids[0..1]));
    const Bad = struct { usize, u32, ReadError };
    for ([_]Bad{
        .{ 0, 6, error.OtherAnswer },
        .{ 1, 0xffff_ffff, error.Refused },
        .{ 1, 1, error.Refused },
        .{ 2, 0, error.Missing },
        .{ 4, 3, error.Missing },
        .{ 4, 0xffff_ffff, error.Missing },
        .{ 5, 1, error.Missing },
        .{ 6, 1, error.Missing },
        .{ 9, 0x12, error.Missing },
        .{ 10, 1, error.Missing },
    }) |b| {
        var a = good;
        a[b[0]] = b[1];
        try expectError(b[2], Devices.read(&a, &ids));
    }
}

test "what a GPU is" {
    var good: [Properties.answer_words]u32 = @splat(0x4000);
    @memcpy(good[0..10], &[_]u32{ 6, 1, 0, 1 << 22 | 4 << 12 | 9, 77, 0x1002, 0x743f, 2, 256, 0 });
    @memset(good[10..74], 0);
    good[10] = std.mem.readInt(u32, "A \nB", .little);
    good[11] = 'C';
    @memcpy(good[74..76], &[_]u32{ 16, 0 });
    @memcpy(good[good.len - 5 ..], &[_]u32{ 1, 0, 1, 0, 1 });
    const p = try Properties.read(&good);
    try expectEqual(Version{ .major = 1, .minor = 4, .patch = 9 }, p.version);
    try expectEqual(0x1002, p.vendor);
    try expectEqual(0x743f, p.device);
    try expectEqual(.discrete, p.kind);
    try std.testing.expectEqualStrings("A ?BC", p.name());
    for (0..good.len) |n| try expectError(error.CutShort, Properties.read(good[0..n]));
    const Bad = struct { usize, u32, ReadError };
    for ([_]Bad{
        .{ 0, 2, error.OtherAnswer },
        .{ 1, 0, error.Missing },
        .{ 7, 5, error.Missing },
        .{ 7, 0xffff_ffff, error.Missing },
        .{ 8, 255, error.Missing },
        .{ 74, 17, error.Missing },
        .{ good.len - 5, 2, error.Missing },
        .{ good.len - 1, 2, error.Missing },
    }) |b| {
        var a = good;
        a[b[0]] = b[1];
        try expectError(b[2], Properties.read(&a));
    }
    // A name without an end.
    @memset(good[10..74], 0x4141_4141);
    try expectError(error.Missing, Properties.read(&good));
}

test "the version" {
    const good = [_]u32{ 137, 0, 1, 0, 1 << 22 | 4 << 12 | 308 };
    try expectEqual(Version{ .major = 1, .minor = 4, .patch = 308 }, try Version.read(&good));
    for (0..good.len) |n| try expectError(error.CutShort, Version.read(good[0..n]));
    const Bad = struct { usize, u32, ReadError };
    for ([_]Bad{
        .{ 0, 178, error.OtherAnswer },
        .{ 0, 0xa5a5_a5a5, error.OtherAnswer },
        .{ 1, 0xffff_ffff, error.Refused },
        .{ 1, 1, error.Refused },
        .{ 2, 0, error.Missing },
        .{ 3, 1, error.Missing },
    }) |b| {
        var a = good;
        a[b[0]] = b[1];
        try expectError(b[2], Version.read(&a));
    }
}

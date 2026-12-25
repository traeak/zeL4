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

const number = struct {
    const create_instance = 0;
    const enumerate_physical_devices = 2;
    const get_physical_device_properties = 6;
    const enumerate_instance_version = 137;
    const set_reply_command_stream = 178;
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
    pub fn instance(w: *Writer, id: u64) WriteError!void {
        const structure = 1;
        const info = .{ structure, 0, 0, 0 } ++ // no more structures, no flags
            long(0) ++ // about the program: nothing, which stands for 1.1
            .{0} ++ long(0) ++ .{0} ++ long(0); // layers, extensions
        try w.put(&(.{ number.create_instance, 1 } ++ long(1) ++ info ++ long(0) ++ long(1) ++ long(id)));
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

    fn answerTo(r: *Reader, command: u32) ReadError!void {
        if (try r.word() != command) return error.OtherAnswer;
    }

    /// A number of 64 bits, such as a size, that can only be this one.
    fn expect(r: *Reader, x: u64) ReadError!void {
        if (!std.mem.eql(u32, try r.take(2), &long(x))) return error.Missing;
    }
};

/// The answer to `instance`.
pub const Instance = struct {
    pub const answer_words = 6;

    pub fn read(answer: []const u32, id: u64) ReadError!void {
        var r: Reader = .{ .rest = answer };
        try r.answerTo(number.create_instance);
        if (try r.word() != 0) return error.Refused;
        try r.expect(1);
        try r.expect(id);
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
    try w.instance(0x5_0000_0001);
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
    try Instance.read(&good, 0x2_0000_0007);
    try expectEqual(good.len, Instance.answer_words);
    for (0..good.len) |n| try expectError(error.CutShort, Instance.read(good[0..n], 0x2_0000_0007));
    try expectError(error.Missing, Instance.read(&good, 7));
    try expectError(error.OtherAnswer, Instance.read(&.{ 1, 0, 1, 0, 7, 2 }, 0x2_0000_0007));
    try expectError(error.Refused, Instance.read(&.{ 0, 0xffff_fffd, 1, 0, 7, 2 }, 0x2_0000_0007));
    try expectError(error.Missing, Instance.read(&.{ 0, 0, 0, 0, 7, 2 }, 0x2_0000_0007));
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

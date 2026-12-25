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
// result, and what it gives back.
//
// Pure, with host tests. An answer is memory the host can write: it is to be copied
// before it is read here.

const std = @import("std");

/// The kind of context this is for.
pub const kind = 4;

const number = struct {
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
        if (answer.len == 0) return error.CutShort;
        if (answer[0] != number.enumerate_instance_version) return error.OtherAnswer;
        if (answer.len < 2) return error.CutShort;
        if (answer[1] != 0) return error.Refused;
        if (answer.len < 4) return error.CutShort;
        if (answer[2] != 1 or answer[3] != 0) return error.Missing;
        if (answer.len < answer_words) return error.CutShort;
        const v = answer[4];
        return .{ .major = @truncate(v >> 22), .minor = @truncate(v >> 12), .patch = @truncate(v) };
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

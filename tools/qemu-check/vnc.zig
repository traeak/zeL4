// SPDX-License-Identifier: BSD-2-Clause
//
// Read a screen of QEMU's through its VNC server: a client for the protocol of RFC 6143
// (RFB 3.8) that asks for whole pictures and nothing else. QEMU's own screendump has
// nothing to show of a display that draws with OpenGL (egl-headless).

const std = @import("std");
const Io = std.Io;

pub const Image = struct {
    width: usize,
    height: usize,
    /// Red, green and blue of each pixel, by rows from the top.
    rgb: []u8,
};

pub const Stream = struct {
    io: Io,
    stream: Io.net.Stream,
    deadline: Io.Timeout,

    pub fn read(s: *Stream, to: []u8) !void {
        var at: usize = 0;
        while (at < to.len) {
            var list = [_][]u8{to[at..]};
            const r = try s.io.operateTimeout(.{ .net_read = .{ .socket_handle = s.stream.socket.handle, .data = &list } }, s.deadline);
            const n = (try r.net_read).data_len;
            if (n == 0) return error.ConnectionClosed;
            at += n;
        }
    }

    pub fn write(s: *Stream, bytes: []const u8) !void {
        var w = s.stream.writer(s.io, &.{});
        try w.interface.writeAll(bytes);
    }
};

/// The client's side, on something that has `read` and `write` as Stream has them.
pub fn Client(comptime Connection: type) type {
    return struct {
        const Self = @This();

        connection: *Connection,
        width: u16,
        height: u16,

        pub fn init(c: *Connection) !Self {
            var version: [12]u8 = undefined;
            try c.read(&version);
            if (!std.mem.eql(u8, &version, "RFB 003.008\n")) return error.OtherVersion;
            try c.write(&version);
            // The kinds of login; 1 is none.
            var kinds: [255]u8 = undefined;
            const n = try number(c, u8);
            try c.read(kinds[0..n]);
            if (std.mem.indexOfScalar(u8, kinds[0..n], 1) == null) return error.WantsLogin;
            try c.write(&.{1});
            if (try number(c, u32) != 0) return error.Refused;
            // Others may look too.
            try c.write(&.{1});
            const width = try number(c, u16);
            const height = try number(c, u16);
            try skip(c, 16);
            try skip(c, try number(c, u32));
            if (width == 0 or height == 0) return error.NoScreen;
            // Pixels of 32 bits with blue in the lowest byte, then green and red; and
            // nothing but such pixels.
            try c.write(&.{ 0, 0, 0, 0, 32, 24, 0, 1, 0, 255, 0, 255, 0, 255, 16, 8, 0, 0, 0, 0 });
            try c.write(&.{ 2, 0, 0, 1, 0, 0, 0, 0 });
            return .{ .connection = c, .width = width, .height = height };
        }

        /// The whole screen as it is now. The server may send it in parts.
        pub fn picture(s: *Self, gpa: std.mem.Allocator) !Image {
            const c = s.connection;
            const all = @as(usize, s.width) * s.height;
            const rgb = try gpa.alloc(u8, 3 * all);
            const there = try gpa.alloc(bool, all);
            @memset(there, false);
            const row = try gpa.alloc(u8, 4 * @as(usize, s.width));
            try c.write(&.{ 3, 0, 0, 0, 0, 0, @truncate(s.width >> 8), @truncate(s.width), @truncate(s.height >> 8), @truncate(s.height) });
            var left = all;
            while (left != 0) switch (try number(c, u8)) {
                0 => {
                    try skip(c, 1);
                    for (0..try number(c, u16)) |_| {
                        const x: usize = try number(c, u16);
                        const y: usize = try number(c, u16);
                        const w: usize = try number(c, u16);
                        const h: usize = try number(c, u16);
                        if (try number(c, u32) != 0) return error.OtherEncoding;
                        if (s.width < x + w or s.height < y + h) return error.OutsideTheScreen;
                        for (0..h) |j| {
                            try c.read(row[0 .. 4 * w]);
                            for (0..w) |i| {
                                const at = (y + j) * s.width + x + i;
                                rgb[3 * at ..][0..3].* = .{ row[4 * i + 2], row[4 * i + 1], row[4 * i] };
                                left -= @intFromBool(!there[at]);
                                there[at] = true;
                            }
                        }
                    }
                },
                // A bell, and text for the clipboard.
                2 => {},
                3 => {
                    try skip(c, 3);
                    try skip(c, try number(c, u32));
                },
                else => return error.OtherMessage,
            };
            return .{ .width = s.width, .height = s.height, .rgb = rgb };
        }

        fn number(c: *Connection, comptime T: type) !T {
            var b: [@sizeOf(T)]u8 = undefined;
            try c.read(&b);
            return std.mem.readInt(T, &b, .big);
        }

        fn skip(c: *Connection, n: usize) !void {
            var room: [64]u8 = undefined;
            var left = n;
            while (left != 0) {
                const now = @min(left, room.len);
                try c.read(room[0..now]);
                left -= now;
            }
        }
    };
}

/// How often the screen has to look the same, one after the other, and the time between.
/// The server takes a picture that was there before it was asked for only when its clock
/// says so.
const times = 3;
const between_ms = 500;

/// The screen that the server at this socket shows, once it stays the same.
pub fn screen(io: Io, gpa: std.mem.Allocator, socket: []const u8, deadline: Io.Timeout) !Image {
    const address: Io.net.UnixAddress = try .init(socket);
    const stream = try address.connect(io);
    defer stream.close(io);
    var connection: Stream = .{ .io = io, .stream = stream, .deadline = deadline };
    var client: Client(Stream) = try .init(&connection);
    var last = try client.picture(gpa);
    var same: usize = 1;
    while (same < times) {
        try io.sleep(.fromMilliseconds(between_ms), .awake);
        const now = try client.picture(gpa);
        same = if (std.mem.eql(u8, now.rgb, last.rgb)) same + 1 else 1;
        last = now;
    }
    return last;
}

// ---- host tests ----

/// A server that has said everything already.
const Said = struct {
    bytes: []const u8,
    heard: [64]u8 = undefined,
    len: usize = 0,

    fn read(s: *Said, to: []u8) !void {
        if (s.bytes.len < to.len) return error.ConnectionClosed;
        @memcpy(to, s.bytes[0..to.len]);
        s.bytes = s.bytes[to.len..];
    }

    fn write(s: *Said, bytes: []const u8) !void {
        @memcpy(s.heard[s.len..][0..bytes.len], bytes);
        s.len += bytes.len;
    }
};

const hello = "RFB 003.008\n" ++ "\x02\x02\x01" ++ "\x00\x00\x00\x00" ++ "\x00\x03\x00\x02" ++ "0123456789abcdef" ++ "\x00\x00\x00\x04QEMU";

test "a picture in two parts, with other messages between" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var said: Said = .{
        .bytes = hello ++
            "\x00\x00\x00\x01" ++ "\x00\x01\x00\x00\x00\x02\x00\x02\x00\x00\x00\x00" ++ "abc.def.ghi.jkl." ++
            "\x02" ++ "\x03\x00\x00\x00\x00\x00\x00\x02hi" ++
            // The second part has a pixel of the first again.
            "\x00\x00\x00\x02" ++ "\x00\x00\x00\x00\x00\x02\x00\x01\x00\x00\x00\x00" ++ "mno.pqr." ++
            "\x00\x00\x00\x01\x00\x01\x00\x01\x00\x00\x00\x00" ++ "stu.",
    };
    var client: Client(Said) = try .init(&said);
    const got = try client.picture(arena.allocator());
    try std.testing.expectEqual(3, got.width);
    try std.testing.expectEqual(2, got.height);
    try std.testing.expectEqualStrings("onm" ++ "rqp" ++ "fed" ++ "uts" ++ "ihg" ++ "lkj", got.rgb);
    try std.testing.expectEqual(0, said.bytes.len);
    try std.testing.expectEqualStrings("\x03\x00\x00\x00\x00\x00\x00\x03\x00\x02", said.heard[said.len - 10 .. said.len]);
}

test "what is refused" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]struct { []const u8, anyerror }{
        .{ "RFB 003.003\n", error.OtherVersion },
        .{ "RFB 003.008\n\x01\x02", error.WantsLogin },
        .{ "RFB 003.008\n\x01\x01\x00\x00\x00\x01", error.Refused },
        .{ hello[0..25], error.ConnectionClosed },
        .{ hello[0..19] ++ "\x00\x00\x00\x02" ++ hello[23..], error.NoScreen },
    }) |c| {
        var said: Said = .{ .bytes = c[0] };
        try std.testing.expectError(c[1], Client(Said).init(&said));
    }
    for ([_]struct { []const u8, anyerror }{
        .{ "", error.ConnectionClosed },
        .{ "\x01", error.OtherMessage },
        .{ "\x00\x00\x00\x01" ++ "\x00\x00\x00\x00\x00\x01\x00\x01\x00\x00\x00\x01", error.OtherEncoding },
        .{ "\x00\x00\x00\x01" ++ "\x00\x02\x00\x00\x00\x02\x00\x01\x00\x00\x00\x00", error.OutsideTheScreen },
        .{ "\x00\x00\x00\x01" ++ "\x00\x00\x00\x01\x00\x01\x00\x02\x00\x00\x00\x00", error.OutsideTheScreen },
    }) |c| {
        const all = try std.mem.concat(arena.allocator(), u8, &.{ hello, c[0] });
        var said: Said = .{ .bytes = all };
        var client: Client(Said) = try .init(&said);
        try std.testing.expectError(c[1], client.picture(arena.allocator()));
    }
}

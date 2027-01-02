// SPDX-License-Identifier: BSD-2-Clause
//
// Files, as a client of the file service reads them (M22 step 2). If there is another
// service all of a sudden, which knows nothing of what is open, it is opened once more.

const std = @import("std");
const sel4 = @import("sel4");
pub const msgs = @import("protocol.zig");
const caps = sel4.caps;
const Word = caps.Word;

pub const Error = error{
    NotFound,
    NotAFolder,
    IsAFolder,
    NotOpen,
    Refused,
    ReadFailed,
    NoDisk,
    NoVolume,
    Damaged,
    /// There is no file service any more.
    Gone,
};

pub const Client = struct {
    /// The cap has to allow calls.
    ep: caps.Endpoint,
    /// Where the buffer is mapped.
    data: usize = msgs.buffer,

    /// The answer's words, behind the generation.
    fn call(c: Client, op: msgs.Op, words: usize, comptime n: usize) Error!struct { u64, [n]Word } {
        const m = c.ep.call(caps.message(@backingInt(op), words, 0));
        const status: msgs.Status = @fromBackingInt(m.get_label());
        switch (status) {
            .ok => {},
            .not_found => return error.NotFound,
            .not_a_folder => return error.NotAFolder,
            .is_a_folder => return error.IsAFolder,
            .not_open => return error.NotOpen,
            .refused => return error.Refused,
            .read_failed => return error.ReadFailed,
            .no_disk => return error.NoDisk,
            .no_volume => return error.NoVolume,
            .damaged => return error.Damaged,
            _ => return error.Gone,
        }
        if (m.get_length() != n + 1) return error.Gone;
        var got: [n]Word = undefined;
        for (&got, 1..) |*w, i| w.* = caps.getMR(i);
        return .{ caps.getMR(0), got };
    }

    pub fn buffer(c: Client) []const volatile u8 {
        return @as([*]const volatile u8, @ptrFromInt(c.data))[0..msgs.buffer_len];
    }

    pub fn about(c: Client) Error!struct { u64, msgs.About } {
        const names = @typeInfo(msgs.About).@"struct".field_names;
        const generation, const words = try c.call(.about, 0, names.len);
        var a: msgs.About = undefined;
        inline for (names, words) |name, w| @field(a, name) = w;
        return .{ generation, a };
    }

    /// The path has to remain where it is as long as the file is used.
    pub fn open(c: Client, at: u64, path: []const u8) Error!File {
        var f: File = .{ .client = c, .at = at, .path = path, .generation = undefined, .is_folder = undefined, .size = undefined };
        try f.openAgain();
        return f;
    }

    pub fn close(c: Client, at: u64) Error!void {
        caps.setMR(0, at);
        _ = try c.call(.close, 1, 0);
    }

    /// As it is asked, and nothing done about a service that doesn't know it.
    pub fn readOnce(c: Client, at: u64, generation: u64, offset: u64, len: u64) Error![]const volatile u8 {
        for ([_]Word{ at, generation, offset, len }, 0..) |w, i| caps.setMR(i, w);
        _, const words = try c.call(.read, 4, 1);
        if (msgs.buffer_len < words[0]) return error.Gone;
        return c.buffer()[0..@intCast(words[0])];
    }
};

pub const Listed = struct {
    /// Until the next call.
    name: []const volatile u8,
    is_folder: bool,
    size: u64,
    next: u64,
};

pub const File = struct {
    client: Client,
    at: u64,
    path: []const u8,
    generation: u64,
    is_folder: bool,
    size: u64,

    fn openAgain(f: *File) Error!void {
        if (msgs.most_path < f.path.len) return error.Refused;
        caps.setMR(0, f.at);
        caps.setMR(1, f.path.len);
        var words: usize = 2;
        var rest = f.path;
        while (rest.len != 0) : (words += 1) {
            var eight: [8]u8 = @splat(0);
            const n = @min(rest.len, 8);
            @memcpy(eight[0..n], rest[0..n]);
            caps.setMR(words, std.mem.readInt(u64, &eight, .little));
            rest = rest[n..];
        }
        f.generation, const got = try f.client.call(.open, words, 2);
        f.is_folder = got[0] != 0;
        f.size = got[1];
    }

    /// Services that fail one after the other are given up before this is too few.
    const tries = 8;

    /// From that byte on, as many as there are, but no more than fit in the buffer, where
    /// they are until the next call.
    pub fn read(f: *File, offset: u64, len: u64) Error![]const volatile u8 {
        for (0..tries) |_| return f.client.readOnce(f.at, f.generation, offset, @min(len, msgs.buffer_len)) catch |e| {
            if (e != error.NotOpen) return e;
            try f.openAgain();
            continue;
        };
        return error.NotOpen;
    }

    /// What is there in the folder, from 0 on, and then from Listed.next.
    pub fn list(f: *File, where: u64) Error!?Listed {
        for (0..tries) |_| {
            for ([_]Word{ f.at, f.generation, where }, 0..) |w, i| caps.setMR(i, w);
            _, const words = f.client.call(.list, 3, 4) catch |e| {
                if (e != error.NotOpen) return e;
                try f.openAgain();
                continue;
            };
            if (words[3] == 0) return null;
            if (msgs.buffer_len < words[3]) return error.Gone;
            return .{ .next = words[0], .is_folder = words[1] != 0, .size = words[2], .name = f.client.buffer()[0..@intCast(words[3])] };
        }
        return error.NotOpen;
    }

    pub fn close(f: *const File) Error!void {
        return f.client.close(f.at);
    }
};

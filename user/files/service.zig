// SPDX-License-Identifier: BSD-2-Clause
//
// The file service (M22 step 2), a process that user/init starts: it reads the files of
// one FAT file system for its clients, each of which sees only what it has opened. It
// reaches the disk by asking the disk's driver, with a cap by which that lets nobody
// write.
//
// It takes the first partition with such a file system, that of the firmware before all
// others, when it is first asked for something: to be ready it needs no disk, so that
// user/init, which waits for that, can see to the disk's driver meanwhile. It looks at all
// chains first (fat.Volume.check), and reads nothing of a file system in which they cross.

const std = @import("std");
const sel4 = @import("sel4");
const rt = @import("rt");
const disk = @import("disk");
const gpt = @import("gpt");
const fat = @import("fat");
const sectors = @import("sectors");
const msgs = @import("protocol.zig");
const caps = sel4.caps;
const Word = caps.Word;
const Status = msgs.Status;

pub const rt_process = true;
pub const panic = rt.panic;
pub const rt_stack_size: usize = 128 * 1024;

comptime {
    _ = rt;
    if (msgs.slot_clients < rt.process.first_free) @compileError("the slot is taken");
    if (sectors.size != disk.msgs.sector or disk.msgs.data_len / sectors.size < sectors.most) @compileError("sectors differ");
}

const parent: caps.Endpoint = .from(rt.process.slot_parent);
const clients: caps.Endpoint = .from(msgs.slot_clients);
const asked: caps.Notification = .from(msgs.slot_asked);
const driver: disk.Client = .{ .ep = .from(msgs.slot_disk), .data = disk.msgs.data };

fn tell(label: Word) void {
    parent.send(caps.message(label, 0, 0));
}

// ---- the disk ----

/// What is in the buffer that the disk's driver fills: these sectors of the disk. It
/// writes there only while it is asked.
var have: struct { first: u64 = 0, count: u64 = 0 } = .{};
/// Nothing behind this is to be read, nor ahead of what is wanted.
var end: u64 = 0;
/// What the driver last said that was not well.
var trouble: disk.msgs.Status = .ok;

fn readDisk(_: *anyopaque, first: u64, into: []u8) error{ReadFailed}!void {
    const n = into.len / sectors.size;
    if (first < have.first or have.first + have.count < first + n) {
        have.count = 0;
        // Most of what is read is beside what is read next.
        try fill(first, @max(n, @min(sectors.most, end -| first)), n);
    }
    const from = driver.buffer()[@intCast((first - have.first) * sectors.size)..][0..into.len];
    @memcpy(into, from);
}

fn fill(first: u64, count: u64, wanted: u64) error{ReadFailed}!void {
    for ([_]u64{ count, wanted }) |n| {
        // A file system takes long to look at, and who asks doesn't wait.
        if (asked.poll() != 0) tell(rt.process.alive_label);
        const a = driver.ask(.read, first, n, 0);
        if (a.status == .ok) {
            have = .{ .first = first, .count = n };
            return;
        }
        trouble = a.status;
        // One that can't be read may be behind those that are wanted.
        if (a.status != .io_error) break;
    }
    return error.ReadFailed;
}

fn view(count: u64) sectors.Sectors {
    return .{ .context = &have, .readFn = readDisk, .count = count };
}

/// For what came of reading.
fn statusOf(e: anyerror) Status {
    return switch (e) {
        error.ReadFailed => if (trouble == .io_error) .read_failed else .no_disk,
        error.NotFound => .not_found,
        error.NotAFolder => .not_a_folder,
        else => .damaged,
    };
}

// ---- the file system ----

var volume: fat.Volume = undefined;
var partition: u64 = 0;
/// What its clients are told, if not null. What may be otherwise next time isn't kept.
var mounted: enum { not_yet, yes, never } = .not_yet;
var never: Status = .no_volume;
/// A bit for each cluster: 2^21 of them, which are at least 1 GiB.
var marks: [1 << 18]u8 = undefined;
var partitions: [128]gpt.Partition = undefined;

fn mount() ?Status {
    switch (mounted) {
        .yes => return null,
        .never => return never,
        .not_yet => {},
    }
    find() catch |e| {
        const s: Status = switch (e) {
            error.NoTable, error.NoVolume => .no_volume,
            else => statusOf(e),
        };
        if (s != .read_failed and s != .no_disk) {
            rt.print("error.{s}\n", .{@errorName(e)});
            mounted = .never;
            never = s;
        }
        return s;
    };
    mounted = .yes;
    return null;
}

fn find() !void {
    const a = driver.ask(.size, 0, 0, 0);
    if (a.status != .ok) {
        trouble = a.status;
        return error.ReadFailed;
    }
    end = a.capacity;
    const all = view(a.capacity);
    const found = try gpt.read(all, &partitions);
    for ([_]bool{ true, false }) |firmware| for (found.partitions) |*p| {
        if (std.mem.eql(u8, &p.kind, &gpt.efi_system) != firmware) continue;
        end = p.first + p.count;
        volume = fat.Volume.open(try all.part(p.first, p.count)) catch |e| switch (e) {
            error.NotFat, error.Unsupported => continue,
            else => return e,
        };
        partition = p.number;
        if (marks.len < volume.bitsNeeded()) return error.TooLarge;
        return volume.check(&marks);
    };
    return error.NoVolume;
}

// ---- the clients ----

const Open = struct {
    size: u32,
    what: union(enum) { nothing, file: fat.File, folder: fat.Folder },
};

const Client = struct {
    /// The run of its program.
    run: u64 = 0,
    open: [msgs.most_open]Open = @splat(.{ .size = 0, .what = .nothing }),
    reads: u64 = 0,
};
var table: [msgs.most_clients]Client = @splat(.{});
var generation: u64 = 0;
var reads: u64 = 0;

/// Its label, and how many words behind the generation.
const Answer = struct { Status, usize };

fn no(s: Status) Answer {
    return .{ s, 0 };
}

fn give(words: []const u64) Answer {
    for (words, 1..) |w, i| caps.setMR(i, w);
    return .{ .ok, words.len };
}

/// Its buffer is ours to write, and what is in it is never looked at.
fn bufferOf(number: usize) []u8 {
    return @as([*]u8, @ptrFromInt(msgs.buffers + number * msgs.buffer_len))[0..msgs.buffer_len];
}

fn openPath(at: *Open, path: []const u8) Answer {
    at.what = .nothing;
    if (std.mem.allEqual(u8, path, '/')) {
        at.* = .{ .size = 0, .what = .{ .folder = volume.rootFolder() } };
        return give(&.{ 1, 0 });
    }
    const e = volume.find(path) catch |e| return no(statusOf(e));
    if (e.is_folder) {
        at.* = .{ .size = 0, .what = .{ .folder = e.folder() catch |x| return no(statusOf(x)) } };
        return give(&.{ 1, 0 });
    }
    at.* = .{ .size = e.size, .what = .{ .file = e.file() } };
    return give(&.{ 0, e.size });
}

fn read(c: *Client, at: *Open, offset: u64, len: u64, into: []u8) Answer {
    const f = switch (at.what) {
        .nothing => return no(.not_open),
        .folder => return no(.is_a_folder),
        .file => |*f| f,
    };
    if (into.len < len) return no(.refused);
    const n = volume.read(f, offset, into[0..@intCast(len)]) catch |e| return no(statusOf(e));
    reads += 1;
    c.reads += 1;
    return give(&.{n});
}

fn list(at: *Open, where: u64, into: []u8) Answer {
    const f = switch (at.what) {
        .nothing => return no(.not_open),
        .file => return no(.not_a_folder),
        .folder => |*f| f,
    };
    // It is there already if it is asked one after the other. Else it has to be looked
    // for from the start, as a folder's clusters are.
    if (f.at != where) {
        f.cluster = f.first;
        f.at = 0;
        while (f.at < where) _ = (volume.next(f) catch |e| return no(statusOf(e))) orelse break;
        if (f.at != where) return no(.refused);
    }
    const e = (volume.next(f) catch |x| return no(statusOf(x))) orelse return give(&.{ f.at, 0, 0, 0 });
    const name = e.name.text();
    @memcpy(into[0..name.len], name);
    return give(&.{ f.at, @intFromBool(e.is_folder), e.size, name.len });
}

fn answer(badge: Word, info: caps.MessageInfo) Answer {
    // The words first: asking the disk overwrites them. Those not sent are not the client's.
    var words: [2 + msgs.most_path / 8]Word = undefined;
    const sent: usize = info.get_length();
    if (words.len < sent) return no(.refused);
    for (words[0..sent], 0..) |*w, i| w.* = caps.getMR(i);
    const number: usize = @intCast(badge & 0xff);
    if (msgs.most_clients <= number) return no(.refused);
    const c = &table[number];
    if (c.run != badge >> 8) c.* = .{ .run = badge >> 8 };

    const op: msgs.Op = @fromBackingInt(@intCast(info.get_label()));
    const right = switch (op) {
        .open => 2 <= sent and words[1] <= msgs.most_path and sent == 2 + (words[1] + 7) / 8,
        .read => sent == 4,
        .list => sent == 3,
        .close => sent == 1,
        .about => sent == 0,
        _ => false,
    };
    if (!right) return no(.refused);
    if (op != .about and msgs.most_open <= words[0]) return no(.refused);
    if (op == .close) {
        c.open[@intCast(words[0])].what = .nothing;
        return give(&.{});
    }
    if (mount()) |s| return no(s);
    switch (op) {
        .about => {
            var readers: u64 = 0;
            for (&table) |*x| readers += @intFromBool(msgs.few < x.reads);
            const a: msgs.About = .{
                .bits = if (volume.wide) 32 else 16,
                .partition = partition,
                .clusters = volume.last - 1,
                .clean = @intFromBool(volume.clean),
                .reads = reads,
                .readers = readers,
            };
            const names = @typeInfo(msgs.About).@"struct".field_names;
            var got: [names.len]u64 = undefined;
            inline for (names, &got) |name, *w| w.* = @field(a, name);
            return give(&got);
        },
        .open => return openPath(&c.open[@intCast(words[0])], std.mem.sliceAsBytes(words[2..])[0..@intCast(words[1])]),
        else => {},
    }
    if (words[1] != generation) return no(.not_open);
    const at = &c.open[@intCast(words[0])];
    return if (op == .read) read(c, at, words[2], words[3], bufferOf(number)) else list(at, words[2], bufferOf(number));
}

/// The argument: how many of it there were before, behind a byte.
pub fn main(arg: Word) void {
    rt.sayTo(rt.process.slot_parent);
    generation = arg >> 8;
    tell(rt.process.ready_label);
    var m = clients.recv();
    while (true) {
        // A signal changes the badge only.
        if (1 << 32 <= m.badge) {
            tell(rt.process.alive_label);
            m = clients.recv();
            continue;
        }
        const status, const words = answer(m.badge, m.info);
        caps.setMR(0, generation);
        m = clients.replyRecv(caps.message(@backingInt(status), words + 1, 0));
    }
}

// SPDX-License-Identifier: BSD-2-Clause
//
// Processes that user/init starts to read files (M22 step 2). Two read different ones
// without a pause, and compare; the third has the disk's driver, the file service and the
// time service fail meanwhile. The two notice only that the service is another one.
//
// The two print only what is wrong: which of them is first is not the same each time.
// Before that one alone looks at all that the service can do, and can't.

const std = @import("std");
const sel4 = @import("sel4");
const rt = @import("rt");
const disk = @import("disk");
const files = @import("files");
const Time = @import("time").Time;
const content = @import("content");
const slots = @import("slots.zig");
const breaking = @import("break.zig");
const caps = sel4.caps;
const Word = caps.Word;
const print = rt.print;

pub const rt_process = true;
pub const panic = rt.panic;

comptime {
    _ = rt;
}

const time: Time = .{ .ep = .from(slots.time) };
const woken: caps.Notification = .from(slots.woken);
const client: files.Client = .{ .ep = .from(slots.files) };
/// So many microseconds in which nothing comes of it are too many.
const patience = 120_000_000;
/// How often another file service comes.
const others = 2;
/// Where the second one has its file open. The first asks for what is there.
const of_the_second = 7;

var failures: u64 = 0;

fn fail(comptime fmt: []const u8, args: anytype) void {
    print("  FAIL: " ++ fmt ++ "\n", args);
    failures += 1;
}

fn sleep(us: u64) !void {
    const end = try time.now() + us;
    while (try time.now() < end) {
        try time.wakeAt(end);
        _ = woken.wait();
    }
}

// ---- who read ----

/// All of it, in pieces of that length. How many bytes are wrong.
fn readAll(f: *files.File, seed: u64, piece: u64) !u64 {
    var wrong: u64 = 0;
    var at: u64 = 0;
    while (true) {
        const got = try f.read(at, piece);
        if (got.len != @min(piece, f.size - at)) fail("{s} at {d}: {d} bytes", .{ f.path, at, got.len });
        if (got.len == 0) return wrong;
        wrong += content.wrongIn(seed, at, got);
        at += got.len;
    }
}

fn sizeOf(path: []const u8) u64 {
    for (content.files) |f| if (std.mem.eql(u8, f.path, path)) return f.size;
    unreachable;
}

/// Until other services have come, and then twice more.
fn onAndOn(at: u64, path: []const u8, piece: u64) !void {
    var f = try client.open(at, path);
    const first = f.generation;
    const end = try time.now() + patience;
    const seed = content.seedOf(path);
    if (f.size != sizeOf(path)) fail("{s}: {d} bytes", .{ path, f.size });
    var left: usize = 2;
    while (left != 0) {
        if (end < try time.now()) return fail("other file services: {d}", .{f.generation - first});
        if (first + others <= f.generation) left -= 1;
        const wrong = try readAll(&f, seed, piece);
        if (wrong != 0) return fail("{s}: {d} bytes are wrong", .{ path, wrong });
    }
}

fn about() !void {
    _, const a = try client.about();
    print("FAT{d} in partition {d}, {d} clusters, {s}\n", .{ a.bits, a.partition, a.clusters, if (a.clean != 0) "clean" else "not clean" });
}

/// A folder, as it is written down. The long name has its length only.
fn list(path: []const u8, comptime quiet: bool) !void {
    var f = try client.open(0, path);
    var where: u64 = 0;
    var n: usize = 0;
    while (try f.list(where)) |e| : (n += 1) {
        var room: [64]u8 = undefined;
        const name = room[0..@min(room.len, e.name.len)];
        for (name, e.name[0..name.len]) |*x, y| x.* = y;
        if (!quiet) {
            if (e.is_folder) print("  {s}/\n", .{name}) else if (room.len < e.name.len) print("  a name of {d} bytes, {d}\n", .{ e.name.len, e.size }) else print("  {s}, {d}\n", .{ name, e.size });
        }
        where = e.next;
    }
    print("in \"{s}\": {d}\n", .{ path, n });
    // Asked for again, and not in turn.
    if (try f.list(where) != null) fail("something behind the end", .{});
    const first = try f.list(0) orelse return;
    const again = try f.list(0) orelse return fail("nothing, the second time", .{});
    if (first.next != again.next or first.size != again.size) fail("another one, the second time", .{});
}

fn expect(what: []const u8, got: anytype, want: files.Error) void {
    if (got) |_| fail("{s}: no error", .{what}) else |e| {
        if (e == want) print("{s}: {s}\n", .{ what, @errorName(e) }) else fail("{s}: {s}, and not {s}", .{ what, @errorName(e), @errorName(want) });
    }
}

/// What can't be had, and calls that are none.
fn refusals() !void {
    expect("no such file", client.open(0, "zel4/nothing"), error.NotFound);
    expect("behind a file", client.open(0, "hello.txt/x"), error.NotAFolder);
    expect("the folder around it", client.open(0, "zel4/../hello.txt"), error.NotFound);
    expect("open nowhere", client.open(files.msgs.most_open, "hello.txt"), error.Refused);
    const long: [files.msgs.most_path + 1]u8 = @splat('x');
    expect("too long a path", client.open(0, &long), error.Refused);
    const generation, _ = try client.about();
    expect("what failed to open", client.readOnce(0, generation, 0, 1), error.NotOpen);

    const folder = try client.open(1, "zel4");
    expect("read a folder", client.readOnce(1, folder.generation, 0, 1), error.IsAFolder);
    var f = try client.open(1, "hello.txt");
    expect("list a file", f.list(0), error.NotAFolder);
    expect("from another service", client.readOnce(1, f.generation + 1, 0, 1), error.NotOpen);
    expect("more than the buffer", client.readOnce(1, f.generation, 0, files.msgs.buffer_len + 1), error.Refused);
    expect("nowhere", client.readOnce(1 << 40, f.generation, 0, 1), error.Refused);
    // A call may come twice, and after one for what is behind it.
    for ([_]u64{ 5, 5, 1 }) |at| {
        const got = try client.readOnce(1, f.generation, at, 4);
        if (got.len != 4 or content.wrongIn(content.seedOf(f.path), at, got) != 0) fail("another piece, from {d} on", .{at});
    }
    for ([_]u64{ f.size, f.size + 1, std.math.maxInt(u64) }) |at| {
        const got = try client.readOnce(1, f.generation, at, 100);
        if (got.len != 0) fail("{d} bytes behind the end", .{got.len});
    }
    try f.close();
    expect("closed", client.readOnce(1, f.generation, 0, 1), error.NotOpen);
    try f.close();
    // No such call, and one without its words.
    for ([_]Word{ 0, 1, 0x33f, 0x345, 1 << 40 }) |label| {
        const m = client.ep.call(caps.message(label, 0, 0));
        if (m.get_label() != @backingInt(files.msgs.Status.refused)) fail("call 0x{x}: {d}", .{ label, m.get_label() });
    }
    const m = client.ep.call(caps.message(@backingInt(files.msgs.Op.read), 3, 0));
    if (m.get_label() != @backingInt(files.msgs.Status.refused)) fail("a call without its words: {d}", .{m.get_label()});
}

fn alone() !void {
    const ours: disk.Client = .{ .ep = .from(slots.files_disk), .data = 0 };
    // What the file service can't do either, having the same kind of cap.
    for ([_]disk.msgs.Op{ .write, .flush }) |op| {
        const a = ours.ask(op, 0, 1, 0);
        print("{s} the disk: {s}\n", .{ @tagName(op), if (a.status == .not_allowed) "not allowed" else "FAIL" });
        if (a.status != .not_allowed) failures += 1;
    }
    try about();
    try list("", false);
    try list(content.many_folder, true);
    try list(content.empty_folder, true);
    try refusals();
    inline for (.{ "README.TXT", "empty", "Grüße 😀.txt", "zel4/deep/er/and/deeper still/file", "big.bin" }) |path| {
        var f = try client.open(0, path);
        const wrong = try readAll(&f, content.seedOf(path), files.msgs.buffer_len);
        print("{s}: {d} bytes, wrong: {d}\n", .{ path, f.size, wrong });
        if (f.size != sizeOf(path) or wrong != 0) fail("not what is there", .{});
    }
}

fn theFirst() !void {
    try onAndOn(0, "in pieces.bin", 10_000);
    // The second has read there from this service, or still does, and it is not ours.
    const generation, _ = try client.about();
    if (client.readOnce(of_the_second, generation, 0, 1)) |_| fail("read a file that the other has open", .{}) else |e| if (e != error.NotOpen) fail("the other's file: {s}", .{@errorName(e)});
}

// ---- who breaks ----

/// Until both have read from this file service, and so many times more.
fn untilRead(more: u64) !u64 {
    const end = try time.now() + patience;
    var want: ?u64 = null;
    while (true) {
        const generation, const a = try client.about();
        if (a.readers == 2) {
            if (want) |x| {
                if (x <= a.reads) return generation;
            } else want = a.reads + more;
        }
        if (end < try time.now()) {
            fail("nobody reads: {d}, {d}", .{ a.readers, a.reads });
            return error.TimedOut;
        }
        try sleep(5_000);
    }
}

const of_files = slots.threads;
const of_disk = slots.threads + slots.thread_step;
const of_time = slots.threads + 2 * slots.thread_step;

fn breaker() !void {
    const start = try untilRead(0);
    print("now the disk's driver crashes\n", .{});
    try breaking.crash(of_disk);
    _ = try untilRead(50);
    print("now the time service crashes\n", .{});
    try breaking.crash(of_time);
    _ = try untilRead(50);
    print("now the disk's driver hangs\n", .{});
    try breaking.hang(of_disk);
    print("the file service is still the same: {s}\n", .{if (try untilRead(50) == start) "yes" else "FAIL: no"});
    print("now the file service crashes\n", .{});
    try breaking.crash(of_files);
    _ = try untilRead(50);
    print("now the file service hangs\n", .{});
    try breaking.hang(of_files);
    const generation, _ = try client.about();
    print("file services after the first: {d}\n", .{generation - start});
    if (generation - start != others) fail("they should be {d}", .{others});
}

// ---- who comes later ----

/// The one with our number before left its files open.
fn later() !void {
    const generation, _ = try client.about();
    expect("what the one before had open", client.readOnce(0, generation, 0, 1), error.NotOpen);
    var f = try client.open(0, "hello.txt");
    print("hello.txt: {d} bytes, wrong: {d}\n", .{ f.size, try readAll(&f, content.seedOf("hello.txt"), 5) });
}

/// The argument: which one, and behind that what part (slots.zig).
pub fn main(arg: Word) void {
    rt.sayTo(rt.process.slot_parent);
    (switch (arg >> 4 & 0xf) {
        slots.readers_alone => alone(),
        slots.readers_later => later(),
        else => switch (arg & 0xf) {
            0 => theFirst(),
            1 => onAndOn(of_the_second, "zel4/a program.elf", files.msgs.buffer_len),
            else => breaker(),
        },
    }) catch |e| fail("error.{s}", .{@errorName(e)});
    rt.exit(failures);
}

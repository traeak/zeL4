// SPDX-License-Identifier: BSD-2-Clause
//
// Run a command (QEMU) headless and pass if its output contains every marker
// string (--expect may be repeated) before a timeout. The guest never exits on its own (the kernel halts), so the
// process is killed as soon as the marker appears or time runs out.
//
// Usage: qemu-check --expect <marker>... [--timeout <seconds>] [--save <file>]
//                   [--linger-ms <ms>] [--screendump <file>]
//                   [--monitor <command> --monitor-save=<file>]
//                   [--vnc=<file>]... [--keys <layout|line|lines> --keys-save=<file>]
//                   -- <command...>
//
// --save writes the command's output (as seen up to the marker) to a file.
// --linger-ms keeps reading for that long after the marker, for output that
// follows it (such as the rest of the marker's line).
// --screendump then has QEMU write its screen to a file (PPM), through the
// monitor that `-serial mon:stdio` multiplexes onto the serial console
// (Ctrl-A c switches to it); the saved and printed output stops before that.
// --monitor has the monitor run any command, and writes what it answered to
// the other file.
// --vnc has a VNC server for a screen of the device that the command names `gpu`
// (id=gpu): the first screen with the first of them, and so on. After the markers, what
// it shows is written to the file (PPM), once it stays the same. The socket is beside
// the file, whose path has to be short enough for one.
// --keys presses keys on QEMU's keyboard as the output asks for them (keys.zig has which), and
// holds what the guest says of each against what it should. The commands are written to the file.

const std = @import("std");
const Io = std.Io;
const vnc = @import("vnc.zig");
const keys = @import("keys.zig");

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    var expects: std.ArrayList([]const u8) = .empty;
    var timeout_s: i64 = 30;
    var save: ?[]const u8 = null;
    var linger_ms: i64 = 0;
    var screendump: ?[]const u8 = null;
    var monitor: ?[]const u8 = null;
    var monitor_save: ?[]const u8 = null;
    var screens: std.ArrayList([]const u8) = .empty;
    var keys_mode: ?keys.Mode = null;
    var keys_save: ?[]const u8 = null;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--expect")) {
            i += 1;
            try expects.append(init.arena.allocator(), args[i]);
        } else if (std.mem.eql(u8, a, "--timeout")) {
            i += 1;
            timeout_s = try std.fmt.parseInt(i64, args[i], 10);
        } else if (std.mem.eql(u8, a, "--linger-ms")) {
            i += 1;
            linger_ms = try std.fmt.parseInt(i64, args[i], 10);
        } else if (std.mem.eql(u8, a, "--save")) {
            i += 1;
            save = args[i];
        } else if (std.mem.startsWith(u8, a, "--save=")) {
            save = a["--save=".len..];
        } else if (std.mem.eql(u8, a, "--screendump")) {
            i += 1;
            screendump = args[i];
        } else if (std.mem.startsWith(u8, a, "--screendump=")) {
            screendump = a["--screendump=".len..];
        } else if (std.mem.eql(u8, a, "--monitor")) {
            i += 1;
            monitor = args[i];
        } else if (std.mem.startsWith(u8, a, "--monitor-save=")) {
            monitor_save = a["--monitor-save=".len..];
        } else if (std.mem.startsWith(u8, a, "--vnc=")) {
            try screens.append(init.arena.allocator(), a["--vnc=".len..]);
        } else if (std.mem.eql(u8, a, "--keys")) {
            i += 1;
            keys_mode = std.meta.stringToEnum(keys.Mode, args[i]) orelse return usage();
        } else if (std.mem.startsWith(u8, a, "--keys-save=")) {
            keys_save = a["--keys-save=".len..];
        } else if (std.mem.eql(u8, a, "--")) {
            i += 1;
            break;
        } else return usage();
    }
    if (expects.items.len == 0) return usage();
    const markers = expects.items;
    if (args.len <= i) return usage();
    if ((monitor == null) != (monitor_save == null)) return usage();
    if ((keys_mode == null) != (keys_save == null)) return usage();
    if (screendump) |path| {
        if (monitor != null) return usage();
        monitor = try std.fmt.allocPrint(init.arena.allocator(), "screendump {s}", .{path});
    }
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(init.arena.allocator(), @ptrCast(args[i..]));
    const sockets = try init.arena.allocator().alloc([]const u8, screens.items.len);
    for (sockets, screens.items, 0..) |*socket, path, n| {
        socket.* = try std.fmt.allocPrint(init.arena.allocator(), "{s}.sock", .{path});
        try argv.appendSlice(init.arena.allocator(), &.{ "-vnc", try std.fmt.allocPrint(init.arena.allocator(), "unix:{s},display=gpu,head={d}", .{ socket.*, n }) });
    }
    defer for (sockets) |socket| Io.Dir.cwd().deleteFile(io, socket) catch {};

    var typist: ?keys.Typist = null;
    if (keys_mode) |mode| {
        const arena = init.arena.allocator();
        const socket = try std.fmt.allocPrint(arena, "{s}.sock", .{keys_save.?});
        const list = try keys.steps(arena, mode);
        var text: std.ArrayList(u8) = .empty;
        for (list) |s| try text.appendSlice(arena, try std.fmt.allocPrint(arena, "{s}\n", .{s.keys}));
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = keys_save.?, .data = text.items });
        try argv.appendSlice(arena, &.{ "-qmp", try std.fmt.allocPrint(arena, "unix:{s},server=on,wait=off", .{socket}) });
        typist = .{ .io = io, .gpa = arena, .socket = socket, .progress = .{ .list = list } };
    }
    defer if (typist) |*t| {
        t.deinit();
        Io.Dir.cwd().deleteFile(io, t.socket) catch {};
    };

    var child = try std.process.spawn(io, .{
        .argv = argv.items,
        .stdin = if (monitor != null) .pipe else .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer child.kill(io);

    var buf: Io.File.MultiReader.Buffer(2) = undefined;
    var mr: Io.File.MultiReader = undefined;
    mr.init(gpa, io, buf.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer mr.deinit();
    const out = mr.reader(0);

    const deadline: Io.Timeout = .{ .deadline = .fromNow(io, .{
        .raw = Io.Duration.fromSeconds(timeout_s),
        .clock = .awake,
    }) };

    var found = false;
    var why: []const u8 = "output ended";
    while (true) {
        if (typist) |*t| t.look(out.buffered(), deadline) catch |err| {
            why = try std.fmt.allocPrint(init.arena.allocator(), "no key pressed: {s}", .{@errorName(err)});
            break;
        };
        const all = for (markers) |mk| {
            if (std.mem.indexOf(u8, out.buffered(), mk) == null) break false;
        } else true;
        if (all) {
            found = true;
            break;
        }
        // fill looks at the deadline only when it has to wait for output.
        if (passed(io, deadline)) {
            why = "timed out";
            break;
        }
        mr.fill(256, deadline) catch |err| {
            why = switch (err) {
                error.Timeout => "timed out",
                error.EndOfStream => "process exited",
                else => @errorName(err),
            };
            break;
        };
    }
    if (found and 0 < linger_ms) {
        const linger: Io.Timeout = .{ .deadline = .fromNow(io, .{
            .raw = Io.Duration.fromMilliseconds(linger_ms),
            .clock = .awake,
        }) };
        while (!passed(io, linger)) mr.fill(1, linger) catch break;
    }
    const log = try init.arena.allocator().dupe(u8, out.buffered());
    var dumped = true;
    if (found) if (monitor) |command| {
        dumped = false;
        const stdin = child.stdin.?;
        const dump_deadline: Io.Timeout = .{ .deadline = .fromNow(io, .{
            .raw = Io.Duration.fromSeconds(30),
            .clock = .awake,
        }) };
        // The monitor prints a prompt when it takes over, and another when
        // the command has finished.
        try stdin.writeStreamingAll(io, "\x01c");
        if (waitPrompts(io, &mr, out, log.len, 1, dump_deadline)) {
            try stdin.writeStreamingAll(io, try std.fmt.allocPrint(init.arena.allocator(), "{s}\n", .{command}));
            dumped = waitPrompts(io, &mr, out, log.len, 2, dump_deadline);
        }
        if (dumped) if (screendump) |path| {
            _ = Io.Dir.cwd().statFile(io, path, .{}) catch {
                dumped = false;
            };
        };
        if (monitor_save) |path| try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = out.buffered()[log.len..] });
        if (!dumped) why = "the monitor command failed";
    };
    if (found and dumped) for (sockets, screens.items) |socket, path| {
        const look: Io.Timeout = .{ .deadline = .fromNow(io, .{
            .raw = Io.Duration.fromSeconds(30),
            .clock = .awake,
        }) };
        const image = vnc.screen(io, init.arena.allocator(), socket, look) catch |err| {
            dumped = false;
            why = try std.fmt.allocPrint(init.arena.allocator(), "no screen from {s}: {s}", .{ socket, @errorName(err) });
            break;
        };
        const data = try std.fmt.allocPrint(init.arena.allocator(), "P6\n{d} {d}\n255\n{s}", .{ image.width, image.height, image.rgb });
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
    };
    child.kill(io);

    if (save) |path| try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = log });

    var stderr_buf: [4096]u8 = undefined;
    var w = Io.File.stderr().writer(io, &stderr_buf);
    const e = &w.interface;
    try e.writeAll(log);
    const err_out = mr.reader(1).buffered();
    if (err_out.len != 0) {
        try e.writeAll("\n--- stderr ---\n");
        try e.writeAll(err_out);
    }
    if (found and !dumped) {
        try e.print("\nqemu-check: FAIL, {s}\n", .{why});
    } else if (found) {
        for (markers) |mk| try e.print("\nqemu-check: PASS, found \"{s}\"", .{mk});
        try e.writeAll("\n");
    } else {
        for (markers) |mk| {
            if (std.mem.indexOf(u8, out.buffered(), mk) == null)
                try e.print("\nqemu-check: FAIL, \"{s}\" not seen ({s} after up to {d}s)", .{ mk, why, timeout_s });
        }
        try e.writeAll("\n");
    }
    const wrong = if (typist) |t| keys.Progress.wrong(t.progress.list, log) else null;
    if (wrong) |w_| try e.print("qemu-check: FAIL, keys {s}: \"{s}\", not \"{s}\"\n", .{ w_[0].keys, w_[1], w_[0].says orelse "" });
    if (typist != null and wrong == null) try e.print("qemu-check: PASS, {d} times keys pressed\n", .{typist.?.progress.done});
    try e.flush();
    return if (found and dumped and wrong == null) 0 else 1;
}

/// Read until the output after `from` holds `n` monitor prompts.
fn waitPrompts(io: Io, mr: *Io.File.MultiReader, out: *Io.Reader, from: usize, n: usize, deadline: Io.Timeout) bool {
    while (true) {
        if (n <= std.mem.count(u8, out.buffered()[from..], "(qemu)")) return true;
        if (passed(io, deadline)) return false;
        mr.fill(1, deadline) catch return false;
    }
}

fn passed(io: Io, deadline: Io.Timeout) bool {
    return deadline.toDurationFromNow(io).?.raw.nanoseconds <= 0;
}

fn usage() u8 {
    std.debug.print("usage: qemu-check --expect <marker> [--timeout <seconds>] [--save <file>] [--linger-ms <ms>] [--screendump <file>] [--monitor <command> --monitor-save=<file>] [--keys <layout|line|lines> --keys-save=<file>] -- <command...>\n", .{});
    return 2;
}

test {
    _ = vnc;
    _ = keys;
}

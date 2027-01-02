// SPDX-License-Identifier: BSD-2-Clause
//
// Press keys on QEMU's keyboard (M20), by its machine protocol (QMP) on a
// socket of its own, so that nothing of it is in the guest's output. Each time
// that shows a prompt, the next keys are pressed.
//
// What the guest has to say of each is written down here, by the numbers of the
// "HID Usage Tables" and the characters of a US keyboard, and not taken from
// its driver: two kernels that run the same driver would agree on a wrong key.

const std = @import("std");
const Io = std.Io;

pub const Mode = enum {
    /// Every key, one after the other, and then `line` (user/keyboard in QEMU).
    layout,
    /// Lines, as a person types them, and a key that is held (on the USB stick).
    line,
    /// Lines, and then a key that is held, and sectors' numbers (user/init).
    lines,
    /// Lines, before and after the driver is replaced (user/init on the USB stick).
    stopwatch,
};

/// A key by QEMU's name, its number, and its characters without shift and
/// with it, 0 if it has none.
const Key = struct { []const u8, u8, u8, u8 };

const all = [_]Key{
    .{ "a", 0x04, 'a', 'A' },             .{ "b", 0x05, 'b', 'B' },          .{ "c", 0x06, 'c', 'C' },         .{ "d", 0x07, 'd', 'D' },
    .{ "e", 0x08, 'e', 'E' },             .{ "f", 0x09, 'f', 'F' },          .{ "g", 0x0a, 'g', 'G' },         .{ "h", 0x0b, 'h', 'H' },
    .{ "i", 0x0c, 'i', 'I' },             .{ "j", 0x0d, 'j', 'J' },          .{ "k", 0x0e, 'k', 'K' },         .{ "l", 0x0f, 'l', 'L' },
    .{ "m", 0x10, 'm', 'M' },             .{ "n", 0x11, 'n', 'N' },          .{ "o", 0x12, 'o', 'O' },         .{ "p", 0x13, 'p', 'P' },
    .{ "q", 0x14, 'q', 'Q' },             .{ "r", 0x15, 'r', 'R' },          .{ "s", 0x16, 's', 'S' },         .{ "t", 0x17, 't', 'T' },
    .{ "u", 0x18, 'u', 'U' },             .{ "v", 0x19, 'v', 'V' },          .{ "w", 0x1a, 'w', 'W' },         .{ "x", 0x1b, 'x', 'X' },
    .{ "y", 0x1c, 'y', 'Y' },             .{ "z", 0x1d, 'z', 'Z' },          .{ "1", 0x1e, '1', '!' },         .{ "2", 0x1f, '2', '@' },
    .{ "3", 0x20, '3', '#' },             .{ "4", 0x21, '4', '$' },          .{ "5", 0x22, '5', '%' },         .{ "6", 0x23, '6', '^' },
    .{ "7", 0x24, '7', '&' },             .{ "8", 0x25, '8', '*' },          .{ "9", 0x26, '9', '(' },         .{ "0", 0x27, '0', ')' },
    .{ "ret", 0x28, 10, 10 },             .{ "esc", 0x29, 27, 27 },          .{ "backspace", 0x2a, 8, 8 },     .{ "tab", 0x2b, 9, 9 },
    .{ "spc", 0x2c, ' ', ' ' },           .{ "minus", 0x2d, '-', '_' },      .{ "equal", 0x2e, '=', '+' },     .{ "bracket_left", 0x2f, '[', '{' },
    .{ "bracket_right", 0x30, ']', '}' }, .{ "backslash", 0x31, '\\', '|' }, .{ "semicolon", 0x33, ';', ':' }, .{ "apostrophe", 0x34, '\'', '"' },
    .{ "grave_accent", 0x35, '`', '~' },  .{ "comma", 0x36, ',', '<' },      .{ "dot", 0x37, '.', '>' },       .{ "slash", 0x38, '/', '?' },
    .{ "f1", 0x3a, 0, 0 },                .{ "f2", 0x3b, 0, 0 },             .{ "f3", 0x3c, 0, 0 },            .{ "f4", 0x3d, 0, 0 },
    .{ "f5", 0x3e, 0, 0 },                .{ "f6", 0x3f, 0, 0 },             .{ "f7", 0x40, 0, 0 },            .{ "f8", 0x41, 0, 0 },
    .{ "f9", 0x42, 0, 0 },                .{ "f10", 0x43, 0, 0 },            .{ "f11", 0x44, 0, 0 },           .{ "f12", 0x45, 0, 0 },
    .{ "print", 0x46, 0, 0 },             .{ "scroll_lock", 0x47, 0, 0 },    .{ "pause", 0x48, 0, 0 },         .{ "insert", 0x49, 0, 0 },
    .{ "home", 0x4a, 0, 0 },              .{ "pgup", 0x4b, 0, 0 },           .{ "delete", 0x4c, 0, 0 },        .{ "end", 0x4d, 0, 0 },
    .{ "pgdn", 0x4e, 0, 0 },              .{ "right", 0x4f, 0, 0 },          .{ "left", 0x50, 0, 0 },          .{ "down", 0x51, 0, 0 },
    .{ "up", 0x52, 0, 0 },                .{ "num_lock", 0x53, 0, 0 },       .{ "kp_divide", 0x54, '/', '/' }, .{ "kp_multiply", 0x55, '*', '*' },
    .{ "kp_subtract", 0x56, '-', '-' },   .{ "kp_add", 0x57, '+', '+' },     .{ "kp_enter", 0x58, 10, 10 },    .{ "kp_1", 0x59, '1', '1' },
    .{ "kp_2", 0x5a, '2', '2' },          .{ "kp_3", 0x5b, '3', '3' },       .{ "kp_4", 0x5c, '4', '4' },      .{ "kp_5", 0x5d, '5', '5' },
    .{ "kp_6", 0x5e, '6', '6' },          .{ "kp_7", 0x5f, '7', '7' },       .{ "kp_8", 0x60, '8', '8' },      .{ "kp_9", 0x61, '9', '9' },
    .{ "kp_0", 0x62, '0', '0' },          .{ "kp_decimal", 0x63, '.', '.' }, .{ "less", 0x64, '\\', '|' },     .{ "compose", 0x65, 0, 0 },
};

const Step = struct {
    /// Pressed once this is in the output, behind what the last step waited for.
    after: []const u8,
    /// Keys down (+) and up (-), by name, in one go; or none.
    keys: []const u8,
    /// The line that has to follow, if it matters.
    says: ?[]const u8 = null,
};

/// As the kernels print it.
const prompt = "key?\r\n";
/// What user/keyboard asks for on the stick.
pub const line = "Hello, zeL4: 6*7=42!";
/// After that.
const second = "and again";

pub fn steps(gpa: std.mem.Allocator, mode: Mode) ![]const Step {
    var list: std.ArrayList(Step) = .empty;
    switch (mode) {
        .layout => {
            for (all) |k| try list.append(gpa, .{ .after = prompt, .keys = try print(gpa, "+{s} -{s}", .{ k[0], k[0] }), .says = try print(gpa, "+{x:0>2}{s} -{x:0>2}", .{ k[1], try char(gpa, k[2]), k[1] }) });
            for (all, 0..) |k, i| {
                const shift, const n: u8 = if (i % 2 == 0) .{ "shift", 0xe1 } else .{ "shift_r", 0xe5 };
                try list.append(gpa, .{
                    .after = prompt,
                    .keys = try print(gpa, "+{s} +{s} -{s} -{s}", .{ shift, k[0], k[0], shift }),
                    .says = try print(gpa, "+{x} +{x:0>2}{s} -{x:0>2} -{x}", .{ n, k[1], try char(gpa, k[3]), k[1], n }),
                });
            }
            for ([_][2][]const u8{
                // The other modifiers, by themselves and with a key.
                .{ "+ctrl +c -c -ctrl", "+e0 +06(3) -06 -e0" },
                .{ "+ctrl_r +shift +z -z -shift -ctrl_r", "+e4 +e1 +1d(26) -1d -e1 -e4" },
                .{ "+ctrl +1 -1 -ctrl", "+e0 +1e -1e -e0" },
                .{ "+alt +a -a -alt", "+e2 +04 -04 -e2" },
                .{ "+alt_r +shift +a -a -shift -alt_r", "+e6 +e1 +04 -04 -e1 -e6" },
                .{ "+meta_l -meta_l", "+e3 -e3" },
                .{ "+meta_r +a -a -meta_r", "+e7 +04 -04 -e7" },
                // Shift that goes up first, and one of the two.
                .{ "+shift +a -shift +b -a -b", "+e1 +04'A' -e1 +05'b' -04 -05" },
                .{ "+shift +shift_r -shift +a -a -shift_r", "+e1 +e5 -e1 +04'A' -04 -e5" },
                // Letters in capitals from here, and shift the other way round.
                .{ "+caps_lock -caps_lock", "+39 -39" },
                .{ "+a -a", "+04'A' -04" },
                .{ "+1 +dot -1 -dot", "+1e'1' +37'.' -1e -37" },
                .{ "+shift +z +1 -z -1 -shift", "+e1 +1d'z' +1e'!' -1d -1e -e1" },
                .{ "+caps_lock +a -a -caps_lock", "+39 +04'a' -04 -39" },
                // Six at once; and with a seventh the keyboard says "too many" until
                // one of them is up again.
                .{ "+a +b +c +d +e +f -a -b -c -d -e -f", "+04'a' +05'b' +06'c' +07'd' +08'e' +09'f' -04 -05 -06 -07 -08 -09" },
                .{ "+a +b +c +d +e +f +g -a -b -c -d -e -f -g", "+04'a' +05'b' +06'c' +07'd' +08'e' +09'f' -04 +0a'g' -05 -06 -07 -08 -09 -0a" },
                // With this that part ends.
                .{ "+ctrl +esc -esc -ctrl", "+e0 +29 -29 -e0" },
            }) |s| try list.append(gpa, .{ .after = prompt, .keys = s[0], .says = s[1] });
        },
        .line, .lines, .stopwatch => {},
    }
    // In both: a line, with a mistake that is put right; a key that is held; and
    // a line for the driver that comes after that.
    if (mode == .lines) {
        try asked(gpa, &list, "it reads: ", line);
        try another(gpa, &list);
        try held(gpa, &list);
        // Two drivers were replaced since, one after each of these.
        for ([_][]const u8{ "once more", "the last" }) |x| try whole(gpa, &list, "it reads: ", x);
        // One that is there, one that one disk can't read, one behind the end, and none.
        try list.append(gpa, .{ .after = "sectors' numbers", .keys = "" });
        for ([_][]const u8{ "12", "4003", "4120" }) |x| try whole(gpa, &list, "sector ", x);
        try list.append(gpa, .{ .after = "\n> ", .keys = "+ret -ret" });
        return list.items;
    }
    if (mode == .stopwatch) {
        for ([_][]const u8{ "start", "stop" }) |x| try whole(gpa, &list, "it reads: ", x);
        try list.append(gpa, .{ .after = "\n> ", .keys = "+ret -ret" });
        for ([_][]const u8{ "once more", "the last" }) |x| try whole(gpa, &list, "it reads: ", x);
        try list.append(gpa, .{ .after = "\n> ", .keys = "+ret -ret" });
        return list.items;
    }
    try asked(gpa, &list, "\r\n", "That is right.");
    try held(gpa, &list);
    try another(gpa, &list);
    return list.items;
}

/// The line, with a mistake that is put right, and what has to follow.
fn asked(gpa: std.mem.Allocator, list: *std.ArrayList(Step), behind: []const u8, says: []const u8) !void {
    var after: []const u8 = "\n> ";
    for (line, 0..) |c, i| {
        if (i == 4) {
            try list.append(gpa, .{ .after = after, .keys = "+x -x" });
            try list.append(gpa, .{ .after = "x", .keys = "+backspace -backspace" });
            after = "\n> " ++ line[0..4];
        }
        try list.append(gpa, .{ .after = after, .keys = try typed(gpa, c) });
        after = try gpa.dupe(u8, &.{c});
    }
    try list.append(gpa, .{ .after = after, .keys = "+ret -ret" });
    try list.append(gpa, .{ .after = behind, .keys = "", .says = says });
}

/// A key that is down until the guest has had enough of it.
fn held(gpa: std.mem.Allocator, list: *std.ArrayList(Step)) !void {
    try list.append(gpa, .{ .after = "Now hold", .keys = "+x" });
    try list.append(gpa, .{ .after = "\r\nlet go", .keys = "-x" });
}

/// A second line, and an empty one, which is the last.
fn another(gpa: std.mem.Allocator, list: *std.ArrayList(Step)) !void {
    try whole(gpa, list, "it reads: ", second);
    try list.append(gpa, .{ .after = "\n> ", .keys = "+ret -ret" });
}

/// A line without a mistake.
fn whole(gpa: std.mem.Allocator, list: *std.ArrayList(Step), behind: []const u8, text: []const u8) !void {
    var after: []const u8 = "\n> ";
    for (text) |c| {
        try list.append(gpa, .{ .after = after, .keys = try typed(gpa, c) });
        after = try gpa.dupe(u8, &.{c});
    }
    try list.append(gpa, .{ .after = after, .keys = "+ret -ret" });
    try list.append(gpa, .{ .after = behind, .keys = "", .says = text });
}

const print = std.fmt.allocPrint;

/// The keys for a character.
fn typed(gpa: std.mem.Allocator, c: u8) ![]const u8 {
    const k = for (all) |k| {
        if (k[2] == c or k[3] == c) break k;
    } else unreachable;
    return if (k[2] == c) print(gpa, "+{s} -{s}", .{ k[0], k[0] }) else print(gpa, "+shift +{s} -{s} -shift", .{ k[0], k[0] });
}

/// How the guest shows a character.
fn char(gpa: std.mem.Allocator, c: u8) ![]const u8 {
    return if (c == 0) "" else if (c < ' ') print(gpa, "({d})", .{c}) else print(gpa, "'{c}'", .{c});
}

/// The command for keys that are written as in Step.keys.
fn command(gpa: std.mem.Allocator, keys: []const u8) ![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(gpa, "{\"execute\":\"input-send-event\",\"arguments\":{\"events\":[");
    var it = std.mem.tokenizeScalar(u8, keys, ' ');
    var n: usize = 0;
    while (it.next()) |k| : (n += 1) {
        // QEMU's keyboard keeps 16 that have not been fetched.
        std.debug.assert(n < 16 and (k[0] == '+' or k[0] == '-'));
        if (n != 0) try text.append(gpa, ',');
        try text.appendSlice(gpa, try print(gpa, "{{\"type\":\"key\",\"data\":{{\"down\":{},\"key\":{{\"type\":\"qcode\",\"data\":\"{s}\"}}}}}}", .{ k[0] == '+', k[1..] }));
    }
    try text.appendSlice(gpa, "]}}\n");
    return text.items;
}

/// Where a line of the output that begins at `from` ends, without white space
/// around it, or null: it has no end yet.
fn lineAt(output: []const u8, from: usize) ?[]const u8 {
    const end = std.mem.indexOfScalarPos(u8, output, from, '\n') orelse return null;
    return std.mem.trim(u8, output[from..end], " \r");
}

/// Which steps are done, by the output so far.
pub const Progress = struct {
    list: []const Step,
    done: usize = 0,
    /// Behind what the last step waited for.
    at: usize = 0,

    /// The next step, if the output asks for it.
    pub fn next(p: *Progress, output: []const u8) ?Step {
        if (p.done == p.list.len) return null;
        const s = p.list[p.done];
        const found = std.mem.indexOfPos(u8, output, p.at, s.after) orelse return null;
        p.at = found + s.after.len;
        p.done += 1;
        return s;
    }

    /// The first step that the guest has not, or not rightly, told of.
    pub fn wrong(list: []const Step, output: []const u8) ?struct { Step, []const u8 } {
        var p: Progress = .{ .list = list };
        while (p.next(output)) |s| {
            const want = s.says orelse continue;
            const got = lineAt(output, p.at) orelse return .{ s, "nothing" };
            if (!std.mem.eql(u8, got, want)) return .{ s, got };
        }
        return if (p.done == list.len) null else .{ list[p.done], "no prompt" };
    }
};

pub const Typist = struct {
    io: Io,
    gpa: std.mem.Allocator,
    socket: []const u8,
    progress: Progress,
    stream: ?Io.net.Stream = null,

    pub fn deinit(t: *Typist) void {
        if (t.stream) |s| s.close(t.io);
    }

    /// Press what the output asks for.
    pub fn look(t: *Typist, output: []const u8, deadline: Io.Timeout) !void {
        while (t.progress.next(output)) |s| {
            if (s.keys.len == 0) continue;
            if (t.stream == null) {
                const address: Io.net.UnixAddress = try .init(t.socket);
                t.stream = try address.connect(t.io);
                // It says what it is, and wants to be told to begin.
                try t.answer("\"QMP\"", deadline);
                try t.tell("{\"execute\":\"qmp_capabilities\"}\n", deadline);
            }
            try t.tell(try command(t.gpa, s.keys), deadline);
        }
    }

    fn tell(t: *Typist, text: []const u8, deadline: Io.Timeout) !void {
        var w = t.stream.?.writer(t.io, &.{});
        try w.interface.writeAll(text);
        try t.answer("\"return\"", deadline);
    }

    /// Wait for a line with that. There may be others, of what goes on.
    fn answer(t: *Typist, want: []const u8, deadline: Io.Timeout) !void {
        while (true) {
            var room: [4096]u8 = undefined;
            var n: usize = 0;
            while (n == 0 or room[n - 1] != '\n') : (n += 1) {
                if (n == room.len) return error.LineTooLong;
                var one = [_][]u8{room[n..][0..1]};
                const r = try t.io.operateTimeout(.{ .net_read = .{ .socket_handle = t.stream.?.socket.handle, .data = &one } }, deadline);
                if ((try r.net_read).data_len == 0) return error.ConnectionClosed;
            }
            if (std.mem.indexOf(u8, room[0..n], "\"error\"") != null) return error.QemuRefused;
            if (std.mem.indexOf(u8, room[0..n], want) != null) return;
        }
    }
};

const testing = std.testing;

test "steps" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    for ([_]Mode{ .layout, .line, .lines, .stopwatch }) |mode| for (try steps(gpa, mode)) |s| {
        if (s.keys.len != 0) _ = try command(gpa, s.keys);
        // All keys that go down go up again, but the one that is held.
        if (std.mem.startsWith(u8, s.after, "key?")) try testing.expectEqual(std.mem.count(u8, s.keys, "+"), std.mem.count(u8, s.keys, "-"));
    };
    for (all, 0..) |k, i| for (all[0..i]) |other| {
        try testing.expect(k[1] != other[1] and !std.mem.eql(u8, k[0], other[0]));
    };
    try testing.expectEqualStrings("{\"execute\":\"input-send-event\",\"arguments\":{\"events\":[{\"type\":\"key\",\"data\":{\"down\":true,\"key\":{\"type\":\"qcode\",\"data\":\"a\"}}}]}}\n", try command(gpa, "+a"));
}

test "what the output asks for, and what it says" {
    const list = [_]Step{ .{ .after = "key?\n", .keys = "+a", .says = "+04" }, .{ .after = "key?\n", .keys = "+b", .says = "+05" }, .{ .after = "end", .keys = "+c" } };
    var p: Progress = .{ .list = &list };
    try testing.expectEqual(null, p.next("key?"));
    try testing.expectEqualStrings("+a", p.next("key?\n").?.keys);
    // One prompt, one step.
    try testing.expectEqual(null, p.next("key?\n"));
    try testing.expectEqualStrings("+b", p.next("key?\n  +04\r\nkey?\n").?.keys);
    try testing.expectEqual(null, Progress.wrong(&list, "key?\n  +04\r\nkey?\n+05\nend"));
    for ([_][2][]const u8{ .{ "key?\n+04\nkey?\n+06\nend", "+b" }, .{ "key?\n+04 -04\nkey?\n+05\nend", "+a" }, .{ "key?\n+04\nkey?\n+05", "+b" }, .{ "key?\n+04\n", "+b" }, .{ "key?\n+04\nkey?\n+05\n", "+c" }, .{ "", "+a" } }) |case| {
        try testing.expectEqualStrings(case[1], Progress.wrong(&list, case[0]).?[0].keys);
    }
}

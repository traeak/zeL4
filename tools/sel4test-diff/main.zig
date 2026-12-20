// SPDX-License-Identifier: BSD-2-Clause
//
// Compare sel4test's results on the reference C kernel and on zeL4, test by
// test. sel4test's output carries timings and addresses, so the logs are not
// compared line for line: each log is reduced to the list of tests it
// started, with a result for each, and to its final summary line.
//
// A test starts at "Starting test N: NAME" and runs to the next such line or
// to "Test suite ...". It failed if that span has a "Failure:" or "Error:"
// line or "Test NAME failed"; otherwise it passed. Both logs must reach the
// "Test suite" summary, start the same tests in the same order, and give
// each the same result, except the tests named with --flaky: their results
// depend on timing or host speed on either kernel, so a difference is
// reported but not counted. (The summary lines' pass counts are then not
// compared either; the per-test results cover them.)
//
// A test named with --require must be among those the reference ran, so that
// a build that leaves a configuration's tests out does not pass.
//
// A test named with --differs asks for something zeL4 does otherwise on
// purpose: it must pass on the reference and fail on zeL4.
//
// Usage: sel4test-diff [--flaky NAME]... [--require NAME]... [--differs NAME]... <reference.log> <zel4.log>

const std = @import("std");

pub const Result = enum { passed, failed };

pub const Test = struct { name: []const u8, result: Result };

pub const Run = struct {
    tests: []Test,
    /// The "Test suite ..." line, or null if the run did not get there.
    summary: ?[]const u8,
};

fn trimCR(line: []const u8) []const u8 {
    return std.mem.trimEnd(u8, line, "\r");
}

pub fn parse(arena: std.mem.Allocator, text: []const u8) !Run {
    var tests: std.ArrayList(Test) = .empty;
    var summary: ?[]const u8 = null;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        // A test's output can leave the next marker indented on its line
        // ("          Starting test 8: SYSCALL0010").
        const line = std.mem.trimStart(u8, trimCR(raw), " \t");
        if (std.mem.startsWith(u8, line, "Starting test suite")) continue;
        if (std.mem.startsWith(u8, line, "Starting test ")) {
            const colon = std.mem.indexOf(u8, line, ": ") orelse continue;
            try tests.append(arena, .{ .name = line[colon + 2 ..], .result = .passed });
            continue;
        }
        if (std.mem.startsWith(u8, line, "Test suite ")) {
            summary = line;
            break;
        }
        if (tests.items.len == 0) continue;
        const cur = &tests.items[tests.items.len - 1];
        if (std.mem.startsWith(u8, line, "Failure:") or std.mem.startsWith(u8, line, "Error:")) {
            cur.result = .failed;
        } else if (std.mem.startsWith(u8, line, "Test ") and std.mem.endsWith(u8, line, " failed")) {
            cur.result = .failed;
        }
    }
    return .{ .tests = tests.items, .summary = summary };
}

fn note(log: bool, comptime fmt: []const u8, args: anytype) void {
    if (log) std.debug.print(fmt, args);
}

fn isIn(names: []const []const u8, name: []const u8) bool {
    for (names) |f| if (std.mem.eql(u8, f, name)) return true;
    return false;
}

/// Prints each test of `required` that the run lacks; returns how many.
pub fn missing(run: Run, required: []const []const u8, log: bool) usize {
    var n: usize = 0;
    for (required) |name| {
        for (run.tests) |r| {
            if (std.mem.eql(u8, r.name, name)) break;
        } else {
            note(log, "{s}: required, but the reference did not run it\n", .{name});
            n += 1;
        }
    }
    return n;
}

/// Prints each difference; returns how many there were, not counting
/// result differences in the tests named in `flaky`. Those in `differs` must
/// pass on the reference and fail on zeL4.
pub fn compare(ref: Run, zel: Run, flaky: []const []const u8, differs: []const []const u8, log: bool) usize {
    var diffs: usize = 0;
    if (ref.summary == null) {
        note(log, "sel4test-diff: the reference run did not finish\n", .{});
        diffs += 1;
    }
    if (zel.summary == null) {
        note(log, "sel4test-diff: the zeL4 run did not finish\n", .{});
        diffs += 1;
    }
    const n = @min(ref.tests.len, zel.tests.len);
    for (0..n) |i| {
        const r = ref.tests[i];
        const z = zel.tests[i];
        if (!std.mem.eql(u8, r.name, z.name)) {
            note(log, "test {d}: reference ran {s}, zeL4 ran {s}\n", .{ i, r.name, z.name });
            diffs += 1;
        } else if (isIn(differs, r.name)) {
            const as_meant = r.result == .passed and z.result == .failed;
            note(log, "test {d} {s}: reference {t}, zeL4 {t}{s}\n", .{ i, r.name, r.result, z.result, if (as_meant) " (meant to differ; not counted)" else ", but should pass and fail" });
            diffs += @intFromBool(!as_meant);
        } else if (r.result != z.result) {
            const known = isIn(flaky, r.name);
            note(log, "test {d} {s}: reference {t}, zeL4 {t}{s}\n", .{ i, r.name, r.result, z.result, if (known) " (flaky; not counted)" else "" });
            diffs += @intFromBool(!known);
        }
    }
    for (ref.tests[n..], n..) |r, i| {
        note(log, "test {d} {s}: reference {t}, zeL4 did not run it\n", .{ i, r.name, r.result });
        diffs += 1;
    }
    for (zel.tests[n..], n..) |z, i| {
        note(log, "test {d} {s}: zeL4 {t}, the reference did not run it\n", .{ i, z.name, z.result });
        diffs += 1;
    }
    return diffs;
}

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var flaky: std.ArrayList([]const u8) = .empty;
    var required: std.ArrayList([]const u8) = .empty;
    var differs: std.ArrayList([]const u8) = .empty;
    var files: std.ArrayList([]const u8) = .empty;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--flaky") and i + 1 < args.len) {
            i += 1;
            try flaky.append(arena, args[i]);
        } else if (std.mem.eql(u8, args[i], "--require") and i + 1 < args.len) {
            i += 1;
            try required.append(arena, args[i]);
        } else if (std.mem.eql(u8, args[i], "--differs") and i + 1 < args.len) {
            i += 1;
            try differs.append(arena, args[i]);
        } else try files.append(arena, args[i]);
    }
    if (files.items.len != 2) {
        std.debug.print("usage: sel4test-diff [--flaky NAME]... [--require NAME]... [--differs NAME]... <reference.log> <zel4.log>\n", .{});
        return 2;
    }
    const cwd = std.Io.Dir.cwd();
    const ref = try parse(arena, try cwd.readFileAlloc(init.io, files.items[0], arena, .limited(64 << 20)));
    const zel = try parse(arena, try cwd.readFileAlloc(init.io, files.items[1], arena, .limited(64 << 20)));
    const diffs = compare(ref, zel, flaky.items, differs.items, true) + missing(ref, required.items, true) + missing(ref, differs.items, true);
    if (diffs != 0) {
        std.debug.print("sel4test-diff: {d} difference(s)\n", .{diffs});
        return 1;
    }
    var both: usize = 0;
    for (ref.tests, zel.tests) |r, z| both += @intFromBool(r.result == .failed and z.result == .failed);
    std.debug.print("sel4test-diff: {d} tests agree ({d} failing on both); reference \"{s}\", zeL4 \"{s}\"\n", .{ ref.tests.len - differs.items.len, both, ref.summary.?, zel.summary.? });
    return 0;
}

const sample =
    \\Starting test suite sel4test
    \\Starting test 0: Test that there are tests
    \\Starting test 1: SYSCALL0000
    \\some output
    \\          Starting test 8: SYSCALL0010
    \\Starting test 2: FRAMEEXPORTS0001
    \\Running test FRAMEEXPORTS0001 (Test that we can access all exported frames)
    \\    Failure: once at line 84 of file frames.c
    \\Test FRAMEEXPORTS0001 failed
    \\Starting test 3: IOPORTS1000
    \\Test IOPORTS1000 passed
    \\Test suite failed. 3/4 tests passed.
    \\
;

test "parse" {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    const run = try parse(a.allocator(), sample);
    try std.testing.expectEqual(5, run.tests.len);
    try std.testing.expectEqualStrings("SYSCALL0010", run.tests[2].name);
    try std.testing.expectEqualStrings("FRAMEEXPORTS0001", run.tests[3].name);
    try std.testing.expectEqual(Result.failed, run.tests[3].result);
    try std.testing.expectEqual(Result.passed, run.tests[4].result);
    try std.testing.expectEqualStrings("Test suite failed. 3/4 tests passed.", run.summary.?);
}

test "compare" {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    const ref = try parse(a.allocator(), sample);
    try std.testing.expectEqual(0, compare(ref, ref, &.{}, &.{}, false));
    // A test that fails only on zeL4, and a run that stops early.
    const worse = try parse(a.allocator(), std.mem.replaceOwned(u8, a.allocator(), sample, "Test IOPORTS1000 passed", "\tError: x") catch unreachable);
    try std.testing.expect(compare(ref, worse, &.{}, &.{}, false) != 0);
    try std.testing.expectEqual(0, compare(ref, worse, &.{"IOPORTS1000"}, &.{}, false));
    // Meant to differ: only this way round, and not the same result.
    try std.testing.expectEqual(0, compare(ref, worse, &.{}, &.{"IOPORTS1000"}, false));
    try std.testing.expectEqual(1, compare(worse, ref, &.{}, &.{"IOPORTS1000"}, false));
    try std.testing.expectEqual(1, compare(ref, ref, &.{}, &.{"IOPORTS1000"}, false));
    try std.testing.expectEqual(0, missing(ref, &.{"IOPORTS1000"}, false));
    try std.testing.expectEqual(1, missing(ref, &.{ "IOPORTS1000", "IOPT0001" }, false));
    const cut = try parse(a.allocator(), sample[0..std.mem.indexOf(u8, sample, "Starting test 3").?]);
    try std.testing.expect(compare(ref, cut, &.{"IOPORTS1000"}, &.{}, false) != 0);
}

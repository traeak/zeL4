// SPDX-License-Identifier: BSD-2-Clause
//
// cmpcheck: enforce zeL4's comparison rule. Ordering comparisons are
// written only with `<` and `<=`; `a > b` is written `b < a` and `a >= b`
// is written `b <= a` (AGENTS.md).
//
// Code is checked with the parser: every greater_than and greater_or_equal
// node is an error. Comments are checked textually: `>=`, and a `>` with
// whitespace on both sides, are errors (arrows such as `->` and `=>` are
// not); text in backquotes, which names an operator rather than using
// it, is skipped. String literals are not checked, so kernel output text ported
// from upstream (`"start > end"`) stays byte-identical.
//
// Usage: cmpcheck PATH...   (a directory is searched for .zig files)
// Exits 1 and lists each violation as file:line:col if any are found.

const std = @import("std");
const Ast = std.zig.Ast;

const Violation = struct { offset: usize, what: []const u8 };

/// Comparison operators in code.
fn checkCode(gpa: std.mem.Allocator, tree: *const Ast, out: *std.ArrayList(Violation)) !void {
    for (0..tree.nodes.len) |i| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
        const what: []const u8 = switch (tree.nodeTag(node)) {
            .greater_than => "`>` in code",
            .greater_or_equal => "`>=` in code",
            else => continue,
        };
        try out.append(gpa, .{ .offset = tree.tokenStart(tree.nodeMainToken(node)), .what = what });
    }
}

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r';
}

/// Comparison operators in one comment's text, which starts at `base`.
fn checkCommentText(gpa: std.mem.Allocator, src: []const u8, base: usize, end: usize, out: *std.ArrayList(Violation)) !void {
    var quoted = false;
    var i = base;
    while (i < end) : (i += 1) {
        if (src[i] == '`') quoted = !quoted;
        if (quoted or src[i] != '>') continue;
        if (i + 1 < end and src[i + 1] == '=') {
            if (base < i and src[i - 1] == '>') continue; // `>>=`
            try out.append(gpa, .{ .offset = i, .what = "`>=` in a comment" });
            continue;
        }
        const before_space = base < i and isSpace(src[i - 1]);
        const after_space = i + 1 == end or isSpace(src[i + 1]);
        if (before_space and after_space)
            try out.append(gpa, .{ .offset = i, .what = "`>` in a comment" });
    }
}

/// Comments: plain comments lie between tokens; doc comments are tokens.
fn checkComments(gpa: std.mem.Allocator, tree: *const Ast, out: *std.ArrayList(Violation)) !void {
    const src = tree.source;
    var gap_start: usize = 0;
    for (0..tree.tokens.len) |t| {
        const tok: Ast.TokenIndex = @intCast(t);
        const start = tree.tokenStart(tok);
        try checkGap(gpa, src, gap_start, start, out);
        const slice = tree.tokenSlice(tok);
        switch (tree.tokenTag(tok)) {
            .doc_comment, .container_doc_comment => try checkCommentText(gpa, src, start, start + slice.len, out),
            else => {},
        }
        gap_start = start + slice.len;
    }
}

/// The comments in the source between two tokens.
fn checkGap(gpa: std.mem.Allocator, src: []const u8, start: usize, end: usize, out: *std.ArrayList(Violation)) !void {
    var i = start;
    while (i + 1 < end) {
        if (src[i] == '/' and src[i + 1] == '/') {
            const eol = std.mem.indexOfScalarPos(u8, src[0..end], i, '\n') orelse end;
            try checkCommentText(gpa, src, i, eol, out);
            i = eol;
        } else i += 1;
    }
}

/// The violations in one source file, sorted by position.
pub fn check(gpa: std.mem.Allocator, src: [:0]const u8) !std.ArrayList(Violation) {
    var tree = try Ast.parse(gpa, src, .{});
    defer tree.deinit(gpa);
    var out: std.ArrayList(Violation) = .empty;
    errdefer out.deinit(gpa);
    if (tree.errors.len != 0) return error.ParseError;
    try checkCode(gpa, &tree, &out);
    try checkComments(gpa, &tree, &out);
    std.mem.sort(Violation, out.items, {}, struct {
        fn lt(_: void, a: Violation, b: Violation) bool {
            return a.offset < b.offset;
        }
    }.lt);
    return out;
}

fn checkFile(arena: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, path: []const u8, shown: []const u8) !usize {
    const src = try dir.readFileAllocOptions(io, path, arena, .limited(64 << 20), .of(u8), 0);
    const vs = check(arena, src) catch |err| {
        std.debug.print("{s}: {t}\n", .{ shown, err });
        return 1;
    };
    for (vs.items) |v| {
        const loc = std.zig.findLineColumn(src, v.offset);
        std.debug.print("{s}:{d}:{d}: {s}; write it with `<` or `<=`\n", .{ shown, loc.line + 1, loc.column + 1, v.what });
    }
    return vs.items.len;
}

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    const cwd = std.Io.Dir.cwd();
    var count: usize = 0;
    var files: usize = 0;
    for (args[1..]) |arg| {
        if (std.mem.endsWith(u8, arg, ".zig")) {
            count += try checkFile(arena, io, cwd, arg, arg);
            files += 1;
            continue;
        }
        var dir = try cwd.openDir(io, arg, .{ .iterate = true });
        defer dir.close(io);
        var walker = try dir.walk(arena);
        defer walker.deinit();
        while (try walker.next(io)) |e| {
            if (e.kind != .file or !std.mem.endsWith(u8, e.basename, ".zig")) continue;
            const shown = try std.fs.path.join(arena, &.{ arg, e.path });
            count += try checkFile(arena, io, dir, e.path, shown);
            files += 1;
        }
    }
    if (count != 0) {
        std.debug.print("cmpcheck: {d} violation(s)\n", .{count});
        return 1;
    }
    if (files == 0) {
        std.debug.print("cmpcheck: no files checked\n", .{});
        return 1;
    }
    return 0;
}

fn expectCount(src: [:0]const u8, n: usize) !void {
    var vs = try check(std.testing.allocator, src);
    defer vs.deinit(std.testing.allocator);
    try std.testing.expectEqual(n, vs.items.len);
}

test "code" {
    try expectCount("const a = b < c and b <= c;", 0);
    try expectCount("const a = b > c;", 1);
    try expectCount("const a = b >= c;", 1);
    try expectCount("const a = b >> c; const d = if (x) |y| y else e; const f = switch (g) { else => 1 };", 0);
    try expectCount("fn f() void { x >>= 1; }", 0);
}

test "strings are not checked" {
    try expectCount("const s = \"start > end\"; const t = \"a >= b\";", 0);
    try expectCount("const s =\n    \\\\a > b >= c\n;", 0);
}

test "comments" {
    try expectCount("// a > b\nconst x = 1;", 1);
    try expectCount("/// a >= b\nconst x = 1;", 1);
    try expectCount("//! x >= 1\n", 1);
    try expectCount("const x = 1; // trailing a > b\n", 1);
    try expectCount("// a -> b, x => y, a >> 2, <a>, a >>= 1\nconst x = 1;", 0);
    try expectCount("// the C operators `>` and `>=`, then a > b\nconst x = 1;", 1);
}

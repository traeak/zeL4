// SPDX-License-Identifier: BSD-2-Clause
//
// The subset of the C preprocessor that seL4's .bf files use, so bfgen needs no
// C tooling: #include of other .bf files, #ifdef/#ifndef/#if/#elif/#else/#endif,
// object-like #define/#undef with substitution in body lines, and #error.
//
// `#include` of a non-.bf header (config.h, sel4/config.h) is accepted and
// ignored: configuration arrives as defines on bfgen's command line instead.
// `/* ... */` comments are removed, as cpp does, and must close on their line.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Origin = struct { file: []const u8, line: u32 };

pub const Output = struct {
    /// Preprocessed text, one entry per kept line.
    lines: std.ArrayList([]const u8) = .empty,
    /// Where each kept line came from, for error messages.
    origins: std.ArrayList(Origin) = .empty,
};

pub const Error = error{ PreprocessFailed, OutOfMemory };

pub const Preprocessor = struct {
    arena: Allocator,
    io: Io,
    include_dirs: []const []const u8,
    /// Macro name -> replacement text ("" for a plain `-DNAME`).
    defines: std.StringHashMapUnmanaged([]const u8) = .empty,
    out: Output = .{},
    /// First diagnostic, if any.
    diag: ?[]const u8 = null,
    /// Every file read, for dependency tracking.
    files: std.ArrayList([]const u8) = .empty,
    depth: u32 = 0,

    pub fn define(pp: *Preprocessor, name: []const u8, value: []const u8) !void {
        try pp.defines.put(pp.arena, name, value);
    }

    /// Parse a command-line style `NAME` or `NAME=VALUE`.
    pub fn defineArg(pp: *Preprocessor, arg: []const u8) !void {
        if (std.mem.indexOfScalar(u8, arg, '=')) |eq| {
            try pp.define(arg[0..eq], arg[eq + 1 ..]);
        } else {
            try pp.define(arg, "1");
        }
    }

    fn fail(pp: *Preprocessor, origin: Origin, comptime fmt: []const u8, args: anytype) Error {
        if (pp.diag == null) {
            pp.diag = std.fmt.allocPrint(pp.arena, "{s}:{d}: " ++ fmt, .{ origin.file, origin.line } ++ args) catch "out of memory";
        }
        return error.PreprocessFailed;
    }

    pub fn processFile(pp: *Preprocessor, path: []const u8) Error!void {
        try pp.files.append(pp.arena, path);
        const text = Io.Dir.cwd().readFileAlloc(pp.io, path, pp.arena, .limited(16 << 20)) catch |err| {
            return pp.fail(.{ .file = path, .line = 0 }, "cannot read: {s}", .{@errorName(err)});
        };
        try pp.processText(path, text);
    }

    const Cond = struct {
        /// Lines in this branch are emitted.
        active: bool,
        /// Some branch of this #if chain has been taken.
        taken: bool,
        /// The enclosing region is active.
        parent_active: bool,
        seen_else: bool,
    };

    pub fn processText(pp: *Preprocessor, path: []const u8, text: []const u8) Error!void {
        pp.depth += 1;
        defer pp.depth -= 1;
        if (32 < pp.depth) return pp.fail(.{ .file = path, .line = 0 }, "#include nesting too deep", .{});

        var conds: std.ArrayList(Cond) = .empty;
        var line_no: u32 = 0;
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |raw_line| {
            line_no += 1;
            const origin: Origin = .{ .file = path, .line = line_no };
            const line = try pp.stripBlockComments(origin, std.mem.trimEnd(u8, raw_line, "\r"));
            const active = conds.items.len == 0 or conds.items[conds.items.len - 1].active;

            const trimmed = std.mem.trim(u8, line, " \t");
            if (trimmed.len == 0 or trimmed[0] != '#') {
                if (active) {
                    try pp.out.lines.append(pp.arena, try pp.substitute(line));
                    try pp.out.origins.append(pp.arena, origin);
                }
                continue;
            }

            // Directive: '#' then optional spaces then a name.
            const after_hash = std.mem.trimStart(u8, trimmed[1..], " \t");
            const name_end = std.mem.indexOfAny(u8, after_hash, " \t(") orelse after_hash.len;
            const directive = after_hash[0..name_end];
            const rest = std.mem.trim(u8, after_hash[name_end..], " \t");

            if (eql(directive, "ifdef") or eql(directive, "ifndef")) {
                const name = try identOnly(pp, origin, rest);
                var cond = pp.defines.contains(name);
                if (eql(directive, "ifndef")) cond = !cond;
                try conds.append(pp.arena, .{ .active = active and cond, .taken = cond, .parent_active = active, .seen_else = false });
            } else if (eql(directive, "if")) {
                const cond = if (active) try pp.evalCondition(origin, rest) else false;
                try conds.append(pp.arena, .{ .active = active and cond, .taken = cond, .parent_active = active, .seen_else = false });
            } else if (eql(directive, "elif")) {
                if (conds.items.len == 0) return pp.fail(origin, "#elif without #if", .{});
                const c = &conds.items[conds.items.len - 1];
                if (c.seen_else) return pp.fail(origin, "#elif after #else", .{});
                if (c.taken or !c.parent_active) {
                    c.active = false;
                } else {
                    const cond = try pp.evalCondition(origin, rest);
                    c.active = cond;
                    c.taken = cond;
                }
            } else if (eql(directive, "else")) {
                if (conds.items.len == 0) return pp.fail(origin, "#else without #if", .{});
                const c = &conds.items[conds.items.len - 1];
                if (c.seen_else) return pp.fail(origin, "duplicate #else", .{});
                c.seen_else = true;
                c.active = c.parent_active and !c.taken;
                c.taken = true;
            } else if (eql(directive, "endif")) {
                if (conds.items.len == 0) return pp.fail(origin, "#endif without #if", .{});
                _ = conds.pop();
            } else if (!active) {
                // Other directives in inactive regions are skipped unexamined, as in cpp.
            } else if (eql(directive, "include")) {
                try pp.include(origin, path, rest);
            } else if (eql(directive, "define")) {
                const name_len = identLen(rest);
                if (name_len == 0) return pp.fail(origin, "#define needs a name", .{});
                if (name_len < rest.len and rest[name_len] == '(')
                    return pp.fail(origin, "function-like macros are not supported", .{});
                try pp.define(rest[0..name_len], std.mem.trim(u8, rest[name_len..], " \t"));
            } else if (eql(directive, "undef")) {
                _ = pp.defines.remove(try identOnly(pp, origin, rest));
            } else if (eql(directive, "error")) {
                return pp.fail(origin, "#error {s}", .{rest});
            } else if (eql(directive, "pragma")) {
                // `#pragma once` and friends: nothing to do.
            } else {
                return pp.fail(origin, "unsupported directive #{s}", .{directive});
            }
        }
        if (conds.items.len != 0) return pp.fail(.{ .file = path, .line = line_no }, "unterminated #if", .{});
    }

    fn include(pp: *Preprocessor, origin: Origin, current: []const u8, spec: []const u8) Error!void {
        if (spec.len < 2) return pp.fail(origin, "malformed #include", .{});
        const close: u8 = switch (spec[0]) {
            '<' => '>',
            '"' => '"',
            else => return pp.fail(origin, "malformed #include", .{}),
        };
        const end = std.mem.indexOfScalarPos(u8, spec, 1, close) orelse return pp.fail(origin, "malformed #include", .{});
        const name = spec[1..end];
        if (!std.mem.endsWith(u8, name, ".bf")) return; // config headers: see file comment

        var candidates: std.ArrayList([]const u8) = .empty;
        if (close == '"') {
            if (std.fs.path.dirname(current)) |dir| try candidates.append(pp.arena, try std.fs.path.join(pp.arena, &.{ dir, name }));
        }
        for (pp.include_dirs) |dir| try candidates.append(pp.arena, try std.fs.path.join(pp.arena, &.{ dir, name }));
        for (candidates.items) |cand| {
            Io.Dir.cwd().access(pp.io, cand, .{}) catch continue;
            return pp.processFile(cand);
        }
        return pp.fail(origin, "cannot find included file {s}", .{name});
    }

    fn stripBlockComments(pp: *Preprocessor, origin: Origin, line: []const u8) Error![]const u8 {
        if (std.mem.indexOf(u8, line, "/*") == null) return line;
        var buf: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (std.mem.indexOfPos(u8, line, i, "/*")) |start| {
            const end = std.mem.indexOfPos(u8, line, start + 2, "*/") orelse
                return pp.fail(origin, "multi-line /* */ comments are not supported", .{});
            try buf.appendSlice(pp.arena, line[i..start]);
            try buf.append(pp.arena, ' ');
            i = end + 2;
        }
        try buf.appendSlice(pp.arena, line[i..]);
        return buf.items;
    }

    /// Replace identifiers that name object-like macros, repeatedly (bounded),
    /// so chains like `#define A B` / `#define B c` resolve as in cpp.
    fn substitute(pp: *Preprocessor, line: []const u8) Error![]const u8 {
        var cur = line;
        var round: u32 = 0;
        while (round < 16) : (round += 1) {
            var changed = false;
            var buf: std.ArrayList(u8) = .empty;
            var i: usize = 0;
            while (i < cur.len) {
                const c = cur[i];
                if (isIdentStart(c)) {
                    const n = identLen(cur[i..]);
                    const word = cur[i .. i + n];
                    if (pp.defines.get(word)) |rep| {
                        try buf.appendSlice(pp.arena, rep);
                        changed = true;
                    } else {
                        try buf.appendSlice(pp.arena, word);
                    }
                    i += n;
                } else if (std.ascii.isDigit(c)) {
                    // Skip whole numbers so hex digits are never taken as identifiers.
                    const start = i;
                    while (i < cur.len and (std.ascii.isAlphanumeric(cur[i]) or cur[i] == '_')) i += 1;
                    try buf.appendSlice(pp.arena, cur[start..i]);
                } else {
                    try buf.append(pp.arena, c);
                    i += 1;
                }
            }
            if (!changed) return cur;
            cur = buf.items;
        }
        return cur;
    }

    // ---- #if expressions: integers, identifiers (0 if undefined), defined(),
    // `!` `~` unary `-`, `*` `/` `%`, `+` `-`, `<` `<=` `>` `>=`, `==` `!=`, `&&`,
    // `||`, parentheses.

    fn evalCondition(pp: *Preprocessor, origin: Origin, expr: []const u8) Error!bool {
        var p: ExprParser = .{ .pp = pp, .origin = origin, .src = expr };
        const v = try p.parseOr();
        p.skipSpace();
        if (p.pos != p.src.len) return pp.fail(origin, "unexpected text in #if: {s}", .{p.src[p.pos..]});
        return v != 0;
    }

    const ExprParser = struct {
        pp: *Preprocessor,
        origin: Origin,
        src: []const u8,
        pos: usize = 0,
        depth: u32 = 0,

        fn skipSpace(p: *ExprParser) void {
            while (p.pos < p.src.len and (p.src[p.pos] == ' ' or p.src[p.pos] == '\t')) p.pos += 1;
        }

        fn eat(p: *ExprParser, tok: []const u8) bool {
            p.skipSpace();
            if (std.mem.startsWith(u8, p.src[p.pos..], tok)) {
                p.pos += tok.len;
                return true;
            }
            return false;
        }

        fn parseOr(p: *ExprParser) Error!i64 {
            var v = try p.parseAnd();
            while (p.eat("||")) {
                const r = try p.parseAnd();
                v = @intFromBool(v != 0 or r != 0);
            }
            return v;
        }

        fn parseAnd(p: *ExprParser) Error!i64 {
            var v = try p.parseEq();
            while (p.eat("&&")) {
                const r = try p.parseEq();
                v = @intFromBool(v != 0 and r != 0);
            }
            return v;
        }

        fn parseEq(p: *ExprParser) Error!i64 {
            var v = try p.parseRel();
            while (true) {
                if (p.eat("==")) {
                    v = @intFromBool(v == try p.parseRel());
                } else if (p.eat("!=")) {
                    v = @intFromBool(v != try p.parseRel());
                } else return v;
            }
        }

        fn parseRel(p: *ExprParser) Error!i64 {
            var v = try p.parseAdd();
            while (true) {
                if (p.eat("<=")) {
                    v = @intFromBool(v <= try p.parseAdd());
                } else if (p.eat(">=")) {
                    v = @intFromBool(try p.parseAdd() <= v);
                } else if (p.eat("<")) {
                    v = @intFromBool(v < try p.parseAdd());
                } else if (p.eat(">")) {
                    v = @intFromBool(try p.parseAdd() < v);
                } else return v;
            }
        }

        fn parseAdd(p: *ExprParser) Error!i64 {
            var v = try p.parseMul();
            while (true) {
                if (p.eat("+")) {
                    v +%= try p.parseMul();
                } else if (p.eat("-")) {
                    v -%= try p.parseMul();
                } else return v;
            }
        }

        fn parseMul(p: *ExprParser) Error!i64 {
            var v = try p.parseUnary();
            while (true) {
                if (p.eat("*")) {
                    v *%= try p.parseUnary();
                } else if (p.eat("/") or p.eat("%")) {
                    const op = p.src[p.pos - 1];
                    const r = try p.parseUnary();
                    if (r == 0) return p.pp.fail(p.origin, "division by zero in #if", .{});
                    v = if (op == '/') @divTrunc(v, r) else @rem(v, r);
                } else return v;
            }
        }

        fn parseUnary(p: *ExprParser) Error!i64 {
            if (p.eat("!")) return @intFromBool(try p.parseUnary() == 0);
            if (p.eat("~")) return ~(try p.parseUnary());
            if (p.eat("-")) return -%(try p.parseUnary());
            if (p.eat("+")) return p.parseUnary();
            return p.parsePrimary();
        }

        fn parsePrimary(p: *ExprParser) Error!i64 {
            p.skipSpace();
            if (p.eat("(")) {
                const v = try p.parseOr();
                if (!p.eat(")")) return p.pp.fail(p.origin, "missing ) in #if", .{});
                return v;
            }
            if (p.src.len <= p.pos) return p.pp.fail(p.origin, "incomplete #if expression", .{});
            const c = p.src[p.pos];
            if (std.ascii.isDigit(c)) {
                const start = p.pos;
                while (p.pos < p.src.len and std.ascii.isAlphanumeric(p.src[p.pos])) p.pos += 1;
                return parseCInt(p.src[start..p.pos]) orelse p.pp.fail(p.origin, "bad number in #if: {s}", .{p.src[start..p.pos]});
            }
            if (isIdentStart(c)) {
                const n = identLen(p.src[p.pos..]);
                const word = p.src[p.pos .. p.pos + n];
                p.pos += n;
                if (eql(word, "defined")) {
                    const paren = p.eat("(");
                    p.skipSpace();
                    const m = identLen(p.src[p.pos..]);
                    if (m == 0) return p.pp.fail(p.origin, "defined needs a name", .{});
                    const name = p.src[p.pos .. p.pos + m];
                    p.pos += m;
                    if (paren and !p.eat(")")) return p.pp.fail(p.origin, "missing ) after defined", .{});
                    return @intFromBool(p.pp.defines.contains(name));
                }
                const value = p.pp.defines.get(word) orelse return 0;
                if (16 < p.depth) return p.pp.fail(p.origin, "macro expansion too deep in #if", .{});
                var sub: ExprParser = .{ .pp = p.pp, .origin = p.origin, .src = value, .depth = p.depth + 1 };
                if (std.mem.trim(u8, value, " \t").len == 0) return 0;
                const v = try sub.parseOr();
                sub.skipSpace();
                if (sub.pos != sub.src.len) return p.pp.fail(p.origin, "macro {s} is not an integer expression", .{word});
                return v;
            }
            return p.pp.fail(p.origin, "unexpected character in #if: {c}", .{c});
        }
    };
};

fn parseCInt(s: []const u8) ?i64 {
    var t = s;
    while (0 < t.len and (t[t.len - 1] == 'u' or t[t.len - 1] == 'U' or t[t.len - 1] == 'l' or t[t.len - 1] == 'L')) t = t[0 .. t.len - 1];
    if (std.mem.startsWith(u8, t, "0x") or std.mem.startsWith(u8, t, "0X")) return std.fmt.parseInt(i64, t[2..], 16) catch null;
    if (1 < t.len and t[0] == '0') return std.fmt.parseInt(i64, t[1..], 8) catch null;
    return std.fmt.parseInt(i64, t, 10) catch null;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn isIdentStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_';
}

fn identLen(s: []const u8) usize {
    if (s.len == 0 or !isIdentStart(s[0])) return 0;
    var n: usize = 1;
    while (n < s.len and (std.ascii.isAlphanumeric(s[n]) or s[n] == '_')) n += 1;
    return n;
}

fn identOnly(pp: *Preprocessor, origin: Origin, rest: []const u8) Error![]const u8 {
    const n = identLen(rest);
    if (n == 0 or std.mem.trim(u8, rest[n..], " \t").len != 0) return pp.fail(origin, "expected a single identifier, got: {s}", .{rest});
    return rest[0..n];
}

// ---- tests ------------------------------------------------------------------

fn runText(text: []const u8, defs: []const []const u8) ![]const u8 {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    errdefer arena.deinit();
    var pp: Preprocessor = .{ .arena = arena.allocator(), .io = std.testing.io, .include_dirs = &.{} };
    for (defs) |d| try pp.defineArg(d);
    try pp.processText("t.bf", text);
    const joined = try std.mem.join(std.testing.allocator, "\n", pp.out.lines.items);
    arena.deinit();
    return joined;
}

test "ifdef, else, nesting" {
    const src =
        \\a
        \\#ifdef X
        \\b
        \\#ifndef Y
        \\c
        \\#else /* Y */
        \\d
        \\#endif
        \\#else
        \\e
        \\#endif
    ;
    const with_x = try runText(src, &.{"X"});
    defer std.testing.allocator.free(with_x);
    try std.testing.expectEqualStrings("a\nb\nc", with_x);
    const with_xy = try runText(src, &.{ "X", "Y" });
    defer std.testing.allocator.free(with_xy);
    try std.testing.expectEqualStrings("a\nb\nd", with_xy);
    const none = try runText(src, &.{});
    defer std.testing.allocator.free(none);
    try std.testing.expectEqualStrings("a\ne", none);
}

test "#if expressions and #elif" {
    const src =
        \\#if (CONFIG_PT_LEVELS == 3)
        \\three
        \\#elif defined(CONFIG_A) && !defined(CONFIG_B)
        \\a
        \\#else
        \\other
        \\#endif
    ;
    const t3 = try runText(src, &.{"CONFIG_PT_LEVELS=3"});
    defer std.testing.allocator.free(t3);
    try std.testing.expectEqualStrings("three", t3);
    const ta = try runText(src, &.{ "CONFIG_PT_LEVELS=4", "CONFIG_A" });
    defer std.testing.allocator.free(ta);
    try std.testing.expectEqualStrings("a", ta);
    const to = try runText(src, &.{ "CONFIG_A", "CONFIG_B" });
    defer std.testing.allocator.free(to);
    try std.testing.expectEqualStrings("other", to);
}

test "object-like defines substitute identifiers, not numbers" {
    const src =
        \\#define pdeS2 pde
        \\block pdeS2_x { field pdeS2 0x1pdeS2 }
        \\tag pdeS2 1
    ;
    const out = try runText(src, &.{});
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("block pdeS2_x { field pde 0x1pdeS2 }\ntag pde 1", out);
}

test "#error in an active region fails, in an inactive one does not" {
    try std.testing.expectError(error.PreprocessFailed, runText("#error no", &.{}));
    const ok = try runText("#ifdef X\n#error no\n#endif\nok", &.{});
    defer std.testing.allocator.free(ok);
    try std.testing.expectEqualStrings("ok", ok);
}

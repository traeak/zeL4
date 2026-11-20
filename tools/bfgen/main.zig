// SPDX-License-Identifier: BSD-2-Clause
//
// Derived from seL4's tools/bitfield_gen.py:
//   Copyright 2022, Proofcraft Pty Ltd
//   Copyright 2020, Data61, CSIRO (ABN 41 687 119 230)
//
// bfgen: seL4 bitfield specifications (.bf) to Zig. Replaces seL4's
// tools/bitfield_gen.py plus the C preprocessor pass in front of it.
//
// Usage:
//   bfgen [-I dir]... [-D NAME[=VALUE]]... [--source NAME] <in.bf> -o <out.zig>
//         [--depfile <file>]                        write a Makefile-style list of inputs
//         [--check-pbf <file>]                      compare preprocessing with cpp's output
//         [--difftest <out.zig> --oracle-header <h>] emit a test against upstream's C
//
// --check-pbf lexes both bfgen's preprocessed text and the given file (cpp -P
// output from the reference build) and fails unless the token streams match.
// --oracle-header names the unpruned header from bitfield_gen.py; bfgen fails
// unless the C functions it covers are exactly the ones defined there.

const std = @import("std");
const pp = @import("pp.zig");
const parse = @import("parse.zig");
const model = @import("model.zig");
const emit = @import("emit.zig");
const difftest = @import("difftest.zig");

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var include_dirs: std.ArrayList([]const u8) = .empty;
    var defines: std.ArrayList([]const u8) = .empty;
    var input: ?[]const u8 = null;
    var output: ?[]const u8 = null;
    var source: ?[]const u8 = null;
    var check_pbf: ?[]const u8 = null;
    var difftest_out: ?[]const u8 = null;
    var oracle_header: ?[]const u8 = null;
    var depfile: ?[]const u8 = null;

    // Options take a value as the next argument, as `--opt=value`, or (short
    // options) attached as `-Ivalue`.
    const opts = [_][]const u8{ "-I", "-D", "-o", "--source", "--check-pbf", "--difftest", "--oracle-header", "--depfile" };
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        var opt: ?[]const u8 = null;
        var value: ?[]const u8 = null;
        for (opts) |o| {
            if (std.mem.eql(u8, a, o)) {
                opt = o;
                i += 1;
                if (args.len <= i) return usage("missing value for option");
                value = args[i];
                break;
            }
            const long = 2 < o.len;
            if (long and o.len < a.len and std.mem.startsWith(u8, a, o) and a[o.len] == '=') {
                opt = o;
                value = a[o.len + 1 ..];
                break;
            }
            if (!long and 2 < a.len and std.mem.startsWith(u8, a, o)) {
                opt = o;
                value = a[2..];
                break;
            }
        }
        if (opt) |o| {
            const v = value.?;
            if (std.mem.eql(u8, o, "-I")) {
                try include_dirs.append(arena, v);
            } else if (std.mem.eql(u8, o, "-D")) {
                try defines.append(arena, v);
            } else if (std.mem.eql(u8, o, "-o")) {
                output = v;
            } else if (std.mem.eql(u8, o, "--source")) {
                source = v;
            } else if (std.mem.eql(u8, o, "--check-pbf")) {
                check_pbf = v;
            } else if (std.mem.eql(u8, o, "--difftest")) {
                difftest_out = v;
            } else if (std.mem.eql(u8, o, "--oracle-header")) {
                oracle_header = v;
            } else {
                depfile = v;
            }
        } else if (0 < a.len and a[0] == '-') {
            return usage("unknown option");
        } else if (input == null) {
            input = a;
        } else return usage("more than one input file");
    }
    const in_path = input orelse return usage("no input file");
    const out_path = output orelse return usage("no -o output");
    if ((difftest_out == null) != (oracle_header == null)) return usage("--difftest and --oracle-header go together");

    // Preprocess.
    var p: pp.Preprocessor = .{ .arena = arena, .io = io, .include_dirs = include_dirs.items };
    for (defines.items) |d| try p.defineArg(d);
    p.processFile(in_path) catch return die(p.diag orelse "preprocessing failed");
    if (depfile) |dep_path| {
        var dw: std.Io.Writer.Allocating = .init(arena);
        try dw.writer.print("{s}:", .{out_path});
        for (p.files.items) |f| try dw.writer.print(" {s}", .{f});
        try dw.writer.writeAll("\n");
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dep_path, .data = dw.written() });
    }

    // Parse.
    var diag: parse.Diag = .{};
    const toks = parse.lex(arena, &diag, p.out) catch return die(diag.msg orelse "lexing failed");

    if (check_pbf) |pbf_path| {
        if (try comparePbf(arena, io, toks, pbf_path)) |msg| return die(msg);
    }

    var parser: parse.Parser = .{ .arena = arena, .diag = &diag, .toks = toks };
    const entities = parser.parseSpec() catch return die(diag.msg orelse "parse failed");

    var model_diag: ?[]const u8 = null;
    const spec = model.build(arena, entities, &model_diag) catch return die(model_diag orelse "invalid specification");

    // Emit.
    var aw: std.Io.Writer.Allocating = .init(arena);
    try emit.emit(&aw.writer, spec, source orelse std.fs.path.basename(in_path));
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = out_path, .data = aw.written() });

    if (difftest_out) |dt_path| {
        const header = std.Io.Dir.cwd().readFileAlloc(io, oracle_header.?, arena, .limited(64 << 20)) catch |err| {
            return die(try std.fmt.allocPrint(arena, "cannot read {s}: {s}", .{ oracle_header.?, @errorName(err) }));
        };
        if (try compareNames(arena, try emit.cNames(arena, spec), try difftest.headerNames(arena, header))) |msg| return die(msg);
        var dw: std.Io.Writer.Allocating = .init(arena);
        try difftest.generate(&dw.writer, spec, source orelse std.fs.path.basename(in_path));
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dt_path, .data = dw.written() });
    }
    return 0;
}

fn comparePbf(arena: std.mem.Allocator, io: std.Io, ours: []const parse.Token, pbf_path: []const u8) !?[]const u8 {
    const text = std.Io.Dir.cwd().readFileAlloc(io, pbf_path, arena, .limited(16 << 20)) catch |err| {
        return try std.fmt.allocPrint(arena, "cannot read {s}: {s}", .{ pbf_path, @errorName(err) });
    };
    var out: pp.Output = .{};
    var it = std.mem.splitScalar(u8, text, '\n');
    var n: u32 = 0;
    while (it.next()) |line| {
        n += 1;
        try out.lines.append(arena, line);
        try out.origins.append(arena, .{ .file = pbf_path, .line = n });
    }
    var diag: parse.Diag = .{};
    const theirs = parse.lex(arena, &diag, out) catch return diag.msg orelse "lexing reference failed";
    const len = @min(ours.len, theirs.len);
    for (0..len) |k| {
        const a = ours[k];
        const b = theirs[k];
        if (a.kind != b.kind or !std.mem.eql(u8, a.text, b.text)) {
            return try std.fmt.allocPrint(arena, "preprocessing differs from {s}: token {d} is '{s}' ({s}:{d}) but reference has '{s}' (line {d})", .{ pbf_path, k, a.text, a.origin.file, a.origin.line, b.text, b.origin.line });
        }
    }
    if (ours.len != theirs.len) {
        return try std.fmt.allocPrint(arena, "preprocessing differs from {s}: {d} tokens vs {d} in reference", .{ pbf_path, ours.len, theirs.len });
    }
    return null;
}

fn compareNames(arena: std.mem.Allocator, ours: []const []const u8, theirs: []const []const u8) !?[]const u8 {
    var a: std.StringHashMapUnmanaged(void) = .empty;
    for (ours) |n| try a.put(arena, n, {});
    var b: std.StringHashMapUnmanaged(void) = .empty;
    for (theirs) |n| try b.put(arena, n, {});
    var msg: std.Io.Writer.Allocating = .init(arena);
    var missing: usize = 0;
    for (theirs) |n| if (!a.contains(n)) {
        missing += 1;
        if (missing <= 10) try msg.writer.print("\n  not generated by bfgen: {s}", .{n});
    };
    var extra: usize = 0;
    for (ours) |n| if (!b.contains(n)) {
        extra += 1;
        if (extra <= 10) try msg.writer.print("\n  not in oracle header: {s}", .{n});
    };
    if (missing == 0 and extra == 0) return null;
    return try std.fmt.allocPrint(arena, "function sets differ ({d} missing, {d} extra):{s}", .{ missing, extra, msg.written() });
}

fn usage(why: []const u8) u8 {
    std.debug.print(
        \\bfgen: {s}
        \\usage: bfgen [-I dir]... [-D NAME[=VALUE]]... [--source NAME] <in.bf> -o <out.zig>
        \\             [--depfile <file>] [--check-pbf <cpp-output>]
        \\             [--difftest <out.zig> --oracle-header <h>]
        \\
    , .{why});
    return 2;
}

fn die(msg: []const u8) u8 {
    std.debug.print("bfgen: {s}\n", .{msg});
    return 1;
}

test {
    _ = pp;
    _ = parse;
}

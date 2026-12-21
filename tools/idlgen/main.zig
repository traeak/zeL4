// SPDX-License-Identifier: BSD-2-Clause
//
// Derived from seL4's tools/syscall_header_gen.py, tools/invocation_header_gen.py
// and tools/condition.py (BSD-2-Clause or GPL-2.0-only; used here under BSD-2-Clause):
//   Copyright 2020, Data61, CSIRO (ABN 41 687 119 230)
//   Copyright 2022, seL4 Project a Series of LF Projects, LLC
//
// idlgen: seL4's syscall and invocation definitions (XML) to Zig. Replaces
// seL4's tools/syscall_header_gen.py and tools/invocation_header_gen.py.
//
// Usage:
//   idlgen [-D NAME[=VALUE]]... --syscalls <syscall.xml>
//          --invocations <object-api.xml>
//          --sel4-arch-invocations <object-api-sel4-arch.xml>
//          --arch-invocations <object-api-arch.xml>
//          -o <out.zig> [--difftest <out_test.zig>] [--stubs <client.zig>]
//          [--typed <caps.zig>]
//
// Semantics follow the Python generators exactly:
//   - Syscalls: the api-master (or api-mcs, if CONFIG_KERNEL_MCS) list, then
//     the debug lists, numbered -1, -2, ... in that order regardless of which
//     conditions hold; a condition only decides whether an entry exists.
//     SYSCALL_MAX is -1, SYSCALL_MIN is minus the number of API syscalls.
//   - Invocation labels: InvalidInvocation = 0, then every method of the
//     generic file, then sel4_arch, then arch, numbered consecutively over the
//     entries whose condition holds. Only a method's own <condition> counts
//     (not its interface's). Methods with the same id and condition appear
//     once; the same id under different conditions is one entry per condition.
//
// Method parameters are parsed and kept for libsel4 stub generation (M5).

const std = @import("std");
const xml = @import("xml.zig");
const stubs = @import("stubs.zig");
const typed = @import("typed.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

pub const Cond = union(enum) {
    always,
    config: []const u8,
    not: *const Cond,
    all: []const Cond,
    any: []const Cond,

    pub fn eval(c: Cond, defined: *const std.StringHashMapUnmanaged([]const u8)) bool {
        return switch (c) {
            .always => true,
            .config => |v| defined.contains(v),
            .not => |x| !x.eval(defined),
            .all => |xs| for (xs) |x| {
                if (!x.eval(defined)) break false;
            } else true,
            .any => |xs| for (xs) |x| {
                if (x.eval(defined)) break true;
            } else false,
        };
    }

    /// Canonical text, used to deduplicate methods by id + condition.
    pub fn format(c: Cond, w: *Writer) Writer.Error!void {
        switch (c) {
            .always => {},
            .config => |v| try w.print("defined({s})", .{v}),
            .not => |x| try w.print("!{f}", .{x.*}),
            .all, .any => |xs| {
                try w.writeAll("(");
                for (xs, 0..) |x, i| {
                    if (0 < i) try w.writeAll(if (c == .all) " && " else " || ");
                    try w.print("{f}", .{x});
                }
                try w.writeAll(")");
            },
        }
    }
};

pub const Param = struct { name: []const u8, type: []const u8, dir: []const u8 };

pub const Method = struct {
    id: []const u8,
    name: []const u8,
    interface: []const u8,
    cond: Cond,
    params: []const Param,
};

pub const Syscall = struct { name: []const u8, number: i64, cond: Cond };

const Ctx = struct {
    arena: Allocator,
    path: []const u8 = "",
    msg: ?[]const u8 = null,

    fn fail(c: *Ctx, line: u32, comptime fmt: []const u8, args: anytype) error{ IdlFailed, OutOfMemory } {
        if (c.msg == null) c.msg = try std.fmt.allocPrint(c.arena, "{s}:{d}: " ++ fmt, .{ c.path, line } ++ args);
        return error.IdlFailed;
    }
};

const Error = error{ IdlFailed, OutOfMemory };

fn parseCondExpr(c: *Ctx, e: *const xml.Element) Error!Cond {
    if (std.mem.eql(u8, e.tag, "config")) {
        const v = e.attr("var") orelse return c.fail(e.line, "<config> without var", .{});
        if (v.len == 0) return c.fail(e.line, "missing or empty config variable", .{});
        return .{ .config = v };
    }
    if (std.mem.eql(u8, e.tag, "not")) {
        if (e.children.len != 1) return c.fail(e.line, "<not> takes one operand", .{});
        const x = try c.arena.create(Cond);
        x.* = try parseCondExpr(c, e.children[0]);
        return .{ .not = x };
    }
    const is_and = std.mem.eql(u8, e.tag, "and");
    if (is_and or std.mem.eql(u8, e.tag, "or")) {
        var xs = try c.arena.alloc(Cond, e.children.len);
        for (e.children, 0..) |ch, i| xs[i] = try parseCondExpr(c, ch);
        return if (is_and) .{ .all = xs } else .{ .any = xs };
    }
    return c.fail(e.line, "unrecognized element <{s}> in condition", .{e.tag});
}

/// The condition of an element: its <condition> child (at most one).
fn conditionOf(c: *Ctx, e: *const xml.Element) Error!Cond {
    const conds = try e.childrenNamed(c.arena, "condition");
    if (conds.len == 0) return .always;
    if (1 < conds.len) return c.fail(e.line, "more than one <condition>", .{});
    const cond = conds[0];
    if (cond.children.len == 0) return .always;
    if (cond.children.len != 1) return c.fail(cond.line, "<condition> takes one expression", .{});
    return parseCondExpr(c, cond.children[0]);
}

fn load(c: *Ctx, io: std.Io, path: []const u8) Error!*xml.Element {
    c.path = path;
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, c.arena, .limited(16 << 20)) catch |err|
        return c.fail(0, "cannot read: {s}", .{@errorName(err)});
    var p: xml.Parser = .{ .arena = c.arena, .src = text };
    return p.parseDocument() catch |err| switch (err) {
        error.XmlSyntax => c.fail(p.err_line, "XML syntax error: {s}", .{p.err_msg}),
        error.OutOfMemory => error.OutOfMemory,
    };
}

pub fn parseSyscalls(c: *Ctx, root: *const xml.Element, mcs: bool) Error!struct { all: []Syscall, api_count: usize } {
    const api_tag = if (mcs) "api-mcs" else "api-master";
    const apis = try root.descendantsNamed(c.arena, api_tag);
    if (apis.len != 1) return c.fail(root.line, "expected exactly one <{s}>", .{api_tag});
    const api_configs = try apis[0].descendantsNamed(c.arena, "config");
    if (api_configs.len != 1) return c.fail(apis[0].line, "<{s}> supports exactly one <config>", .{api_tag});

    var out: std.ArrayList(Syscall) = .empty;
    var number: i64 = -1;
    var api_count: usize = 0;
    var lists: std.ArrayList(*const xml.Element) = .empty;
    try lists.append(c.arena, apis[0]);
    const debugs = try root.descendantsNamed(c.arena, "debug");
    if (debugs.len == 1) try lists.append(c.arena, debugs[0]);
    for (lists.items, 0..) |list, li| {
        for (try list.descendantsNamed(c.arena, "config")) |cfg| {
            const cond = try conditionOf(c, cfg);
            for (try cfg.descendantsNamed(c.arena, "syscall")) |sc| {
                const name = sc.attr("name") orelse return c.fail(sc.line, "<syscall> without name", .{});
                try out.append(c.arena, .{ .name = name, .number = number, .cond = cond });
                number -= 1;
                if (li == 0) api_count += 1;
            }
        }
    }
    return .{ .all = out.items, .api_count = api_count };
}

/// Every syscall name in the file, from both API variants and debug, for
/// presence checks in the difftest.
fn allSyscallNames(c: *Ctx, root: *const xml.Element) Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (try root.descendantsNamed(c.arena, "syscall")) |sc| {
        const name = sc.attr("name") orelse continue;
        for (out.items) |n| {
            if (std.mem.eql(u8, n, name)) break;
        } else try out.append(c.arena, name);
    }
    return out.items;
}

pub fn parseMethods(c: *Ctx, root: *const xml.Element) Error![]Method {
    var out: std.ArrayList(Method) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (try root.descendantsNamed(c.arena, "interface")) |iface| {
        const iname = iface.attr("name") orelse return c.fail(iface.line, "<interface> without name", .{});
        for (try iface.childrenNamed(c.arena, "method")) |m| {
            const id = m.attr("id") orelse return c.fail(m.line, "<method> without id", .{});
            const cond = try conditionOf(c, m);
            const uid = try std.fmt.allocPrint(c.arena, "{s}{f}", .{ id, cond });
            if (seen.contains(uid)) {
                const dup = m.attr("duplicate") orelse "";
                if (!std.mem.eql(u8, dup, "true") and !std.mem.eql(u8, dup, "1"))
                    return c.fail(m.line, "implicit duplicate id '{s}'", .{id});
                continue;
            }
            try seen.put(c.arena, uid, {});
            var params: std.ArrayList(Param) = .empty;
            for (try m.childrenNamed(c.arena, "param")) |p| {
                try params.append(c.arena, .{
                    .name = p.attr("name") orelse return c.fail(p.line, "<param> without name", .{}),
                    .type = p.attr("type") orelse return c.fail(p.line, "<param> without type", .{}),
                    .dir = p.attr("dir") orelse "in",
                });
            }
            try out.append(c.arena, .{ .id = id, .name = m.attr("name") orelse id, .interface = iname, .cond = cond, .params = params.items });
        }
    }
    return out.items;
}

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var defined: std.StringHashMapUnmanaged([]const u8) = .empty;
    var paths: struct { syscalls: ?[]const u8 = null, generic: ?[]const u8 = null, sel4_arch: ?[]const u8 = null, arch: ?[]const u8 = null, out: ?[]const u8 = null, difftest: ?[]const u8 = null, stubs: ?[]const u8 = null, typed: ?[]const u8 = null } = .{};

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        const Opt = struct { flag: []const u8, slot: *?[]const u8 };
        const opts = [_]Opt{
            .{ .flag = "--syscalls", .slot = &paths.syscalls },
            .{ .flag = "--invocations", .slot = &paths.generic },
            .{ .flag = "--sel4-arch-invocations", .slot = &paths.sel4_arch },
            .{ .flag = "--arch-invocations", .slot = &paths.arch },
            .{ .flag = "-o", .slot = &paths.out },
            .{ .flag = "--difftest", .slot = &paths.difftest },
            .{ .flag = "--stubs", .slot = &paths.stubs },
            .{ .flag = "--typed", .slot = &paths.typed },
        };
        var handled = false;
        for (opts) |o| {
            if (std.mem.eql(u8, a, o.flag)) {
                i += 1;
                if (args.len <= i) return usage("missing value");
                o.slot.* = args[i];
                handled = true;
            } else if (std.mem.startsWith(u8, a, o.flag) and o.flag.len < a.len and (o.flag.len == 2 or a[o.flag.len] == '=')) {
                o.slot.* = a[o.flag.len + @intFromBool(2 < o.flag.len) ..];
                handled = true;
            }
            if (handled) break;
        }
        if (handled) continue;
        if (std.mem.eql(u8, a, "-D")) {
            i += 1;
            if (args.len <= i) return usage("missing value");
            try define(arena, &defined, args[i]);
        } else if (std.mem.startsWith(u8, a, "-D")) {
            try define(arena, &defined, a[2..]);
        } else return usage("unknown argument");
    }
    const out_path = paths.out orelse return usage("no -o output");

    var c: Ctx = .{ .arena = arena };
    const result = run(&c, io, &defined, paths.syscalls orelse return usage("no --syscalls"), .{
        paths.generic orelse return usage("no --invocations"),
        paths.sel4_arch orelse return usage("no --sel4-arch-invocations"),
        paths.arch orelse return usage("no --arch-invocations"),
    }) catch |err| switch (err) {
        error.IdlFailed => return die(c.msg.?),
        else => return err,
    };

    var aw: std.Io.Writer.Allocating = .init(arena);
    try emit(&aw.writer, result);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = out_path, .data = aw.written() });
    if (paths.stubs) |sp| {
        var sw: std.Io.Writer.Allocating = .init(arena);
        emitStubs(&c, &sw.writer, result) catch |err| switch (err) {
            error.IdlFailed => return die(c.msg.?),
            else => return err,
        };
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = sp, .data = sw.written() });
    }
    if (paths.typed) |tp| {
        var tw: std.Io.Writer.Allocating = .init(arena);
        const list = stubList(&c, result) catch |err| switch (err) {
            error.IdlFailed => return die(c.msg.?),
            else => return err,
        };
        try typed.emit(&tw.writer, list);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = tp, .data = tw.written() });
    }
    if (paths.difftest) |dt| {
        var dw: std.Io.Writer.Allocating = .init(arena);
        try emitDifftest(&dw.writer, result);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dt, .data = dw.written() });
    }
    return 0;
}

fn define(arena: Allocator, defined: *std.StringHashMapUnmanaged([]const u8), arg: []const u8) !void {
    if (std.mem.indexOfScalar(u8, arg, '=')) |eq| {
        try defined.put(arena, arg[0..eq], arg[eq + 1 ..]);
    } else try defined.put(arena, arg, "1");
}

const Result = struct {
    /// <struct> definitions from the interface files, for stub marshalling.
    structs: []const stubs.Struct,
    syscalls: []Syscall,
    api_count: usize,
    all_syscall_names: []const []const u8,
    defined: *const std.StringHashMapUnmanaged([]const u8),
    /// generic, sel4_arch, arch
    layers: [3][]Method,
};

fn run(c: *Ctx, io: std.Io, defined: *const std.StringHashMapUnmanaged([]const u8), syscalls_path: []const u8, inv_paths: [3][]const u8) Error!Result {
    const sroot = try load(c, io, syscalls_path);
    const sc = try parseSyscalls(c, sroot, defined.contains("CONFIG_KERNEL_MCS"));
    const names = try allSyscallNames(c, sroot);
    var layers: [3][]Method = undefined;
    var structs: std.ArrayList(stubs.Struct) = .empty;
    for (inv_paths, 0..) |p, k| {
        const root = try load(c, io, p);
        layers[k] = try parseMethods(c, root);
        try parseStructs(c, root, &structs);
        // The first label of the sel4_arch and arch layers is assigned the
        // previous layer's count in C, which cannot be conditional.
        if (0 < k and 0 < layers[k].len and layers[k][0].cond != .always)
            return c.fail(0, "first {s} invocation label cannot be conditional", .{if (k == 1) "sel4_arch" else "arch"});
    }
    return .{ .structs = structs.items, .syscalls = sc.all, .api_count = sc.api_count, .all_syscall_names = names, .defined = defined, .layers = layers };
}

/// The <struct> elements of an interface file: a struct type's member names,
/// as many as its size in words (syscall_stub_gen.py parse_xml_file).
fn parseStructs(c: *Ctx, root: *const xml.Element, out: *std.ArrayList(stubs.Struct)) Error!void {
    for (try root.descendantsNamed(c.arena, "struct")) |e| {
        const name = e.attr("name") orelse return c.fail(e.line, "<struct> without name", .{});
        const ty = stubs.lookupType(name) orelse return c.fail(e.line, "unknown struct type '{s}'", .{name});
        const n = ty.size_bits / 64;
        var ms: std.ArrayList([]const u8) = .empty;
        for (try e.childrenNamed(c.arena, "member")) |m| {
            if (ms.items.len == n) break;
            try ms.append(c.arena, m.attr("name") orelse return c.fail(m.line, "<member> without name", .{}));
        }
        if (ms.items.len != n) return c.fail(e.line, "struct '{s}' has fewer members than words", .{name});
        try out.append(c.arena, .{ .name = name, .members = ms.items });
    }
}

/// libsel4 client stubs for every method whose condition holds.
fn emitStubs(c: *Ctx, w: *Writer, r: Result) !void {
    try stubs.emitHeader(w);
    var names: std.ArrayList([]const u8) = .empty;
    for (stubs.types_x86_64) |t| try names.append(c.arena, t.name);
    try stubs.emitTypeAliases(w, names.items);
    for (try stubList(c, r)) |s| try stubs.emitStub(c.arena, w, s, r.structs);
}

/// The stubs of every method whose condition holds, in label order.
fn stubList(c: *Ctx, r: Result) ![]const stubs.Stub {
    var out: std.ArrayList(stubs.Stub) = .empty;
    for (r.layers) |layer| for (layer) |m| {
        if (!m.cond.eval(r.defined)) continue;
        var ins: std.ArrayList(stubs.Param) = .empty;
        var outs: std.ArrayList(stubs.Param) = .empty;
        const service = stubs.lookupType(m.interface) orelse return c.fail(0, "unknown interface type '{s}'", .{m.interface});
        try ins.append(c.arena, .{ .name = "_service", .type = service });
        for (m.params) |p| {
            const t = stubs.lookupType(p.type) orelse return c.fail(0, "unknown type '{s}' in {s}_{s}", .{ p.type, m.interface, m.name });
            const list = if (std.mem.eql(u8, p.dir, "in")) &ins else if (std.mem.eql(u8, p.dir, "out")) &outs else return c.fail(0, "bad dir '{s}'", .{p.dir});
            try list.append(c.arena, .{ .name = p.name, .type = t });
        }
        try out.append(c.arena, .{ .interface = m.interface, .method = m.name, .id = m.id, .inputs = ins.items, .outputs = outs.items });
    };
    return out.items;
}

fn emit(w: *Writer, r: Result) Writer.Error!void {
    try w.writeAll(
        \\// Generated by zeL4 tools/idlgen from spec/libsel4 syscall and interface XML. Do not edit.
        \\
        \\/// System call numbers (seL4 `enum syscall`). Non-exhaustive: the number
        \\/// arrives from user space.
        \\pub const syscall_t = enum(i64) {
        \\
    );
    for (r.syscalls) |s| {
        if (!s.cond.eval(r.defined)) continue;
        try w.print("    Sys{s} = {d},\n", .{ s.name, s.number });
    }
    try w.print(
        \\    _,
        \\}};
        \\
        \\pub const SYSCALL_MAX: i64 = -1;
        \\pub const SYSCALL_MIN: i64 = -{d};
        \\
        \\/// Invocation labels (seL4's invocation_label, sel4_arch_invocation_label and
        \\/// arch_invocation_label, which share one number space). Non-exhaustive: the
        \\/// label arrives in a user message.
        \\pub const invocation_label_t = enum(u64) {{
        \\    InvalidInvocation = 0,
        \\
    , .{r.api_count});
    var n: u64 = 1;
    var counts: [3]u64 = undefined;
    for (r.layers, 0..) |layer, k| {
        for (layer) |m| {
            if (!m.cond.eval(r.defined)) continue;
            try w.print("    {s} = {d},\n", .{ m.id, n });
            n += 1;
        }
        counts[k] = n;
    }
    try w.print(
        \\    _,
        \\}};
        \\
        \\pub const nInvocationLabels: u64 = {d};
        \\pub const nSeL4ArchInvocationLabels: u64 = {d};
        \\pub const nArchInvocationLabels: u64 = {d};
        \\
    , .{ counts[0], counts[1], counts[2] });
}

/// A test comparing the generated module ("gen") with translate-c's reading
/// of the reference build's C headers ("ref"): every name either generator
/// could produce must be present in both or neither, with equal values.
fn emitDifftest(w: *Writer, r: Result) Writer.Error!void {
    try w.writeAll(
        \\// Generated by zeL4 tools/idlgen: differential test. Do not edit.
        \\
        \\const std = @import("std");
        \\const gen = @import("gen");
        \\const ref = @import("ref");
        \\
        \\fn check(comptime E: type, comptime name: []const u8, comptime Int: type) !void {
        \\    const in_ref = @hasDecl(ref, name);
        \\    const in_gen = @hasField(E, name);
        \\    if (in_ref != in_gen) {
        \\        std.debug.print("{s}: reference {s}, zeL4 {s}\n", .{ name, if (in_ref) "has it" else "lacks it", if (in_gen) "has it" else "lacks it" });
        \\        return error.PresenceDiffers;
        \\    }
        \\    if (comptime in_ref and in_gen) {
        \\        try std.testing.expectEqual(@as(Int, @field(ref, name)), @intFromEnum(@field(E, name)));
        \\    }
        \\}
        \\
        \\test "syscall numbers" {
        \\    try std.testing.expectEqual(@as(i64, ref.SYSCALL_MAX), gen.SYSCALL_MAX);
        \\    try std.testing.expectEqual(@as(i64, ref.SYSCALL_MIN), gen.SYSCALL_MIN);
        \\
    );
    for (r.all_syscall_names) |name| try w.print("    try check(gen.syscall_t, \"Sys{s}\", i64);\n", .{name});
    try w.writeAll(
        \\}
        \\
        \\test "invocation labels" {
        \\    try std.testing.expectEqual(@as(u64, ref.nInvocationLabels), gen.nInvocationLabels);
        \\    try std.testing.expectEqual(@as(u64, ref.nSeL4ArchInvocationLabels), gen.nSeL4ArchInvocationLabels);
        \\    try std.testing.expectEqual(@as(u64, ref.nArchInvocationLabels), gen.nArchInvocationLabels);
        \\    try check(gen.invocation_label_t, "InvalidInvocation", u64);
        \\
    );
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var fba_buf: [1 << 16]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&fba_buf);
    for (r.layers) |layer| for (layer) |m| {
        if (seen.contains(m.id)) continue;
        seen.put(fba.allocator(), m.id, {}) catch return error.WriteFailed;
        try w.print("    try check(gen.invocation_label_t, \"{s}\", u64);\n", .{m.id});
    };
    try w.writeAll("}\n");
}

fn usage(why: []const u8) u8 {
    std.debug.print(
        \\idlgen: {s}
        \\usage: idlgen [-D NAME[=VALUE]]... --syscalls <xml> --invocations <xml>
        \\              --sel4-arch-invocations <xml> --arch-invocations <xml>
        \\              -o <out.zig> [--difftest <out_test.zig>] [--stubs <client.zig>]
        \\
    , .{why});
    return 2;
}

fn die(msg: []const u8) u8 {
    std.debug.print("idlgen: {s}\n", .{msg});
    return 1;
}

test {
    _ = xml;
    _ = typed;
}

test "conditions" {
    var defined: std.StringHashMapUnmanaged([]const u8) = .empty;
    defer defined.deinit(std.testing.allocator);
    try defined.put(std.testing.allocator, "CONFIG_A", "1");
    const a: Cond = .{ .config = "CONFIG_A" };
    const b: Cond = .{ .config = "CONFIG_B" };
    try std.testing.expect(a.eval(&defined));
    try std.testing.expect(!b.eval(&defined));
    try std.testing.expect((Cond{ .not = &b }).eval(&defined));
    try std.testing.expect(!(Cond{ .all = &.{ a, b } }).eval(&defined));
    try std.testing.expect((Cond{ .any = &.{ a, b } }).eval(&defined));
}

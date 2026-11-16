// SPDX-License-Identifier: BSD-2-Clause
//
// Derived from seL4's tools/bitfield_gen.py:
//   Copyright 2022, Proofcraft Pty Ltd
//   Copyright 2020, Data61, CSIRO (ABN 41 687 119 230)
//
// Lexer and parser for the seL4 bitfield specification language, following
// the grammar in seL4's tools/bitfield_gen.md and the PLY rules in
// tools/bitfield_gen.py (which is authoritative where they differ).

const std = @import("std");
const Allocator = std.mem.Allocator;
const pp = @import("pp.zig");

pub const Expr = union(enum) {
    int: i64,
    /// `word_size` or `canonical_size`.
    constant: []const u8,
    neg: *const Expr,
    bin: struct { op: u8, l: *const Expr, r: *const Expr },
};

pub const Field = struct {
    /// null for padding.
    name: ?[]const u8,
    size: Expr,
    high: bool,
};

pub const Block = struct {
    name: []const u8,
    visible_order: ?[]const []const u8,
    fields: []const Field,
    origin: pp.Origin,
};

pub const Tag = struct {
    name: []const u8,
    values: []const Expr,
    origin: pp.Origin,
};

pub const Mask = struct { width: Expr, mask: Expr };

pub const Union = struct {
    name: []const u8,
    tagname: []const u8,
    slices: []const []const u8,
    masks: []const Mask,
    tags: []const Tag,
    origin: pp.Origin,
};

pub const Base = struct {
    base: Expr,
    /// Canonical pointer width and whether to sign-extend, from `base 64(48,1)`.
    canonical: ?struct { bits: Expr, sign_extend: Expr },
};

pub const Entity = union(enum) {
    base: Base,
    block: Block,
    tagged_union: Union,
};

pub const TokKind = enum {
    ident,
    int,
    lbrace,
    rbrace,
    lparen,
    rparen,
    comma,
    plus,
    minus,
    mult,
    div,
    mod,
    kw_block,
    kw_base,
    kw_field,
    kw_field_high,
    kw_field_ptr,
    kw_mask,
    kw_padding,
    kw_tagged_union,
    kw_tag,
    eof,
};

pub const Token = struct {
    kind: TokKind,
    text: []const u8,
    int: i64 = 0,
    origin: pp.Origin,
};

const keywords = std.StaticStringMap(TokKind).initComptime(.{
    .{ "block", .kw_block },
    .{ "base", .kw_base },
    .{ "field", .kw_field },
    .{ "field_high", .kw_field_high },
    .{ "field_ptr", .kw_field_ptr },
    .{ "mask", .kw_mask },
    .{ "padding", .kw_padding },
    .{ "tagged_union", .kw_tagged_union },
    .{ "tag", .kw_tag },
});

pub const Diag = struct {
    msg: ?[]const u8 = null,
};

pub const Error = error{ ParseFailed, OutOfMemory };

fn fail(arena: Allocator, diag: *Diag, origin: pp.Origin, comptime fmt: []const u8, args: anytype) Error {
    if (diag.msg == null) {
        diag.msg = std.fmt.allocPrint(arena, "{s}:{d}: " ++ fmt, .{ origin.file, origin.line } ++ args) catch "out of memory";
    }
    return error.ParseFailed;
}

/// Tokenize preprocessed lines. Comments run from `--` or `#` to end of line.
pub fn lex(arena: Allocator, diag: *Diag, input: pp.Output) Error![]Token {
    var toks: std.ArrayList(Token) = .empty;
    for (input.lines.items, input.origins.items) |line, origin| {
        var i: usize = 0;
        while (i < line.len) {
            const c = line[i];
            if (c == ' ' or c == '\t' or c == '\r') {
                i += 1;
                continue;
            }
            if (c == '#' or (c == '-' and i + 1 < line.len and line[i + 1] == '-')) break;
            const single: ?TokKind = switch (c) {
                '{' => .lbrace,
                '}' => .rbrace,
                '(' => .lparen,
                ')' => .rparen,
                ',' => .comma,
                '+' => .plus,
                '-' => .minus,
                '*' => .mult,
                '/' => .div,
                '%' => .mod,
                else => null,
            };
            if (single) |k| {
                try toks.append(arena, .{ .kind = k, .text = line[i .. i + 1], .origin = origin });
                i += 1;
                continue;
            }
            if (std.ascii.isAlphabetic(c) or c == '_') {
                // PLY rule: [A-Za-z_]\w+ | [A-Za-z]  (so a lone "_" is invalid)
                var n: usize = 1;
                while (i + n < line.len and (std.ascii.isAlphanumeric(line[i + n]) or line[i + n] == '_')) n += 1;
                const text = line[i .. i + n];
                if (n == 1 and c == '_') return fail(arena, diag, origin, "invalid identifier '_'", .{});
                try toks.append(arena, .{ .kind = keywords.get(text) orelse .ident, .text = text, .origin = origin });
                i += n;
                continue;
            }
            if (std.ascii.isDigit(c)) {
                var n: usize = 1;
                while (i + n < line.len and std.ascii.isAlphanumeric(line[i + n])) n += 1;
                const text = line[i .. i + n];
                const value = parseIntLit(text) orelse return fail(arena, diag, origin, "invalid integer literal '{s}'", .{text});
                try toks.append(arena, .{ .kind = .int, .text = text, .int = value, .origin = origin });
                i += n;
                continue;
            }
            return fail(arena, diag, origin, "unexpected character '{c}'", .{c});
        }
    }
    const end_origin: pp.Origin = if (input.origins.items.len > 0) input.origins.items[input.origins.items.len - 1] else .{ .file = "<input>", .line = 0 };
    try toks.append(arena, .{ .kind = .eof, .text = "", .origin = end_origin });
    return toks.items;
}

/// INTLIT ::= ([1-9][0-9]* | 0[oO]?[0-7]+ | 0[xX][0-9a-fA-F]+ | 0[bB][01]+ | 0) [lL]?
fn parseIntLit(text: []const u8) ?i64 {
    var t = text;
    if (t.len > 1 and (t[t.len - 1] == 'l' or t[t.len - 1] == 'L')) t = t[0 .. t.len - 1];
    if (t.len > 2 and t[0] == '0') switch (t[1]) {
        'x', 'X' => return std.fmt.parseInt(i64, t[2..], 16) catch null,
        'b', 'B' => return std.fmt.parseInt(i64, t[2..], 2) catch null,
        'o', 'O' => return std.fmt.parseInt(i64, t[2..], 8) catch null,
        else => {},
    };
    if (t.len > 1 and t[0] == '0') return std.fmt.parseInt(i64, t[1..], 8) catch null;
    for (t) |ch| if (!std.ascii.isDigit(ch)) return null;
    return std.fmt.parseInt(i64, t, 10) catch null;
}

pub const Parser = struct {
    arena: Allocator,
    diag: *Diag,
    toks: []const Token,
    pos: usize = 0,

    fn peek(p: *Parser) Token {
        return p.toks[p.pos];
    }

    fn next(p: *Parser) Token {
        const t = p.toks[p.pos];
        if (t.kind != .eof) p.pos += 1;
        return t;
    }

    fn expect(p: *Parser, kind: TokKind) Error!Token {
        const t = p.next();
        if (t.kind != kind) return fail(p.arena, p.diag, t.origin, "expected {s}, found '{s}'", .{ @tagName(kind), t.text });
        return t;
    }

    fn accept(p: *Parser, kind: TokKind) bool {
        if (p.peek().kind == kind) {
            _ = p.next();
            return true;
        }
        return false;
    }

    pub fn parseSpec(p: *Parser) Error![]Entity {
        var out: std.ArrayList(Entity) = .empty;
        while (true) {
            const t = p.peek();
            switch (t.kind) {
                .eof => return out.items,
                .kw_base => try out.append(p.arena, .{ .base = try p.parseBase() }),
                .kw_block => try out.append(p.arena, .{ .block = try p.parseBlock() }),
                .kw_tagged_union => try out.append(p.arena, .{ .tagged_union = try p.parseUnion() }),
                else => return fail(p.arena, p.diag, t.origin, "expected base, block or tagged_union, found '{s}'", .{t.text}),
            }
        }
    }

    fn parseBase(p: *Parser) Error!Base {
        _ = try p.expect(.kw_base);
        const base = try p.parseExpr();
        if (!p.accept(.lparen)) return .{ .base = base, .canonical = null };
        const bits = try p.parseExpr();
        _ = try p.expect(.comma);
        const sign = try p.parseExpr();
        _ = try p.expect(.rparen);
        return .{ .base = base, .canonical = .{ .bits = bits, .sign_extend = sign } };
    }

    fn parseBlock(p: *Parser) Error!Block {
        const kw = try p.expect(.kw_block);
        const name = (try p.expect(.ident)).text;
        var visible: ?[]const []const u8 = null;
        if (p.accept(.lparen)) {
            var names: std.ArrayList([]const u8) = .empty;
            if (!p.accept(.rparen)) {
                while (true) {
                    try names.append(p.arena, (try p.expect(.ident)).text);
                    if (p.accept(.rparen)) break;
                    _ = try p.expect(.comma);
                }
            }
            visible = names.items;
        }
        _ = try p.expect(.lbrace);
        var fields: std.ArrayList(Field) = .empty;
        while (!p.accept(.rbrace)) {
            const t = p.next();
            switch (t.kind) {
                .kw_field, .kw_field_high => {
                    const fname = (try p.expect(.ident)).text;
                    try fields.append(p.arena, .{ .name = fname, .size = try p.parseExpr(), .high = t.kind == .kw_field_high });
                },
                .kw_field_ptr => {
                    // field_ptr(align) name size  ==  padding size - canonical_size + align
                    //                                 field_high name canonical_size - align
                    var alignment: Expr = .{ .int = 0 };
                    if (p.accept(.lparen)) {
                        alignment = try p.parseExpr();
                        _ = try p.expect(.rparen);
                    }
                    const fname = (try p.expect(.ident)).text;
                    const size = try p.parseExpr();
                    const canon: Expr = .{ .constant = "canonical_size" };
                    const pad = try p.bin('+', try p.bin('-', size, canon), alignment);
                    try fields.append(p.arena, .{ .name = null, .size = pad, .high = false });
                    try fields.append(p.arena, .{ .name = fname, .size = try p.bin('-', canon, alignment), .high = true });
                },
                .kw_padding => try fields.append(p.arena, .{ .name = null, .size = try p.parseExpr(), .high = false }),
                else => return fail(p.arena, p.diag, t.origin, "expected field, field_high, field_ptr, padding or '}}', found '{s}'", .{t.text}),
            }
        }
        return .{ .name = name, .visible_order = visible, .fields = fields.items, .origin = kw.origin };
    }

    fn parseUnion(p: *Parser) Error!Union {
        const kw = try p.expect(.kw_tagged_union);
        const name = (try p.expect(.ident)).text;
        const tagname = (try p.expect(.ident)).text;
        var slices: std.ArrayList([]const u8) = .empty;
        if (p.accept(.lparen)) {
            while (true) {
                try slices.append(p.arena, (try p.expect(.ident)).text);
                if (p.accept(.rparen)) break;
                _ = try p.expect(.comma);
            }
        }
        _ = try p.expect(.lbrace);
        var masks: std.ArrayList(Mask) = .empty;
        while (p.accept(.kw_mask)) {
            const w = try p.parseExpr();
            try masks.append(p.arena, .{ .width = w, .mask = try p.parseExpr() });
        }
        var tags: std.ArrayList(Tag) = .empty;
        while (p.peek().kind == .kw_tag) {
            const t = p.next();
            const tname = (try p.expect(.ident)).text;
            var values: std.ArrayList(Expr) = .empty;
            if (p.accept(.lparen)) {
                while (true) {
                    try values.append(p.arena, try p.parseExpr());
                    if (p.accept(.rparen)) break;
                    _ = try p.expect(.comma);
                }
            } else {
                try values.append(p.arena, try p.parseExpr());
            }
            try tags.append(p.arena, .{ .name = tname, .values = values.items, .origin = t.origin });
        }
        _ = try p.expect(.rbrace);
        return .{ .name = name, .tagname = tagname, .slices = slices.items, .masks = masks.items, .tags = tags.items, .origin = kw.origin };
    }

    fn bin(p: *Parser, op: u8, l: Expr, r: Expr) Error!Expr {
        const lp = try p.arena.create(Expr);
        lp.* = l;
        const rp = try p.arena.create(Expr);
        rp.* = r;
        return .{ .bin = .{ .op = op, .l = lp, .r = rp } };
    }

    // expr: additive (left assoc) over multiplicative (left assoc) over unary minus.
    fn parseExpr(p: *Parser) Error!Expr {
        var l = try p.parseTerm();
        while (true) {
            const k = p.peek().kind;
            if (k != .plus and k != .minus) return l;
            _ = p.next();
            l = try p.bin(if (k == .plus) '+' else '-', l, try p.parseTerm());
        }
    }

    fn parseTerm(p: *Parser) Error!Expr {
        var l = try p.parseUnary();
        while (true) {
            const k = p.peek().kind;
            const op: u8 = switch (k) {
                .mult => '*',
                .div => '/',
                .mod => '%',
                else => return l,
            };
            _ = p.next();
            l = try p.bin(op, l, try p.parseUnary());
        }
    }

    fn parseUnary(p: *Parser) Error!Expr {
        if (p.accept(.minus)) {
            const e = try p.arena.create(Expr);
            e.* = try p.parseUnary();
            return .{ .neg = e };
        }
        const t = p.next();
        switch (t.kind) {
            .int => return .{ .int = t.int },
            .lparen => {
                const e = try p.parseExpr();
                _ = try p.expect(.rparen);
                return e;
            },
            .ident => {
                if (std.mem.eql(u8, t.text, "word_size") or std.mem.eql(u8, t.text, "canonical_size"))
                    return .{ .constant = t.text };
                return fail(p.arena, p.diag, t.origin, "unknown constant '{s}'", .{t.text});
            },
            else => return fail(p.arena, p.diag, t.origin, "expected an expression, found '{s}'", .{t.text}),
        }
    }
};

pub const Consts = struct { word_size: i64, canonical_size: i64 };

/// Evaluate with Python semantics (floor division and modulo).
pub fn eval(e: Expr, consts: ?Consts) error{ BadExpr, DivisionByZero }!i64 {
    switch (e) {
        .int => |v| return v,
        .constant => |name| {
            const c = consts orelse return error.BadExpr;
            return if (std.mem.eql(u8, name, "word_size")) c.word_size else c.canonical_size;
        },
        .neg => |x| return -(try eval(x.*, consts)),
        .bin => |b| {
            const l = try eval(b.l.*, consts);
            const r = try eval(b.r.*, consts);
            return switch (b.op) {
                '+' => l + r,
                '-' => l - r,
                '*' => l * r,
                '/' => if (r == 0) error.DivisionByZero else @divFloor(l, r),
                '%' => if (r == 0) error.DivisionByZero else @mod(l, r),
                else => unreachable,
            };
        },
    }
}

test "integer literals" {
    try std.testing.expectEqual(@as(?i64, 15), parseIntLit("15"));
    try std.testing.expectEqual(@as(?i64, 15), parseIntLit("017"));
    try std.testing.expectEqual(@as(?i64, 15), parseIntLit("0o17"));
    try std.testing.expectEqual(@as(?i64, 15), parseIntLit("0x0F"));
    try std.testing.expectEqual(@as(?i64, 15), parseIntLit("0b1111"));
    try std.testing.expectEqual(@as(?i64, 15), parseIntLit("15L"));
    try std.testing.expectEqual(@as(?i64, 0), parseIntLit("0"));
    try std.testing.expectEqual(@as(?i64, null), parseIntLit("090"));
    try std.testing.expectEqual(@as(?i64, null), parseIntLit("10A0"));
}

test "parse block with field_ptr and expressions" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: pp.Output = .{};
    const text = "base 64(48,1) -- comment\nblock mdb_node {\n field_ptr(2) mdbNext 62\n field r 1\n padding 1\n field mdbPrev word_size - 2 * (1 + -1)\n}";
    var lines = std.mem.splitScalar(u8, text, '\n');
    var n: u32 = 0;
    while (lines.next()) |l| {
        n += 1;
        try out.lines.append(a, l);
        try out.origins.append(a, .{ .file = "t", .line = n });
    }
    var diag: Diag = .{};
    const toks = try lex(a, &diag, out);
    var p: Parser = .{ .arena = a, .diag = &diag, .toks = toks };
    const ents = try p.parseSpec();
    try std.testing.expectEqual(2, ents.len);
    const blk = ents[1].block;
    const consts: Consts = .{ .word_size = 64, .canonical_size = 48 };
    try std.testing.expectEqual(4 + 1, blk.fields.len);
    try std.testing.expectEqual(@as(i64, 16), try eval(blk.fields[0].size, consts)); // 62 - 48 + 2
    try std.testing.expectEqual(@as(i64, 46), try eval(blk.fields[1].size, consts));
    try std.testing.expect(blk.fields[1].high);
    try std.testing.expectEqual(@as(i64, 64), try eval(blk.fields[4].size, consts));
}

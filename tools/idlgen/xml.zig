// SPDX-License-Identifier: BSD-2-Clause
//
// A small XML reader for seL4's interface files: elements, attributes,
// comments, processing instructions and text. Text content is kept only as a
// flag-free concatenation (idlgen does not need it); entities in attribute
// values are decoded.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Attr = struct { name: []const u8, value: []const u8 };

pub const Element = struct {
    tag: []const u8,
    attrs: []const Attr,
    children: []const *Element,
    line: u32,

    pub fn attr(e: *const Element, name: []const u8) ?[]const u8 {
        for (e.attrs) |a| if (std.mem.eql(u8, a.name, name)) return a.value;
        return null;
    }

    /// Direct children with the given tag.
    pub fn childrenNamed(e: *const Element, arena: Allocator, tag: []const u8) ![]const *Element {
        var out: std.ArrayList(*Element) = .empty;
        for (e.children) |c| if (std.mem.eql(u8, c.tag, tag)) try out.append(arena, c);
        return out.items;
    }

    /// All descendants with the given tag, in document order (like DOM
    /// getElementsByTagName).
    pub fn descendantsNamed(e: *const Element, arena: Allocator, tag: []const u8) ![]const *Element {
        var out: std.ArrayList(*Element) = .empty;
        try collect(e, arena, tag, &out);
        return out.items;
    }

    fn collect(e: *const Element, arena: Allocator, tag: []const u8, out: *std.ArrayList(*Element)) !void {
        for (e.children) |c| {
            if (std.mem.eql(u8, c.tag, tag)) try out.append(arena, c);
            try collect(c, arena, tag, out);
        }
    }
};

pub const Error = error{ XmlSyntax, OutOfMemory };

pub const Parser = struct {
    arena: Allocator,
    src: []const u8,
    pos: usize = 0,
    line: u32 = 1,
    err_line: u32 = 0,
    err_msg: []const u8 = "",

    fn fail(p: *Parser, msg: []const u8) Error {
        p.err_line = p.line;
        p.err_msg = msg;
        return error.XmlSyntax;
    }

    fn advance(p: *Parser, n: usize) void {
        for (p.src[p.pos .. p.pos + n]) |c| {
            if (c == '\n') p.line += 1;
        }
        p.pos += n;
    }

    fn startsWith(p: *Parser, s: []const u8) bool {
        return std.mem.startsWith(u8, p.src[p.pos..], s);
    }

    fn skipUntil(p: *Parser, end: []const u8) Error!void {
        const i = std.mem.indexOfPos(u8, p.src, p.pos, end) orelse return p.fail("unterminated construct");
        p.advance(i + end.len - p.pos);
    }

    fn skipSpace(p: *Parser) void {
        while (p.pos < p.src.len and std.ascii.isWhitespace(p.src[p.pos])) p.advance(1);
    }

    /// Skip text, comments, processing instructions and doctype until the
    /// next element tag (start or end) or end of input.
    fn skipMisc(p: *Parser) Error!void {
        while (p.pos < p.src.len) {
            if (p.startsWith("<!--")) {
                try p.skipUntil("-->");
            } else if (p.startsWith("<?")) {
                try p.skipUntil("?>");
            } else if (p.startsWith("<![CDATA[")) {
                try p.skipUntil("]]>");
            } else if (p.startsWith("<!")) {
                try p.skipUntil(">");
            } else if (p.src[p.pos] == '<') {
                return;
            } else {
                p.advance(1);
            }
        }
    }

    pub fn parseDocument(p: *Parser) Error!*Element {
        try p.skipMisc();
        if (p.src.len <= p.pos) return p.fail("no root element");
        const root = try p.parseElement();
        try p.skipMisc();
        if (p.pos != p.src.len) return p.fail("content after root element");
        return root;
    }

    fn name(p: *Parser) Error![]const u8 {
        const start = p.pos;
        while (p.pos < p.src.len) : (p.pos += 1) {
            const c = p.src[p.pos];
            if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == ':' or c == '.')) break;
        }
        if (p.pos == start) return p.fail("expected a name");
        return p.src[start..p.pos];
    }

    fn parseElement(p: *Parser) Error!*Element {
        const line = p.line;
        p.advance(1); // '<'
        const tag = try p.name();
        var attrs: std.ArrayList(Attr) = .empty;
        while (true) {
            p.skipSpace();
            if (p.startsWith("/>")) {
                p.advance(2);
                const e = try p.arena.create(Element);
                e.* = .{ .tag = tag, .attrs = attrs.items, .children = &.{}, .line = line };
                return e;
            }
            if (p.startsWith(">")) {
                p.advance(1);
                break;
            }
            const an = try p.name();
            p.skipSpace();
            if (!p.startsWith("=")) return p.fail("expected '=' after attribute name");
            p.advance(1);
            p.skipSpace();
            if (p.src.len <= p.pos) return p.fail("unterminated attribute");
            const q = p.src[p.pos];
            if (q != '"' and q != '\'') return p.fail("attribute value must be quoted");
            p.advance(1);
            const end = std.mem.indexOfScalarPos(u8, p.src, p.pos, q) orelse return p.fail("unterminated attribute value");
            const raw = p.src[p.pos..end];
            p.advance(end - p.pos + 1);
            try attrs.append(p.arena, .{ .name = an, .value = try decodeEntities(p.arena, raw) });
        }
        var children: std.ArrayList(*Element) = .empty;
        while (true) {
            try p.skipMisc();
            if (p.src.len <= p.pos) return p.fail("unterminated element");
            if (p.startsWith("</")) {
                p.advance(2);
                const close = try p.name();
                if (!std.mem.eql(u8, close, tag)) return p.fail("mismatched closing tag");
                p.skipSpace();
                if (!p.startsWith(">")) return p.fail("expected '>'");
                p.advance(1);
                break;
            }
            try children.append(p.arena, try p.parseElement());
        }
        const e = try p.arena.create(Element);
        e.* = .{ .tag = tag, .attrs = attrs.items, .children = children.items, .line = line };
        return e;
    }
};

fn decodeEntities(arena: Allocator, s: []const u8) Error![]const u8 {
    if (std.mem.indexOfScalar(u8, s, '&') == null) return s;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '&') {
            const semi = std.mem.indexOfScalarPos(u8, s, i, ';') orelse return error.XmlSyntax;
            const ent = s[i + 1 .. semi];
            if (std.mem.eql(u8, ent, "lt")) {
                try out.append(arena, '<');
            } else if (std.mem.eql(u8, ent, "gt")) {
                try out.append(arena, '>');
            } else if (std.mem.eql(u8, ent, "amp")) {
                try out.append(arena, '&');
            } else if (std.mem.eql(u8, ent, "quot")) {
                try out.append(arena, '"');
            } else if (std.mem.eql(u8, ent, "apos")) {
                try out.append(arena, '\'');
            } else return error.XmlSyntax;
            i = semi + 1;
        } else {
            try out.append(arena, s[i]);
            i += 1;
        }
    }
    return out.items;
}

test "elements, attributes, comments" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const src =
        \\<?xml version="1.0" ?>
        \\<!-- c -->
        \\<api name="A &amp; B">
        \\  <interface name='x'>
        \\    <method id="M1" name="m"><condition><not><config var="CONFIG_X"/></not></condition>
        \\      <description>text <texttt text="t"/> more</description>
        \\    </method>
        \\  </interface>
        \\</api>
    ;
    var p: Parser = .{ .arena = arena.allocator(), .src = src };
    const root = try p.parseDocument();
    try std.testing.expectEqualStrings("api", root.tag);
    try std.testing.expectEqualStrings("A & B", root.attr("name").?);
    const methods = try root.descendantsNamed(arena.allocator(), "method");
    try std.testing.expectEqual(1, methods.len);
    try std.testing.expectEqualStrings("M1", methods[0].attr("id").?);
    try std.testing.expectEqual(5, methods[0].line);
    const conds = try methods[0].childrenNamed(arena.allocator(), "condition");
    try std.testing.expectEqualStrings("not", conds[0].children[0].tag);
}

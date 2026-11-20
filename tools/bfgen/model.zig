// SPDX-License-Identifier: BSD-2-Clause
//
// Derived from seL4's tools/bitfield_gen.py:
//   Copyright 2022, Proofcraft Pty Ltd
//   Copyright 2020, Data61, CSIRO (ABN 41 687 119 230)
//
// Resolve parsed bitfield entities into concrete layouts, with the checks
// seL4's bitfield_gen.py performs (Block.checks, TaggedUnion.resolve).
//
// Not yet supported, rejected with an error: tag masks (variable-width tags,
// used only by 32-bit ARM, RISC-V and x86) and tag slices (used only by
// AArch64). They have no oracle in the x86_64 reference build.

const std = @import("std");
const Allocator = std.mem.Allocator;
const parse = @import("parse.zig");
const pp = @import("pp.zig");

pub const BaseInfo = struct {
    /// Word size in bits: 8, 16, 32 or 64.
    base: u32,
    /// Canonical pointer width (`canonical_size`).
    bits: u32,
    sign_extend: bool,

    /// Bits set above the canonical width when sign-extending a field_high value.
    pub fn highBits(b: BaseInfo) u64 {
        if (!b.sign_extend) return 0;
        return @truncate(((@as(u128, 1) << @intCast(b.base - b.bits)) - 1) << @intCast(b.bits));
    }

    pub fn wordMask(b: BaseInfo) u64 {
        return @truncate((@as(u128, 1) << @intCast(b.base)) - 1);
    }
};

pub const Field = struct {
    name: []const u8,
    /// Bit offset from the least significant bit of word 0.
    offset: u32,
    size: u32,
    high: bool,
};

pub const Block = struct {
    name: []const u8,
    base: BaseInfo,
    size: u32,
    /// Number of words.
    multiple: u32,
    fields: []Field,
    visible_order: []const []const u8,
    /// Set when the block is a variant of a tagged union.
    union_name: ?[]const u8 = null,
    origin: pp.Origin,

    pub fn field(b: *const Block, name: []const u8) ?*const Field {
        for (b.fields) |*f| if (std.mem.eql(u8, f.name, name)) return f;
        return null;
    }
};

pub const Tag = struct {
    name: []const u8,
    value: u64,
    block: *Block,
};

pub const Union = struct {
    name: []const u8,
    tagname: []const u8,
    base: BaseInfo,
    multiple: u32,
    tag_offset: u32,
    tag_size: u32,
    tags: []Tag,
    origin: pp.Origin,

    pub fn tagIndex(u: *const Union) u32 {
        return u.tag_offset / u.base.base;
    }
    pub fn tagShift(u: *const Union) u32 {
        return u.tag_offset % u.base.base;
    }
};

pub const Spec = struct {
    /// Sorted by name, as bitfield_gen.py emits them.
    blocks: []*Block,
    unions: []*Union,
};

pub const Error = error{ ModelFailed, OutOfMemory };

const Ctx = struct {
    arena: Allocator,
    msg: *?[]const u8,

    fn fail(c: Ctx, origin: pp.Origin, comptime fmt: []const u8, args: anytype) Error {
        if (c.msg.* == null) {
            c.msg.* = std.fmt.allocPrint(c.arena, "{s}:{d}: " ++ fmt, .{ origin.file, origin.line } ++ args) catch "out of memory";
        }
        return error.ModelFailed;
    }

    fn eval(c: Ctx, origin: pp.Origin, e: parse.Expr, consts: ?parse.Consts) Error!i64 {
        return parse.eval(e, consts) catch |err| c.fail(origin, "cannot evaluate expression: {s}", .{@errorName(err)});
    }
};

pub fn build(arena: Allocator, entities: []const parse.Entity, diag: *?[]const u8) Error!Spec {
    const c: Ctx = .{ .arena = arena, .msg = diag };
    var blocks: std.StringArrayHashMapUnmanaged(*Block) = .empty;
    var pending_unions: std.ArrayList(struct { u: parse.Union, base: BaseInfo }) = .empty;
    var current: ?BaseInfo = null;

    for (entities) |ent| switch (ent) {
        .base => |b| {
            const base = try c.eval(.{ .file = "<base>", .line = 0 }, b.base, null);
            var bits = base;
            var sign: i64 = 0;
            if (b.canonical) |canon| {
                bits = try c.eval(.{ .file = "<base>", .line = 0 }, canon.bits, null);
                sign = try c.eval(.{ .file = "<base>", .line = 0 }, canon.sign_extend, null);
            }
            if (base != 8 and base != 16 and base != 32 and base != 64)
                return c.fail(.{ .file = "<base>", .line = 0 }, "invalid base size {d}", .{base});
            if (bits <= 0 or base < bits) return c.fail(.{ .file = "<base>", .line = 0 }, "canonical size {d} out of range for base {d}", .{ bits, base });
            if (sign != 0 and sign != 1) return c.fail(.{ .file = "<base>", .line = 0 }, "sign extension flag must be 0 or 1", .{});
            current = .{ .base = @intCast(base), .bits = @intCast(bits), .sign_extend = sign == 1 };
        },
        .block => |b| {
            const base = current orelse return c.fail(b.origin, "block {s} before any base declaration", .{b.name});
            const blk = try buildBlock(c, b, base);
            const gop = try blocks.getOrPut(arena, blk.name);
            if (gop.found_existing) return c.fail(b.origin, "duplicate block {s}", .{b.name});
            gop.value_ptr.* = blk;
        },
        .tagged_union => |u| {
            const base = current orelse return c.fail(u.origin, "tagged_union {s} before any base declaration", .{u.name});
            try pending_unions.append(arena, .{ .u = u, .base = base });
        },
    };

    var unions: std.ArrayList(*Union) = .empty;
    for (pending_unions.items) |pu| {
        for (unions.items) |other| if (std.mem.eql(u8, other.name, pu.u.name))
            return c.fail(pu.u.origin, "duplicate tagged_union {s}", .{pu.u.name});
        if (blocks.contains(pu.u.name)) return c.fail(pu.u.origin, "tagged_union {s} has the same name as a block", .{pu.u.name});
        try unions.append(arena, try buildUnion(c, pu.u, pu.base, &blocks));
    }

    const block_list = try arena.dupe(*Block, blocks.values());
    std.mem.sort(*Block, block_list, {}, struct {
        fn lt(_: void, a: *Block, b: *Block) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.lt);
    std.mem.sort(*Union, unions.items, {}, struct {
        fn lt(_: void, a: *Union, b: *Union) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.lt);
    return .{ .blocks = block_list, .unions = unions.items };
}

fn buildBlock(c: Ctx, b: parse.Block, base: BaseInfo) Error!*Block {
    const consts: parse.Consts = .{ .word_size = base.base, .canonical_size = base.bits };
    var sizes = try c.arena.alloc(i64, b.fields.len);
    var total: i64 = 0;
    for (b.fields, 0..) |f, i| {
        sizes[i] = try c.eval(b.origin, f.size, consts);
        if (f.name) |name| {
            if (sizes[i] <= 0) return c.fail(b.origin, "field {s} in block {s} has non-positive size {d}", .{ name, b.name, sizes[i] });
            if (base.base < sizes[i]) return c.fail(b.origin, "field {s} in block {s} is larger than the base size", .{ name, b.name });
        } else if (sizes[i] < 0) {
            return c.fail(b.origin, "padding in block {s} has negative size {d}", .{ b.name, sizes[i] });
        }
        total += sizes[i];
    }
    if (@mod(total, base.base) != 0) return c.fail(b.origin, "size of block {s} ({d}) is not a multiple of base {d}", .{ b.name, total, base.base });

    var fields: std.ArrayList(Field) = .empty;
    var offset = total;
    for (b.fields, 0..) |f, i| {
        offset -= sizes[i];
        const name = f.name orelse continue;
        for (fields.items) |existing| if (std.mem.eql(u8, existing.name, name))
            return c.fail(b.origin, "duplicate field {s} in block {s}", .{ name, b.name });
        const off: u32 = @intCast(offset);
        const size: u32 = @intCast(sizes[i]);
        if (off / base.base != (off + size - 1) / base.base)
            return c.fail(b.origin, "field {s} of block {s} crosses a word boundary", .{ name, b.name });
        try fields.append(c.arena, .{ .name = name, .offset = off, .size = size, .high = f.high });
    }

    var visible: []const []const u8 = undefined;
    if (b.visible_order) |vo| {
        for (vo) |name| {
            var found = false;
            for (fields.items) |f| found = found or std.mem.eql(u8, f.name, name);
            if (!found) return c.fail(b.origin, "nonexistent field '{s}' in visible order of block {s}", .{ name, b.name });
        }
        for (fields.items) |f| {
            var found = false;
            for (vo) |name| found = found or std.mem.eql(u8, f.name, name);
            if (!found) return c.fail(b.origin, "field {s} missing from visible order of block {s}", .{ f.name, b.name });
        }
        visible = vo;
    } else {
        var names = try c.arena.alloc([]const u8, fields.items.len);
        for (fields.items, 0..) |f, i| names[i] = f.name;
        visible = names;
    }

    const blk = try c.arena.create(Block);
    blk.* = .{
        .name = b.name,
        .base = base,
        .size = @intCast(total),
        .multiple = @intCast(@divExact(total, base.base)),
        .fields = fields.items,
        .visible_order = visible,
        .origin = b.origin,
    };
    return blk;
}

fn buildUnion(c: Ctx, u: parse.Union, base: BaseInfo, blocks: *std.StringArrayHashMapUnmanaged(*Block)) Error!*Union {
    if (1 < u.slices.len) return c.fail(u.origin, "tagged_union {s}: tag slices are not supported yet", .{u.name});
    if (0 < u.masks.len) return c.fail(u.origin, "tagged_union {s}: tag masks are not supported yet", .{u.name});
    if (u.tags.len == 0) return c.fail(u.origin, "tagged_union {s} has no tags", .{u.name});

    var tags: std.ArrayList(Tag) = .empty;
    var tag_offset: ?u32 = null;
    var tag_size: ?u32 = null;
    var size: ?u32 = null;
    for (u.tags) |t| {
        const blk = blocks.get(t.name) orelse return c.fail(t.origin, "tag {s} of tagged_union {s} is not a block", .{ t.name, u.name });
        if (blk.union_name) |other| return c.fail(t.origin, "block {s} is in tagged unions {s} and {s}", .{ t.name, other, u.name });
        // Only the word size must agree: like bitfield_gen.py, union accessors
        // use the union's own base (canonical width, sign extension).
        if (blk.base.base != base.base)
            return c.fail(t.origin, "base mismatch for element {s} of tagged union {s}", .{ t.name, u.name });
        const f = blk.field(u.tagname) orelse return c.fail(t.origin, "block {s} has no tag field {s}", .{ t.name, u.tagname });
        if (f.high) return c.fail(t.origin, "tag field is high-aligned for element {s} of tagged union {s}", .{ t.name, u.name });
        if (tag_offset == null) {
            tag_offset = f.offset;
            tag_size = f.size;
            size = blk.size;
        }
        if (blk.size != size.?) return c.fail(t.origin, "size mismatch for element {s} of tagged union {s}", .{ t.name, u.name });
        if (f.offset != tag_offset.?) return c.fail(t.origin, "tag offset mismatch for element {s} of tagged union {s}", .{ t.name, u.name });
        if (f.size != tag_size.?) return c.fail(t.origin, "none defined for a field of {d} bits (tag masks are not supported yet)", .{f.size});
        if (t.values.len != 1) return c.fail(t.origin, "tag value for element {s} of tagged union {s} must be a single value", .{ t.name, u.name });
        const v = try c.eval(t.origin, t.values[0], null);
        if (v < 0 or (@as(i64, 1) << @intCast(f.size)) <= v)
            return c.fail(t.origin, "the value for element {s} of tagged union {s} exceeds the field bounds", .{ t.name, u.name });
        for (tags.items) |prev| {
            if (std.mem.eql(u8, prev.name, t.name)) return c.fail(t.origin, "duplicate tag name {s}", .{t.name});
            if (prev.value == v) return c.fail(t.origin, "duplicate tag value {d}", .{v});
        }
        try tags.append(c.arena, .{ .name = t.name, .value = @intCast(v), .block = blk });
    }
    for (tags.items) |t| t.block.union_name = u.name;

    const un = try c.arena.create(Union);
    un.* = .{
        .name = u.name,
        .tagname = u.tagname,
        .base = base,
        .multiple = size.? / base.base,
        .tag_offset = tag_offset.?,
        .tag_size = tag_size.?,
        .tags = tags.items,
        .origin = u.origin,
    };
    return un;
}

// SPDX-License-Identifier: BSD-2-Clause
//
// Derived from seL4's libsel4/tools/syscall_stub_gen.py (BSD-2-Clause):
//   Copyright 2020, Data61, CSIRO (ABN 41 687 119 230)
//
// libsel4 client stubs in Zig: one function per interface method, named and
// marshalled exactly as syscall_stub_gen.py's C (sel4_client.h), so the two
// can be compared call for call (`zig build test-stubs`).
//
// The generated file imports two modules:
//   sel4_types  libsel4's types (seL4_Word, seL4_CNode, seL4_MessageInfo_t,
//               seL4_UserContext, seL4_Error, ...)
//   sel4_sys    the primitives the C stubs call: seL4_CallWithMRs,
//               seL4_SetMR, seL4_GetMR, seL4_SetCap
// and `api` for the invocation labels.
//
// Semantics follow the Python, for x86_64 (64-bit words, 4 message
// registers):
//   - Parameters are packed in order, each aligned to min(its size, a word);
//     a value narrower than a word is masked (after C's conversion to an
//     unsigned word, so signed types sign-extend first) and shifted into
//     place. Structs passed by reference fill whole words, member by member.
//   - Cap parameters other than the invoked cap go in the IPC buffer's cap
//     slots; the tag counts them and the message words.
//   - Words 0-3 go in registers, the rest in the IPC buffer; on an error
//     reply the four registers are copied to the buffer.
//   - TCB WriteRegisters and ReadRegisters move registers past the fourth
//     word in a loop bounded by `count`. Where C would run past the
//     seL4_UserContext (20 < count) the Zig stops at its end; the message
//     the kernel reads is the same, since its length is fixed.

const std = @import("std");
const Writer = std.Io.Writer;

pub const Kind = enum { plain, cap, structure, bitfield };

pub const Type = struct {
    name: []const u8,
    size_bits: u32,
    kind: Kind = .plain,
};

const word_bits = 64;
const num_mrs = 4;

/// syscall_stub_gen.py init_data_types and init_arch_types["x86_64"].
pub const types_x86_64 = [_]Type{
    .{ .name = "int", .size_bits = 32 },
    .{ .name = "long", .size_bits = word_bits },
    .{ .name = "seL4_Uint8", .size_bits = 8 },
    .{ .name = "seL4_Uint16", .size_bits = 16 },
    .{ .name = "seL4_Uint32", .size_bits = 32 },
    .{ .name = "seL4_Uint64", .size_bits = 64 },
    .{ .name = "seL4_Time", .size_bits = 64 },
    .{ .name = "seL4_Word", .size_bits = word_bits },
    .{ .name = "seL4_Bool", .size_bits = 1 },
    .{ .name = "seL4_CapRights_t", .size_bits = word_bits, .kind = .bitfield },
    .{ .name = "seL4_CPtr", .size_bits = word_bits, .kind = .cap },
    .{ .name = "seL4_CNode", .size_bits = word_bits, .kind = .cap },
    .{ .name = "seL4_IRQHandler", .size_bits = word_bits, .kind = .cap },
    .{ .name = "seL4_IRQControl", .size_bits = word_bits, .kind = .cap },
    .{ .name = "seL4_TCB", .size_bits = word_bits, .kind = .cap },
    .{ .name = "seL4_Untyped", .size_bits = word_bits, .kind = .cap },
    .{ .name = "seL4_DomainSet", .size_bits = word_bits, .kind = .cap },
    .{ .name = "seL4_SchedContext", .size_bits = word_bits, .kind = .cap },
    .{ .name = "seL4_SchedControl", .size_bits = word_bits, .kind = .cap },
    .{ .name = "seL4_X86_VMAttributes", .size_bits = word_bits },
    .{ .name = "seL4_X86_EPT_VMAttributes", .size_bits = word_bits },
    .{ .name = "seL4_X86_IOPort", .size_bits = word_bits, .kind = .cap },
    .{ .name = "seL4_X86_IOPortControl", .size_bits = word_bits, .kind = .cap },
    .{ .name = "seL4_X86_ASIDControl", .size_bits = word_bits, .kind = .cap },
    .{ .name = "seL4_X86_ASIDPool", .size_bits = word_bits, .kind = .cap },
    .{ .name = "seL4_X86_IOSpace", .size_bits = word_bits, .kind = .cap },
    .{ .name = "seL4_X86_Page", .size_bits = word_bits, .kind = .cap },
    .{ .name = "seL4_X64_PML4", .size_bits = word_bits, .kind = .cap },
    .{ .name = "seL4_X86_PDPT", .size_bits = word_bits, .kind = .cap },
    .{ .name = "seL4_X86_PageDirectory", .size_bits = word_bits, .kind = .cap },
    .{ .name = "seL4_X86_PageTable", .size_bits = word_bits, .kind = .cap },
    .{ .name = "seL4_X86_IOPageTable", .size_bits = word_bits, .kind = .cap },
    .{ .name = "seL4_X86_VCPU", .size_bits = word_bits, .kind = .cap },
    .{ .name = "seL4_X86_EPTPML4", .size_bits = word_bits, .kind = .cap },
    .{ .name = "seL4_X86_EPTPDPT", .size_bits = word_bits, .kind = .cap },
    .{ .name = "seL4_X86_EPTPD", .size_bits = word_bits, .kind = .cap },
    .{ .name = "seL4_X86_EPTPT", .size_bits = word_bits, .kind = .cap },
    // CONFIG_X86_64_VTX_64BIT_GUESTS would make this 15 words; zeL4 has no
    // VT-x (the condition of every method using it is false).
    .{ .name = "seL4_VCPUContext", .size_bits = word_bits * 7, .kind = .structure },
    .{ .name = "seL4_UserContext", .size_bits = word_bits * 20, .kind = .structure },
};

pub fn lookupType(name: []const u8) ?Type {
    for (types_x86_64) |t| if (std.mem.eql(u8, t.name, name)) return t;
    return null;
}

pub const Param = struct { name: []const u8, type: Type };

/// A struct type's members, from the XML's <struct> elements (the first
/// size/word of them, as the Python takes).
pub const Struct = struct { name: []const u8, members: []const []const u8 };

pub const Stub = struct {
    interface: []const u8,
    method: []const u8,
    /// Invocation label name (the method id).
    id: []const u8,
    /// The invoked cap first (`_service`), then the method's inputs.
    inputs: []const Param,
    outputs: []const Param,
};

fn alignUp(x: u32, a: u32) u32 {
    return (x + a - 1) / a * a;
}

const Pos = struct { param: Param, first_bit: u32, num_bits: u32 };

/// get_parameter_positions.
fn positions(arena: std.mem.Allocator, params: []const Param) ![]Pos {
    var out: std.ArrayList(Pos) = .empty;
    var bits: u32 = 0;
    for (params) |p| {
        const size = p.type.size_bits;
        std.debug.assert(std.math.isPowerOfTwo(size) or size % word_bits == 0);
        bits = alignUp(bits, @min(size, word_bits));
        try out.append(arena, .{ .param = p, .first_bit = bits, .num_bits = size });
        bits += size;
    }
    return out.items;
}

fn members(structs: []const Struct, name: []const u8) ![]const []const u8 {
    var found: ?[]const []const u8 = null;
    for (structs) |s| if (std.mem.eql(u8, s.name, name)) {
        if (found != null) return error.DuplicateStruct;
        found = s.members;
    };
    return found orelse error.UnknownStruct;
}

fn id(name: []const u8) std.zig.FormatId {
    return std.zig.fmtId(name);
}

/// generate_marshal_expressions: one expression per message word.
fn marshal(arena: std.mem.Allocator, params: []const Param, structs: []const Struct) ![]const []const u8 {
    var words: std.ArrayList(std.ArrayList(u8)) = .empty;
    for (try positions(arena, params)) |pos| {
        const target = pos.first_bit / word_bits;
        const offset = pos.first_bit % word_bits;
        const need = if (word_bits < pos.num_bits) target + pos.num_bits / word_bits else target + 1;
        while (words.items.len < need) try words.append(arena, .empty);
        if (pos.num_bits == word_bits) {
            std.debug.assert(offset == 0);
            try orInto(arena, &words.items[target], try fullWord(arena, pos.param));
        } else if (pos.num_bits < word_bits) {
            const mask = (@as(u64, 1) << @intCast(pos.num_bits)) - 1;
            var e = try std.fmt.allocPrint(arena, "(w({f}) & 0x{x})", .{ id(pos.param.name), mask });
            if (offset != 0) e = try std.fmt.allocPrint(arena, "({s} << {d})", .{ e, offset });
            try orInto(arena, &words.items[target], e);
        } else {
            std.debug.assert(offset == 0 and pos.param.type.kind == .structure);
            const ms = try members(structs, pos.param.type.name);
            for (0..pos.num_bits / word_bits) |k| {
                try orInto(arena, &words.items[target + k], try std.fmt.allocPrint(arena, "{f}.{f}", .{ id(pos.param.name), id(ms[k]) }));
            }
        }
    }
    var out = try arena.alloc([]const u8, words.items.len);
    for (words.items, 0..) |wd, k| out[k] = wd.items;
    return out;
}

fn fullWord(arena: std.mem.Allocator, p: Param) ![]const u8 {
    return switch (p.type.kind) {
        .bitfield => std.fmt.allocPrint(arena, "{f}.words[0]", .{id(p.name)}),
        else => std.fmt.allocPrint(arena, "w({f})", .{id(p.name)}),
    };
}

fn orInto(arena: std.mem.Allocator, wd: *std.ArrayList(u8), e: []const u8) !void {
    if (0 < wd.items.len) try wd.appendSlice(arena, " | ");
    try wd.appendSlice(arena, e);
}

/// generate_unmarshal_expressions for one parameter: expressions over the
/// message words, with "{w<n>}" standing for word n.
fn unmarshal(arena: std.mem.Allocator, pos: Pos) ![]const []const u8 {
    const first_word = pos.first_bit / word_bits;
    const bit_offset = pos.first_bit % word_bits;
    if (word_bits < pos.num_bits) {
        const out = try arena.alloc([]const u8, pos.num_bits / word_bits);
        for (out, 0..) |*e, k| e.* = try std.fmt.allocPrint(arena, "{{w{d}}}", .{first_word + k});
        return out;
    }
    const mask = if (pos.num_bits == word_bits) 0 else (@as(u64, 1) << @intCast(pos.num_bits)) - 1;
    const one = try arena.alloc([]const u8, 1);
    one[0] = if (pos.num_bits == word_bits)
        try std.fmt.allocPrint(arena, "{{w{d}}}", .{first_word})
    else if (bit_offset == 0)
        try std.fmt.allocPrint(arena, "({{w{d}}} & 0x{x})", .{ first_word, mask })
    else
        try std.fmt.allocPrint(arena, "(({{w{d}}} >> {d}) & 0x{x})", .{ first_word, bit_offset, mask });
    return one;
}

/// Replace each "{w<n>}" with the source of message word n.
fn subst(arena: std.mem.Allocator, e: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < e.len) {
        if (std.mem.startsWith(u8, e[i..], "{w")) {
            const end = std.mem.indexOfScalarPos(u8, e, i, '}').?;
            const n = try std.fmt.parseInt(u32, e[i + 2 .. end], 10);
            if (n < num_mrs) try out.print(arena, "mr{d}", .{n}) else try out.print(arena, "sys.seL4_GetMR({d})", .{n});
            i = end + 1;
        } else {
            try out.append(arena, e[i]);
            i += 1;
        }
    }
    return out.items;
}

fn byRef(p: Param) bool {
    return p.type.kind == .structure;
}

fn resultStruct(s: Stub) bool {
    for (s.outputs) |p| if (!byRef(p)) return true;
    return false;
}

fn paramList(w: *Writer, s: Stub) !void {
    var first = true;
    for (s.inputs) |p| {
        if (!first) try w.writeAll(", ");
        first = false;
        if (byRef(p)) {
            try w.print("{f}: *const {s}", .{ id(p.name), p.type.name });
        } else try w.print("{f}: {s}", .{ id(p.name), p.type.name });
    }
    for (s.outputs) |p| if (byRef(p)) {
        try w.print(", {f}: *{s}", .{ id(p.name), p.type.name });
    };
}

pub fn emitStub(arena: std.mem.Allocator, w: *Writer, s: Stub, structs: []const Struct) !void {
    var std_params: std.ArrayList(Param) = .empty;
    var cap_params: std.ArrayList(Param) = .empty;
    for (s.inputs) |p| try (if (p.type.kind == .cap) &cap_params else &std_params).append(arena, p);
    const exprs = try marshal(arena, std_params.items, structs);
    const extra_caps = cap_params.items[1..];
    const write_regs = std.mem.eql(u8, s.method, "WriteRegisters") and std.mem.eql(u8, s.interface, "seL4_TCB");
    const read_regs = std.mem.eql(u8, s.method, "ReadRegisters");
    const returning_struct = resultStruct(s);
    const ret_type = if (returning_struct) try std.fmt.allocPrint(arena, "{s}_{s}_t", .{ s.interface, s.method }) else "seL4_Error";

    if (returning_struct) {
        try w.print("pub const {s} = extern struct {{\n    @\"error\": c_int,\n", .{ret_type});
        for (s.outputs) |p| if (!byRef(p)) try w.print("    {f}: {s},\n", .{ id(p.name), p.type.name });
        try w.writeAll("};\n\n");
    }

    try w.print("pub fn {s}_{s}(", .{ s.interface, s.method });
    try paramList(w, s);
    try w.print(") {s} {{\n", .{ret_type});
    try w.print("    var result: {s} = undefined;\n", .{ret_type});
    try w.print("    const tag = seL4_MessageInfo_t.new(@intFromEnum(api.invocation_label_t.{s}), 0, {d}, {d});\n", .{ s.id, extra_caps.len, exprs.len });
    try w.writeAll("    var mr0: seL4_Word = undefined;\n    var mr1: seL4_Word = undefined;\n    var mr2: seL4_Word = undefined;\n    var mr3: seL4_Word = undefined;\n");
    for (extra_caps, 0..) |cp, k| try w.print("    sys.seL4_SetCap({d}, {f});\n", .{ k, id(cp.name) });
    for (0..num_mrs) |k| {
        if (k < exprs.len) try w.print("    mr{d} = {s};\n", .{ k, exprs[k] }) else try w.print("    mr{d} = 0;\n", .{k});
    }
    if (write_regs) {
        // C: for (i = 2; i < count; i++) seL4_SetMR(i + 2, ((seL4_Word *)&regs->rflags)[i - 2]);
        const regs_param = std_params.items[std_params.items.len - 1];
        try w.print(
            \\    {{
            \\        const words: *const [@sizeOf(seL4_UserContext) / @sizeOf(seL4_Word)]seL4_Word = @ptrCast({f});
            \\        var i: seL4_Word = {d};
            \\        while (i < count and i < words.len) : (i += 1) sys.seL4_SetMR(@intCast(i + 2), words[i]);
            \\    }}
            \\
        , .{ id(regs_param.name), num_mrs - 2 });
    } else {
        if (num_mrs < exprs.len) for (num_mrs..exprs.len) |k| try w.print("    sys.seL4_SetMR({d}, {s});\n", .{ k, exprs[k] });
    }
    try w.print("    const output_tag = sys.seL4_CallWithMRs({f}, tag, &mr0, &mr1, &mr2, &mr3);\n", .{id(cap_params.items[0].name)});
    const label = if (returning_struct) "result.@\"error\"" else "result";
    if (returning_struct) {
        try w.print("    {s} = @bitCast(@as(u32, @truncate(output_tag.get_label())));\n", .{label});
        try w.print("    if ({s} != @intFromEnum(seL4_Error.seL4_NoError)) {{\n", .{label});
    } else {
        try w.print("    {s} = @enumFromInt(@as(u32, @truncate(output_tag.get_label())));\n", .{label});
        try w.print("    if ({s} != .seL4_NoError) {{\n", .{label});
    }
    for (0..num_mrs) |k| try w.print("        sys.seL4_SetMR({d}, mr{d});\n", .{ k, k });
    if (returning_struct) try w.writeAll("        return result;\n");
    try w.writeAll("    }\n");

    for (try positions(arena, s.outputs)) |pos| {
        const p = pos.param;
        const words = try unmarshal(arena, pos);
        if (byRef(p)) {
            const ms = try members(structs, p.type.name);
            if (read_regs) {
                // C: the first num_mrs members from registers, then
                // for (i = num_mrs; i < count; i++) ((seL4_Word *)&regs->m[num_mrs])[i - num_mrs] = seL4_GetMR(i);
                for (0..num_mrs) |k| try w.print("    {f}.{f} = {s};\n", .{ id(p.name), id(ms[k]), try subst(arena, words[k]) });
                try w.print(
                    \\    {{
                    \\        const words: *[@sizeOf(seL4_UserContext) / @sizeOf(seL4_Word)]seL4_Word = @ptrCast({f});
                    \\        var i: seL4_Word = {d};
                    \\        while (i < count and i < words.len) : (i += 1) words[i] = sys.seL4_GetMR(@intCast(i));
                    \\    }}
                    \\
                , .{ id(p.name), num_mrs });
            } else {
                for (words, 0..) |e, k| try w.print("    {f}.{f} = {s};\n", .{ id(p.name), id(ms[k]), try subst(arena, e) });
            }
        } else {
            for (words) |e| try w.print("    result.{f} = fromWord({s}, {s});\n", .{ id(p.name), p.type.name, try subst(arena, e) });
        }
    }
    try w.writeAll("    return result;\n}\n\n");
}

pub fn emitHeader(w: *Writer) !void {
    try w.writeAll(
        \\// Generated by zeL4 tools/idlgen from spec/libsel4 interface XML: the
        \\// libsel4 client stubs, marshalled as syscall_stub_gen.py's
        \\// sel4_client.h. Do not edit.
        \\
        \\const api = @import("api");
        \\const sel4 = @import("sel4_types");
        \\const sys = @import("sel4_sys");
        \\
        \\const seL4_Word = sel4.seL4_Word;
        \\const seL4_Error = sel4.seL4_Error;
        \\const seL4_MessageInfo_t = sel4.seL4_MessageInfo_t;
        \\const seL4_UserContext = sel4.seL4_UserContext;
        \\
        \\/// C's conversion of an argument to an unsigned word (signed values
        \\/// sign-extend).
        \\inline fn w(x: anytype) seL4_Word {
        \\    const T = @TypeOf(x);
        \\    return switch (@typeInfo(T)) {
        \\        .int => |i| if (i.signedness == .signed)
        \\            @bitCast(@as(i64, x))
        \\        else
        \\            x,
        \\        .comptime_int => x,
        \\        else => @compileError("no word conversion for " ++ @typeName(T)),
        \\    };
        \\}
        \\
        \\/// C's implicit conversion of a word to a narrower result field.
        \\inline fn fromWord(comptime T: type, x: seL4_Word) T {
        \\    const bits = @typeInfo(T).int.bits;
        \\    const U = @Int(.unsigned, bits);
        \\    return @bitCast(@as(U, @truncate(x)));
        \\}
        \\
        \\
    );
}

pub fn emitTypeAliases(w: *Writer, used: []const []const u8) !void {
    for (used) |n| {
        if (std.mem.eql(u8, n, "seL4_Word") or std.mem.eql(u8, n, "seL4_UserContext")) continue;
        try w.print("const {s} = sel4.{s};\n", .{ n, n });
    }
    try w.writeAll("\n");
}

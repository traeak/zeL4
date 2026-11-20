// SPDX-License-Identifier: BSD-2-Clause
//
// `zig build test-stubs`: the generated Zig client stubs against the
// reference build's sel4_client.h (translated by translate-c), stub for
// stub, on random arguments and random kernel replies. Both call the same
// recording primitives (stubs_mock.zig); everything a stub does is
// compared: the invoked cap, the message tag, the four register words, the
// IPC buffer words and caps it writes (before the call and by the time it
// returns), its result, and what it writes through output pointers.

const std = @import("std");
const c = @import("client_c");
const z = @import("stubs");
const mock = @import("sel4_sys");
const sel4 = @import("sel4_types");

const header = @embedFile("sel4_client_h");

const trials = 500;

/// Names of the stub functions in the reference header: the function after
/// each "LIBSEL4_INLINE <type>" line, under any #if. translate-c only has
/// those whose condition held.
fn headerStubNames() []const []const u8 {
    @setEvalBranchQuota(100_000_000);
    comptime var out: []const []const u8 = &.{};
    comptime var lines = std.mem.splitScalar(u8, header, '\n');
    comptime var prev_inline = false;
    inline while (comptime lines.next()) |line| {
        if (prev_inline) {
            if (comptime std.mem.indexOfScalar(u8, line, '(')) |p| out = out ++ .{line[0..p]};
        }
        prev_inline = comptime std.mem.startsWith(u8, line, "LIBSEL4_INLINE ");
    }
    return out;
}

fn isZigStub(comptime name: []const u8) bool {
    if (!std.mem.startsWith(u8, name, "seL4_")) return false;
    return @typeInfo(@TypeOf(@field(z, name))) == .@"fn";
}

/// A header stub present in the translation as a function. translate-c
/// also names each result struct like its function (struct
/// seL4_X86_VCPU_ReadMSR), so only functions count.
fn isCStub(comptime name: []const u8) bool {
    if (!@hasDecl(c, name)) return false;
    return @typeInfo(@TypeOf(@field(c, name))) == .@"fn";
}

const c_stubs = blk: {
    var out: []const []const u8 = &.{};
    // A method with variants under opposite conditions (TCB Configure with
    // and without MCS) appears twice in the header.
    names: for (headerStubNames()) |n| {
        for (out) |o| if (std.mem.eql(u8, o, n)) continue :names;
        if (isCStub(n)) out = out ++ .{n};
    }
    break :blk out;
};

test "the stub sets are equal" {
    @setEvalBranchQuota(1_000_000);
    var missing = false;
    inline for (c_stubs) |n| {
        if (!@hasDecl(z, n)) {
            std.debug.print("C stub {s} has no Zig stub\n", .{n});
            missing = true;
        }
    }
    var z_count: usize = 0;
    inline for (comptime std.meta.declarations(z)) |d| {
        if (comptime isZigStub(d)) {
            z_count += 1;
            if (comptime !isCStub(d)) {
                std.debug.print("Zig stub {s} has no C stub\n", .{d});
                missing = true;
            }
        }
    }
    try std.testing.expect(!missing);
    try std.testing.expectEqual(c_stubs.len, z_count);
    try std.testing.expect(40 < z_count);
}

/// A random value of a stub argument type, or a pointer to one.
fn randomOf(comptime T: type, r: std.Random, store: *[2]sel4.seL4_UserContext, k: usize) T {
    switch (@typeInfo(T)) {
        .int => return r.int(T),
        .@"struct" => {
            var v: T = undefined;
            r.bytes(std.mem.asBytes(&v));
            return v;
        },
        .pointer => |p| {
            comptime std.debug.assert(p.child == sel4.seL4_UserContext);
            r.bytes(std.mem.asBytes(&store[k]));
            return &store[k];
        },
        else => @compileError("no random value for " ++ @typeName(T)),
    }
}

/// The C argument for a Zig argument: same bits, C's type.
fn toC(comptime C: type, x: anytype) C {
    const X = @TypeOf(x);
    return switch (@typeInfo(X)) {
        .pointer => @ptrCast(@constCast(x)),
        .@"struct" => std.mem.bytesToValue(C, std.mem.asBytes(&x)),
        else => @bitCast(x),
    };
}

const Snapshot = struct {
    rec: mock.Record,
    result: [64]u8,
    out: [2]sel4.seL4_UserContext,
};

fn expectSame(name: []const u8, trial: usize, a: Snapshot, b: Snapshot) !void {
    const ok = std.mem.eql(u8, std.mem.asBytes(&a.rec), std.mem.asBytes(&b.rec)) and
        std.mem.eql(u8, &a.result, &b.result) and
        std.mem.eql(u8, std.mem.asBytes(&a.out), std.mem.asBytes(&b.out));
    if (ok) return;
    std.debug.print("{s}, trial {d}: C and Zig differ\n  C:   {any}\n  Zig: {any}\n", .{ name, trial, a.rec, b.rec });
    std.debug.print("  result C {x}\n  result Zig {x}\n", .{ a.result, b.result });
    return error.StubsDiffer;
}

/// The bytes of a result: the error code and each output field, without
/// struct padding.
fn resultBytes(x: anytype) [64]u8 {
    var out: [64]u8 = @splat(0);
    const X = @TypeOf(x);
    switch (@typeInfo(X)) {
        .@"struct" => |s| {
            var off: usize = 0;
            inline for (s.field_names) |f| {
                const v = @field(x, f);
                const bytes = std.mem.asBytes(&v);
                @memcpy(out[off..][0..bytes.len], bytes);
                off += bytes.len;
            }
        },
        else => {
            const bytes = std.mem.asBytes(&x);
            @memcpy(out[0..bytes.len], bytes);
        },
    }
    return out;
}

fn runStub(comptime name: []const u8, r: std.Random) !void {
    const zf = @field(z, name);
    const cf = @field(c, name);
    const ZP = @typeInfo(@TypeOf(zf)).@"fn".param_types;
    const CP = @typeInfo(@TypeOf(cf)).@"fn".param_types;
    comptime std.debug.assert(ZP.len == CP.len);
    const is_regs = comptime (std.mem.eql(u8, name, "seL4_TCB_WriteRegisters") or std.mem.eql(u8, name, "seL4_TCB_ReadRegisters"));

    for (0..trials) |trial| {
        var store: [2]sel4.seL4_UserContext = undefined;
        var zargs: std.meta.ArgsTuple(@TypeOf(zf)) = undefined;
        inline for (ZP, 0..) |p, k| {
            zargs[k] = randomOf(p.?, r, &store, k % 2);
            // The register count: C indexes past seL4_UserContext beyond
            // 20 (see stubs.zig); keep to what C can do.
            if (is_regs and k == 3) zargs[k] = r.uintAtMost(sel4.seL4_Word, 20);
        }
        // The kernel's answer: half the time no error, so the output path
        // runs.
        var rp: mock.Reply = undefined;
        r.bytes(std.mem.asBytes(&rp));
        if (r.boolean()) rp.tag = rp.tag.set_label(0);
        const out_init = store;

        // C.
        mock.reset(rp);
        var cargs: std.meta.ArgsTuple(@TypeOf(cf)) = undefined;
        inline for (CP, 0..) |p, k| cargs[k] = toC(p.?, zargs[k]);
        const cres = @call(.auto, cf, cargs);
        mock.finish();
        const csnap: Snapshot = .{ .rec = mock.rec, .result = resultBytes(cres), .out = store };

        // Zig, from the same state.
        store = out_init;
        mock.reset(rp);
        const zres = @call(.auto, zf, zargs);
        mock.finish();
        const zsnap: Snapshot = .{ .rec = mock.rec, .result = resultBytes(zres), .out = store };

        try std.testing.expectEqual(@as(u32, 1), csnap.rec.calls);
        try std.testing.expect(!csnap.rec.bad_index);
        try expectSame(name, trial, csnap, zsnap);
    }
}

test "each Zig stub does what the C stub does" {
    @setEvalBranchQuota(1_000_000);
    var prng: std.Random.DefaultPrng = .init(0x5e14);
    const r = prng.random();
    var n: usize = 0;
    inline for (comptime std.meta.declarations(z)) |d| {
        if (comptime isZigStub(d)) {
            try runStub(d, r);
            n += 1;
        }
    }
    try std.testing.expect(40 < n);
}

/// The reference headers' bitfield functions assert their arguments.
export fn __assert_fail(expr: [*:0]const u8, file: [*:0]const u8, line: c_uint, func: [*:0]const u8) callconv(.c) noreturn {
    std.debug.panic("C assertion failed: {s} ({s}:{d}, {s})", .{ expr, file, line, func });
}

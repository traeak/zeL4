// SPDX-License-Identifier: BSD-2-Clause
//
// `zig build test-stubs`, the typed layer (M10 step 1): each generated
// method against the client stub it wraps, both over the recording mock
// (stubs_mock.zig). For random arguments and kernel replies, the method
// must make the same call (cap, tag, registers, IPC buffer words and caps),
// write the same outputs, and return the stub's result as an error union:
// the error named like the seL4_Error code (seL4_RangeError is
// error.RangeError), or the stub's output value on success. Also: every
// stub has exactly one method and every method one stub, and the generated
// file re-exports everything public in libsel4/caps.zig.

const std = @import("std");
const z = @import("stubs");
const typed = @import("typed");
const core = @import("core");
const mock = @import("sel4_sys");
const sel4 = @import("sel4_types");

const trials = 200;

fn isStub(comptime name: []const u8) bool {
    if (!std.mem.startsWith(u8, name, "seL4_")) return false;
    return @typeInfo(@TypeOf(@field(z, name))) == .@"fn";
}

/// seL4_X86_Page_Map: type X86_Page, method map.
fn split(comptime name: []const u8) struct { []const u8, []const u8 } {
    const rest = name["seL4_".len..];
    const i = std.mem.lastIndexOfScalar(u8, rest, '_').?;
    const m = rest[i + 1 ..];
    return .{ rest[0..i], &[_]u8{std.ascii.toLower(m[0])} ++ m[1..] };
}

fn isCapType(comptime T: type) bool {
    return @typeInfo(T) == .@"enum" and @hasDecl(T, "cptr") and @hasDecl(T, "from");
}

const helpers = [_][]const u8{ "from", "cptr", "any" };

fn isMethod(comptime T: type, comptime d: []const u8) bool {
    for (helpers) |h| if (comptime std.mem.eql(u8, h, d)) return false;
    return @typeInfo(@TypeOf(@field(T, d))) == .@"fn";
}

test "stubs and methods correspond one to one" {
    @setEvalBranchQuota(1_000_000);
    var stubs_n: usize = 0;
    inline for (comptime std.meta.declarations(z)) |d| {
        if (comptime !isStub(d)) continue;
        stubs_n += 1;
        const tn, const mn = comptime split(d);
        if (!@hasDecl(typed, tn) or !@hasDecl(@field(typed, tn), mn)) {
            std.debug.print("{s} has no method {s}.{s}\n", .{ d, tn, mn });
            return error.MissingMethod;
        }
    }
    var methods_n: usize = 0;
    inline for (comptime std.meta.declarations(typed)) |d| {
        const v = @field(typed, d);
        if (@TypeOf(v) != type or comptime !isCapType(v)) continue;
        // The core's kinds have IPC calls, not invocations.
        if (@hasDecl(core, d)) continue;
        inline for (comptime std.meta.declarations(v)) |m| {
            if (comptime isMethod(v, m)) methods_n += 1;
        }
    }
    try std.testing.expectEqual(stubs_n, methods_n);
    try std.testing.expect(40 < stubs_n);
}

test "the core is re-exported" {
    inline for (comptime std.meta.declarations(core)) |d| {
        if (!@hasDecl(typed, d)) {
            std.debug.print("libsel4/caps.zig's {s} is not in the typed layer\n", .{d});
            return error.NotReexported;
        }
    }
}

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

/// The typed argument for a stub argument.
fn toTyped(comptime T: type, x: anytype) T {
    if (@typeInfo(T) == .@"enum") return @enumFromInt(x);
    return x;
}

/// The error a stub's code must become, by name.
fn expectedError(code: u32) []const u8 {
    const E = sel4.seL4_Error;
    inline for (@typeInfo(E).@"enum".field_names) |f| {
        if (code == @intFromEnum(@field(E, f))) {
            if (comptime std.mem.eql(u8, f, "seL4_NumErrors")) return "UnknownError";
            return f["seL4_".len..];
        }
    }
    return "UnknownError";
}

fn runOne(comptime name: []const u8, r: std.Random) !void {
    const tn, const mn = comptime split(name);
    const sf = @field(z, name);
    const tf = @field(@field(typed, tn), mn);
    const SP = @typeInfo(@TypeOf(sf)).@"fn".param_types;
    const TP = @typeInfo(@TypeOf(tf)).@"fn".param_types;
    comptime std.debug.assert(SP.len == TP.len);
    const is_regs = comptime (std.mem.eql(u8, name, "seL4_TCB_WriteRegisters") or std.mem.eql(u8, name, "seL4_TCB_ReadRegisters"));

    for (0..trials) |trial| {
        var store: [2]sel4.seL4_UserContext = undefined;
        var sargs: std.meta.ArgsTuple(@TypeOf(sf)) = undefined;
        inline for (SP, 0..) |p, k| {
            sargs[k] = randomOf(p.?, r, &store, k % 2);
            if (is_regs and k == 3) sargs[k] = r.uintAtMost(sel4.seL4_Word, 20);
        }
        var targs: std.meta.ArgsTuple(@TypeOf(tf)) = undefined;
        inline for (TP, 0..) |p, k| targs[k] = toTyped(p.?, sargs[k]);

        var rp: mock.Reply = undefined;
        r.bytes(std.mem.asBytes(&rp));
        // Half successes; the rest each error code and some the kernel
        // never sends.
        const code: u64 = if (r.boolean()) 0 else r.uintAtMost(u64, 14);
        rp.tag = rp.tag.set_label(code);
        const out_init = store;

        mock.reset(rp);
        const sres = @call(.auto, sf, sargs);
        mock.finish();
        const srec = mock.rec;
        const sout = store;

        store = out_init;
        mock.reset(rp);
        const tres = @call(.auto, tf, targs);
        mock.finish();

        const same = std.mem.eql(u8, std.mem.asBytes(&srec), std.mem.asBytes(&mock.rec)) and
            std.mem.eql(u8, std.mem.asBytes(&sout), std.mem.asBytes(&store));
        if (!same) {
            std.debug.print("{s}, trial {d}: the typed method's call differs from the stub's\n", .{ name, trial });
            return error.CallsDiffer;
        }

        const SR = @TypeOf(sres);
        const scode: u32 = if (SR == sel4.seL4_Error) @intFromEnum(sres) else @bitCast(sres.@"error");
        if (tres) |v| {
            if (scode != 0) {
                std.debug.print("{s}, trial {d}: code {d} but no error\n", .{ name, trial, scode });
                return error.ResultsDiffer;
            }
            if (SR != sel4.seL4_Error) {
                const fields = comptime @typeInfo(SR).@"struct".field_names;
                // The one output after the error field.
                comptime std.debug.assert(fields.len == 2);
                try std.testing.expectEqual(@field(sres, fields[1]), v);
            }
        } else |e| {
            const want = expectedError(scode);
            if (scode == 0 or !std.mem.eql(u8, want, @errorName(e))) {
                std.debug.print("{s}, trial {d}: code {d} gave error.{s}, want {s}\n", .{ name, trial, scode, @errorName(e), want });
                return error.ResultsDiffer;
            }
        }
    }
}

test "each typed method does what its stub does" {
    @setEvalBranchQuota(1_000_000);
    var prng: std.Random.DefaultPrng = .init(0x7e9d);
    const r = prng.random();
    var n: usize = 0;
    inline for (comptime std.meta.declarations(z)) |d| {
        if (comptime isStub(d)) {
            try runOne(d, r);
            n += 1;
        }
    }
    try std.testing.expect(40 < n);
}

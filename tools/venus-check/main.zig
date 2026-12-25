// SPDX-License-Identifier: BSD-2-Clause
//
// Check that a virglrenderer library can do what the tests of M16 need: it
// starts with Venus and its render server, as QEMU starts it; it offers Venus,
// in the version of the wire format that user/venus writes, with memory that the
// host allocates for answers (the blob with the number 0); and a context for it
// can be made, which takes the render server.
//
// Without this, all that a test would see is a device that answers nothing.
//
// Usage: venus-check <libvirglrenderer.so>

const std = @import("std");

/// virglrenderer's interface, as far as it is used here.
const Callbacks = extern struct {
    version: c_int = 3,
    write_fence: ?*const fn (?*anyopaque, u32) callconv(.c) void,
    create_gl_context: ?*const anyopaque = null,
    destroy_gl_context: ?*const anyopaque = null,
    make_current: ?*const anyopaque = null,
    get_drm_fd: ?*const anyopaque = null,
    write_context_fence: ?*const fn (?*anyopaque, u32, u32, u64) callconv(.c) void,
    get_server_fd: ?*const anyopaque = null,
    get_egl_display: ?*const anyopaque = null,
};
const Init = *const fn (?*anyopaque, c_int, *Callbacks) callconv(.c) c_int;
const GetCapSet = *const fn (u32, *u32, *u32) callconv(.c) void;
const FillCaps = *const fn (u32, u32, *anyopaque) callconv(.c) void;
const CreateContext = *const fn (u32, u32, u32, [*]const u8) callconv(.c) c_int;

/// Fences from a thread, no OpenGL, Venus in the render server.
const flags = 1 << 1 | 1 << 6 | 1 << 7 | 1 << 8 | 1 << 9;
const venus = 4;
/// What user/venus is written for.
const wire_format = 1;

/// The first words of what it says of Venus. The rest is longer in newer
/// versions.
const words = 5;
const blob_0 = 4;

fn judge(caps: []align(4) const u8) error{ TooShort, WireFormat, NoBlob0 }!void {
    if (caps.len < words * 4) return error.TooShort;
    const w: []const u32 = @ptrCast(caps[0 .. words * 4]);
    if (w[0] != wire_format) return error.WireFormat;
    if (w[blob_0] == 0) return error.NoBlob0;
}

fn fence(_: ?*anyopaque, _: u32) callconv(.c) void {}
fn contextFence(_: ?*anyopaque, _: u32, _: u32, _: u64) callconv(.c) void {}

fn fail(comptime format: []const u8, args: anytype) u8 {
    std.debug.print("venus-check: " ++ format ++ "\n", args);
    return 1;
}

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 2) return fail("usage: venus-check <libvirglrenderer.so>", .{});
    var lib = std.DynLib.open(args[1]) catch |e| return fail("{s}: {s}", .{ args[1], @errorName(e) });
    const start = lib.lookup(Init, "virgl_renderer_init") orelse return fail("not virglrenderer", .{});
    const getCapSet = lib.lookup(GetCapSet, "virgl_renderer_get_cap_set") orelse return fail("not virglrenderer", .{});
    const fillCaps = lib.lookup(FillCaps, "virgl_renderer_fill_caps") orelse return fail("not virglrenderer", .{});
    const createContext = lib.lookup(CreateContext, "virgl_renderer_context_create_with_flags") orelse return fail("it is too old: it has no kinds of contexts", .{});

    var callbacks: Callbacks = .{ .write_fence = fence, .write_context_fence = contextFence };
    const r = start(&callbacks, flags, &callbacks);
    if (r != 0) return fail("it does not start with Venus ({d}); was it built without?", .{r});
    var version: u32 = 0;
    var size: u32 = 0;
    getCapSet(venus, &version, &size);
    if (size == 0) return fail("it does not offer Venus", .{});
    const caps = try arena.alignedAlloc(u8, .@"4", size);
    @memset(caps, 0);
    fillCaps(venus, version, caps.ptr);
    judge(caps) catch |e| return fail("what it says of Venus: {s}", .{@errorName(e)});
    const name = "venus-check";
    const c = createContext(1, venus, name.len, name);
    if (c != 0) return fail("no context for Venus ({d}); does its render server run?", .{c});
    std.debug.print("venus-check: Venus, wire format {d}\n", .{wire_format});
    return 0;
}

test "what it says of Venus" {
    const expectError = std.testing.expectError;
    var w = [_]u32{ wire_format, 0, 1, 1, 1, 0 };
    try judge(std.mem.sliceAsBytes(&w));
    try expectError(error.TooShort, judge(std.mem.sliceAsBytes(w[0..4])));
    w[0] = wire_format + 1;
    try expectError(error.WireFormat, judge(std.mem.sliceAsBytes(&w)));
    w[0] = wire_format;
    w[blob_0] = 0;
    try expectError(error.NoBlob0, judge(std.mem.sliceAsBytes(&w)));
}

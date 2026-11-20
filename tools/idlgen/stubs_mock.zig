// SPDX-License-Identifier: BSD-2-Clause
//
// Recording stand-ins for the four primitives libsel4's client stubs call,
// used by `zig build test-stubs` in place of the real sel4_sys module. The
// same state backs the Zig functions (called by the generated Zig stubs)
// and C-ABI exports (called by the reference sel4_client.h, translated by
// translate-c), so both see one IPC buffer and one "kernel".

const sel4 = @import("sel4_types");
const seL4_Word = sel4.seL4_Word;
const seL4_CPtr = sel4.seL4_CPtr;
const seL4_MessageInfo_t = sel4.seL4_MessageInfo_t;

/// Written by the test before each call: what the "kernel" answers.
pub const Reply = struct {
    tag: seL4_MessageInfo_t,
    mrs: [4]seL4_Word,
    /// Message registers 4.. as the kernel leaves them in the IPC buffer.
    buf: [120]seL4_Word,
};

/// What a stub did. Untouched buffer words and caps keep the sentinel.
pub const Record = struct {
    calls: u32,
    dest: seL4_CPtr,
    tag: seL4_MessageInfo_t,
    in_mrs: [4]seL4_Word,
    /// The IPC buffer's message words when the call was made.
    in_buf: [120]seL4_Word,
    caps: [3]seL4_CPtr,
    /// The IPC buffer's message words when the stub returned.
    out_buf: [120]seL4_Word,
    /// An index outside the buffer was used.
    bad_index: bool,
};

pub const sentinel: seL4_Word = 0x5e5e5e5e5e5e5e5e;

pub var reply: Reply = undefined;
pub var rec: Record = undefined;
var buf: [120]seL4_Word = undefined;

pub fn reset(r: Reply) void {
    reply = r;
    buf = @splat(sentinel);
    rec = .{
        .calls = 0,
        .dest = sentinel,
        .tag = .{ .words = .{sentinel} },
        .in_mrs = @splat(sentinel),
        .in_buf = @splat(sentinel),
        .caps = @splat(sentinel),
        .out_buf = undefined,
        .bad_index = false,
    };
}

pub fn finish() void {
    rec.out_buf = buf;
}

/// Takes optional pointers like libsel4's (C accepts NULL); the stubs
/// always pass all four.
pub fn seL4_CallWithMRs(dest: seL4_CPtr, tag: seL4_MessageInfo_t, mr0: ?*seL4_Word, mr1: ?*seL4_Word, mr2: ?*seL4_Word, mr3: ?*seL4_Word) seL4_MessageInfo_t {
    rec.calls += 1;
    rec.dest = dest;
    rec.tag = tag;
    rec.in_mrs = .{ mr0.?.*, mr1.?.*, mr2.?.*, mr3.?.* };
    rec.in_buf = buf;
    mr0.?.* = reply.mrs[0];
    mr1.?.* = reply.mrs[1];
    mr2.?.* = reply.mrs[2];
    mr3.?.* = reply.mrs[3];
    buf = reply.buf;
    return reply.tag;
}

pub fn seL4_SetMR(i: c_int, v: seL4_Word) void {
    if (i < 0 or buf.len <= i) {
        rec.bad_index = true;
        return;
    }
    buf[@intCast(i)] = v;
}

pub fn seL4_GetMR(i: c_int) seL4_Word {
    if (i < 0 or buf.len <= i) {
        rec.bad_index = true;
        return 0;
    }
    return buf[@intCast(i)];
}

pub fn seL4_SetCap(i: c_int, cptr: seL4_CPtr) void {
    if (i < 0 or rec.caps.len <= i) {
        rec.bad_index = true;
        return;
    }
    rec.caps[@intCast(i)] = cptr;
}

// C ABI versions for the translated reference stubs.

fn cCallWithMRs(dest: seL4_CPtr, tag: seL4_MessageInfo_t, mr0: ?*seL4_Word, mr1: ?*seL4_Word, mr2: ?*seL4_Word, mr3: ?*seL4_Word) callconv(.c) seL4_MessageInfo_t {
    return seL4_CallWithMRs(dest, tag, mr0, mr1, mr2, mr3);
}
fn cSetMR(i: c_int, v: seL4_Word) callconv(.c) void {
    seL4_SetMR(i, v);
}
fn cGetMR(i: c_int) callconv(.c) seL4_Word {
    return seL4_GetMR(i);
}
fn cSetCap(i: c_int, cptr: seL4_CPtr) callconv(.c) void {
    seL4_SetCap(i, cptr);
}

comptime {
    @export(&cCallWithMRs, .{ .name = "seL4_CallWithMRs" });
    @export(&cSetMR, .{ .name = "seL4_SetMR" });
    @export(&cGetMR, .{ .name = "seL4_GetMR" });
    @export(&cSetCap, .{ .name = "seL4_SetCap" });
}

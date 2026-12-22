// SPDX-License-Identifier: BSD-2-Clause
//
// The first root task built on zeL4's libsel4 and user/rt: it retypes an
// untyped into a TCB, an endpoint and a notification, starts a second
// thread, and does an IPC round trip with it (a call with message registers
// past the four in registers and a cap, answered by a reply), then waits
// for the thread to signal it. Its output is compared with the reference
// kernel's (`zig build test-bootlog`).

const std = @import("std");
const sel4 = @import("sel4");
const cast = sel4.cast;
const rt = @import("rt");
const t = sel4.types;
const sys = sel4.sys;
const client = sel4.client;

pub const panic = rt.panic;
const print = rt.print;

/// A large stack (in .bss) makes the loaded image larger than the boot
/// module, so the kernel's move of the loaded image down to the end of the
/// kernel copies between overlapping regions (sel4test's driver image does
/// this; it once panicked zeL4's @memcpy).
pub const rt_stack_size = 8 << 20;

comptime {
    _ = rt;
}

var bi: *const t.seL4_BootInfo = undefined;

// Slots, from the start of the bootinfo's empty region. Their numbers are
// not printed: the region's start depends on the kernel's untyped count.
var ep: t.seL4_CPtr = 0;
var ntfn: t.seL4_CPtr = 0;
var tcb: t.seL4_CPtr = 0;
var received: t.seL4_CPtr = 0;

/// Initialised thread-local data: each thread starts with its own copy of
/// the TLS image (rt copies .tdata), whatever other threads do to theirs.
threadlocal var tls_word: u64 = 0x7e57;

var thread_stack: [16 * 1024]u8 align(16) = undefined;
var thread_tls: [4096]u8 align(64) = undefined;
var thread_ipc: t.seL4_IPCBuffer align(4096) = undefined;

/// The largest RAM untyped at or above 16 MiB: the same on both kernels
/// (the untypeds below 8 MiB cover their images and differ).
fn findUntyped() ?usize {
    var best: ?usize = null;
    const n = bi.untyped.end - bi.untyped.start;
    for (bi.untypedList[0..n], 0..) |u, i| {
        if (u.isDevice != 0 or u.paddr < 0x1000000) continue;
        if (best) |b| {
            if (u.sizeBits <= bi.untypedList[b].sizeBits) continue;
        }
        best = i;
    }
    return best;
}

fn check(what: []const u8, err: t.seL4_Error) void {
    if (err != .seL4_NoError) {
        print("{s} failed: {s}\n", .{ what, @tagName(err) });
        sys.seL4_DebugHalt();
    }
}

/// The second thread: answer one call, then signal and wait forever.
fn threadMain(arg: usize) callconv(.c) noreturn {
    var badge: t.seL4_Word = 0;
    const info = sys.seL4_Recv(ep, &badge);
    print("thread: arg {x}, badge {x}, label {x}, {d} words, {d} caps\n", .{ arg, badge, info.get_label(), info.get_length(), info.get_extraCaps() });
    print("thread: thread-local word {x}\n", .{tls_word});
    var sum: t.seL4_Word = 0;
    for (0..info.get_length()) |i| sum +%= sys.seL4_GetMR(cast(c_int, i));
    print("thread: received cap type {d}\n", .{sys.seL4_DebugCapIdentify(received)});
    sys.seL4_SetMR(0, sum);
    sys.seL4_SetMR(1, info.get_length());
    sys.seL4_Reply(t.seL4_MessageInfo_t.new(0x42, 0, 0, 2));
    sys.seL4_Signal(ntfn);
    while (true) sys.seL4_Wait(ntfn, null);
}

pub fn main(boot: *const t.seL4_BootInfo) void {
    bi = boot;
    print("ZEL4-HELLO-BEGIN\n", .{});
    const ui = findUntyped() orelse {
        print("no untyped above 16 MiB\n", .{});
        return;
    };
    const u = bi.untypedList[ui];
    print("untyped: paddr {x}, {d} bits\n", .{ u.paddr, u.sizeBits });
    const ut = bi.untyped.start + ui;

    ep = bi.empty.start;
    ntfn = ep + 1;
    tcb = ep + 2;
    received = ep + 3;
    const root = t.seL4_CapInitThreadCNode;
    check("retype endpoint", client.seL4_Untyped_Retype(ut, t.seL4_EndpointObject, 0, root, 0, 0, ep, 1));
    check("retype notification", client.seL4_Untyped_Retype(ut, t.seL4_NotificationObject, 0, root, 0, 0, ntfn, 1));
    check("retype tcb", client.seL4_Untyped_Retype(ut, t.seL4_TCBObject, 0, root, 0, 0, tcb, 1));
    print("cap types: endpoint {d}, notification {d}, tcb {d}\n", .{
        sys.seL4_DebugCapIdentify(ep), sys.seL4_DebugCapIdentify(ntfn), sys.seL4_DebugCapIdentify(tcb),
    });

    tls_word += 1;
    print("root: thread-local word {x}\n", .{tls_word});

    // Below the root task's priority: it runs only while the root task
    // waits, so only one thread prints at a time.
    check("start thread", rt.Thread.start(.{
        .tcb = tcb,
        .priority = 100,
        .ipc_buffer = &thread_ipc,
        .ipc_buffer_frame = rt.imageFrameCap(bi, @intFromPtr(&thread_ipc)),
        .stack = &thread_stack,
        .tls = &thread_tls,
        .entry = &threadMain,
        .arg = 0x5eed,
        .name = "hello-thread",
    }));

    // The thread receives caps into `received`.
    const tbuf = &thread_ipc;
    tbuf.receiveCNode = root;
    tbuf.receiveIndex = received;
    tbuf.receiveDepth = t.seL4_WordBits;

    // Call with 10 words (6 through the IPC buffer) and the notification
    // cap.
    for (0..10) |i| sys.seL4_SetMR(cast(c_int, i), 0x100 + i);
    sys.seL4_SetCap(0, ntfn);
    const reply = sys.seL4_Call(ep, t.seL4_MessageInfo_t.new(0x1234, 0, 1, 10));
    print("root: reply label {x}, sum {x}, count {d}\n", .{ reply.get_label(), sys.seL4_GetMR(0), sys.seL4_GetMR(1) });

    // The thread signals the notification it was sent a copy of.
    var badge: t.seL4_Word = 0;
    sys.seL4_Wait(ntfn, &badge);
    print("root: signalled, badge {x}\n", .{badge});
    print("ZEL4-HELLO-OK\n", .{});
}

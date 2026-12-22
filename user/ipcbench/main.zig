// SPDX-License-Identifier: BSD-2-Clause
//
// IPC benchmark: the cost of a message-passing round trip, measured from
// user space with the time stamp counter, for comparing kernels
// (`zig build bench-ipc`; PLAN.md, "IPC benchmark").
//
// The root task (the client) calls an endpoint; a second thread (the
// server) at the same priority answers each call with seL4_ReplyRecv,
// echoing the message. Measured, each as round trips per batch:
//   yield     seL4_Yield, a system call that switches to no other thread
//   call0     seL4_Call + seL4_ReplyRecv, an empty message
//   call4     the same with 4 words (all in registers; upstream's fastpath
//             takes messages up to this length)
//   call10    the same with 10 words (6 through the IPC buffer)
// Each line gives the median and the minimum of the batches' mean cost in
// TSC ticks, to a tenth, and the median in nanoseconds. The numbers depend on the machine and on timing;
// they are not compared by the output tests.
//
// Uses only system calls that every kernel configuration has, apart from
// the debug output (seL4_DebugPutChar, which needs CONFIG_PRINTING only):
// the reference kernel without CONFIG_DEBUG_BUILD runs it too. The final
// seL4_DebugHalt is then an unknown system call; the marker comes first.

const std = @import("std");
const sel4 = @import("sel4");
const cast = sel4.cast;
const rt = @import("rt");
const t = sel4.types;
const sys = sel4.sys;
const client = sel4.client;

pub const panic = rt.panic;
const print = rt.print;

comptime {
    _ = rt;
}

const batches = 101;
const per_batch = 1000;
const warmup = 2000;

var bi: *const t.seL4_BootInfo = undefined;
var ep: t.seL4_CPtr = 0;
var tcb: t.seL4_CPtr = 0;

var thread_stack: [16 * 1024]u8 align(16) = undefined;
var thread_tls: [4096]u8 align(64) = undefined;
var thread_ipc: t.seL4_IPCBuffer align(4096) = undefined;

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
    if (err != .seL4_NoError) @panic(what);
}

/// The time stamp counter, ordered after earlier instructions.
fn rdtsc() u64 {
    var lo: u32 = undefined;
    var hi: u32 = undefined;
    asm volatile ("lfence; rdtsc"
        : [lo] "={eax}" (lo),
          [hi] "={edx}" (hi),
        :
        : .{ .memory = true });
    return (@as(u64, hi) << 32) | lo;
}

/// The server: echo every call.
fn serverMain(_: usize) callconv(.c) noreturn {
    var badge: t.seL4_Word = 0;
    var info = sys.seL4_Recv(ep, &badge);
    while (true) info = sys.seL4_ReplyRecv(ep, info, &badge);
}

const Op = enum { yield, call0, call4, call10 };

fn runOnce(comptime op: Op) void {
    switch (op) {
        .yield => sys.seL4_Yield(),
        .call0 => _ = sys.seL4_Call(ep, t.seL4_MessageInfo_t.new(0, 0, 0, 0)),
        .call4 => _ = sys.seL4_Call(ep, t.seL4_MessageInfo_t.new(0, 0, 0, 4)),
        .call10 => _ = sys.seL4_Call(ep, t.seL4_MessageInfo_t.new(0, 0, 0, 10)),
    }
}

/// The TSC's rate as the kernel measured it at boot, from the extra
/// bootinfo after the bootinfo frame; 0 if it is not there.
fn tscMhz() u32 {
    const base = @intFromPtr(bi) + 4096;
    var off: usize = 0;
    while (off < bi.extraLen) {
        const h: *align(1) const t.seL4_BootInfoHeader = @ptrFromInt(base + off);
        if (h.id == t.SEL4_BOOTINFO_HEADER_X86_TSC_FREQ) {
            const mhz: *align(1) const u32 = @ptrFromInt(base + off + @sizeOf(t.seL4_BootInfoHeader));
            return mhz.*;
        }
        if (h.len == 0) break;
        off += h.len;
    }
    return 0;
}

var tsc_mhz: u32 = 0;

/// Mean cost per operation of each batch, in tenths of a tick.
var results: [batches]u64 = @splat(0);

fn measure(comptime op: Op) void {
    for (0..10) |i| sys.seL4_SetMR(cast(c_int, i), 0x100 + i);
    for (0..warmup) |_| runOnce(op);
    for (&results) |*r| {
        const t0 = rdtsc();
        for (0..per_batch) |_| runOnce(op);
        const t1 = rdtsc();
        r.* = (t1 -% t0) * 10 / per_batch;
    }
    std.mem.sort(u64, &results, {}, std.sort.asc(u64));
    const med = results[batches / 2];
    const min = results[0];
    // Tenths of a tick to nanoseconds.
    const ns = if (tsc_mhz == 0) 0 else med * 100 / tsc_mhz;
    print("IPCBENCH {s} median={d}.{d} min={d}.{d} median_ns={d}\n", .{ @tagName(op), med / 10, med % 10, min / 10, min % 10, ns });
}

pub fn main(boot: *const t.seL4_BootInfo) void {
    bi = boot;
    print("ZEL4-IPCBENCH-BEGIN\n", .{});
    const ui = findUntyped() orelse @panic("no untyped above 16 MiB");
    const ut = bi.untyped.start + ui;
    ep = bi.empty.start;
    tcb = ep + 1;
    const root = t.seL4_CapInitThreadCNode;
    check("retype endpoint", client.seL4_Untyped_Retype(ut, t.seL4_EndpointObject, 0, root, 0, 0, ep, 1));
    check("retype tcb", client.seL4_Untyped_Retype(ut, t.seL4_TCBObject, 0, root, 0, 0, tcb, 1));
    // The root task's priority (seL4_MaxPrio): upstream's fastpath takes a
    // call only to a thread of at least the caller's priority, and a reply
    // only to one at the highest runnable priority.
    check("start server", rt.Thread.start(.{
        .tcb = tcb,
        .priority = t.seL4_MaxPrio,
        .ipc_buffer = &thread_ipc,
        .ipc_buffer_frame = rt.imageFrameCap(bi, @intFromPtr(&thread_ipc)),
        .stack = &thread_stack,
        .tls = &thread_tls,
        .entry = &serverMain,
    }));
    tsc_mhz = tscMhz();
    print("IPCBENCH batches={d} per_batch={d} tsc_mhz={d} (TSC ticks per round trip)\n", .{ batches, per_batch, tsc_mhz });
    measure(.yield);
    measure(.call0);
    measure(.call4);
    measure(.call10);
    print("ZEL4-IPCBENCH-OK\n", .{});
}

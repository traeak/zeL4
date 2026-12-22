// SPDX-License-Identifier: BSD-2-Clause
//
// M10 step 1: a root task on the typed libsel4 layer (sel4.caps) alone,
// apart from user/rt starting its thread. It retypes objects, copies and
// mints caps, maps a frame through page-table objects it creates, makes a
// thread run with a priority it sets, calls it through a badged endpoint
// and is signalled back; and it checks that failing invocations return
// the right errors. Each check prints its result and counts a failure
// when it is not the expected one: comparing the output with the
// reference kernel's (test-bootlog) shows the kernels agree, the
// expectations that the layer does what it says.

const std = @import("std");
const sel4 = @import("sel4");
const cast = sel4.cast;
const rt = @import("rt");
const caps = sel4.caps;
const t = sel4.types;

pub const panic = rt.panic;
const print = rt.print;

comptime {
    _ = rt;
}

var failures: u32 = 0;

/// Report an invocation's result against what it should be.
fn expect(what: []const u8, got: caps.Error!void, want: ?caps.Error) void {
    if (got) |_| {
        print("{s}: ok\n", .{what});
        if (want) |w| {
            print("  FAIL: expected error.{s}\n", .{@errorName(w)});
            failures += 1;
        }
    } else |e| {
        print("{s}: error.{s}\n", .{ what, @errorName(e) });
        if (want == null or want.? != e) {
            print("  FAIL: expected {s}\n", .{if (want) |w| @errorName(w) else "success"});
            failures += 1;
        }
    }
}

fn expectEq(what: []const u8, got: u64, want: u64) void {
    print("{s}: {x}\n", .{ what, got });
    if (got != want) {
        print("  FAIL: expected {x}\n", .{want});
        failures += 1;
    }
}

const root: caps.CNode = .from(t.seL4_CapInitThreadCNode);
const self_tcb: caps.TCB = .from(t.seL4_CapInitThreadTCB);
const vspace: caps.X64_PML4 = .from(t.seL4_CapInitThreadVSpace);
const depth = t.seL4_WordBits;

var ep: caps.Endpoint = undefined;
var badged: caps.Endpoint = undefined;
var ntfn: caps.Notification = undefined;

var thread_stack: [16 * 1024]u8 align(16) = undefined;
var thread_tls: [4096]u8 align(64) = undefined;
var thread_ipc: t.seL4_IPCBuffer align(4096) = undefined;

/// The second thread: answer one call with the badge and the sum of the
/// words it carried, then signal and wait forever.
fn threadMain(_: usize) callconv(.c) noreturn {
    const got = ep.recv();
    var sum: caps.Word = 0;
    for (0..got.info.get_length()) |i| sum +%= caps.getMR(i);
    caps.setMR(0, got.badge);
    caps.setMR(1, sum);
    caps.reply(caps.message(0x51, 2, 0));
    ntfn.signal();
    while (true) _ = ntfn.wait();
}

/// The largest RAM untyped at or above 16 MiB: the same on both kernels.
fn findUntyped(bi: *const t.seL4_BootInfo) ?usize {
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

pub fn main(bi: *const t.seL4_BootInfo) void {
    print("ZEL4-CAPS-BEGIN\n", .{});
    const ui = findUntyped(bi) orelse @panic("no untyped above 16 MiB");
    const info = bi.untypedList[ui];
    const ut: caps.Untyped = .from(bi.untyped.start + ui);
    print("untyped: paddr {x}, {d} bits\n", .{ info.paddr, info.sizeBits });

    // Fixed slots well inside the root CNode's empty region (2^13 slots;
    // the region starts below 0x200): the kernel's error messages print
    // slot numbers, and the region's start depends on the kernel.
    var next: caps.Word = 0x1000;
    const slot = struct {
        fn take(n: *caps.Word) caps.Word {
            n.* += 1;
            return n.* - 1;
        }
    }.take;

    // ---- objects ----
    const ep_slot = slot(&next);
    expect("retype endpoint", ut.retype(t.seL4_EndpointObject, 0, root, 0, 0, ep_slot, 1), null);
    ep = .from(ep_slot);
    const ntfn_slot = slot(&next);
    expect("retype notification", ut.retype(t.seL4_NotificationObject, 0, root, 0, 0, ntfn_slot, 1), null);
    ntfn = .from(ntfn_slot);
    const tcb_slot = slot(&next);
    expect("retype tcb", ut.retype(t.seL4_TCBObject, 0, root, 0, 0, tcb_slot, 1), null);
    const tcb: caps.TCB = .from(tcb_slot);
    expect("retype into an occupied slot", ut.retype(t.seL4_EndpointObject, 0, root, 0, 0, ep_slot, 1), error.DeleteFirst);
    expect("retype an unknown type", ut.retype(999, 0, root, 0, 0, slot(&next), 1), error.InvalidArgument);

    // ---- caps ----
    const copy_slot = slot(&next);
    expect("copy the endpoint", root.copy(copy_slot, depth, root, ep_slot, depth, t.seL4_AllRights), null);
    expect("copy an empty slot", root.copy(slot(&next), depth, root, slot(&next), depth, t.seL4_AllRights), error.FailedLookup);
    expect("delete the copy", root.delete(copy_slot, depth), null);
    const badged_slot = slot(&next);
    expect("mint a badged endpoint", root.mint(badged_slot, depth, root, ep_slot, depth, t.seL4_AllRights, 0xbad9e), null);
    badged = .from(badged_slot);

    // ---- a frame mapped through new paging structures ----
    const vaddr: caps.Word = 0x5000_0000_0000;
    const frame_slot = slot(&next);
    expect("retype frame", ut.retype(t.seL4_X86_4K, 0, root, 0, 0, frame_slot, 1), null);
    const frame: caps.X86_Page = .from(frame_slot);
    expect("map the frame without a PDPT", frame.map(vspace.any(), vaddr, t.seL4_ReadWrite, t.seL4_X86_Default_VMAttributes), error.FailedLookup);
    const pdpt: caps.X86_PDPT = .from(slot(&next));
    const pd: caps.X86_PageDirectory = .from(slot(&next));
    const pt: caps.X86_PageTable = .from(slot(&next));
    expect("retype pdpt", ut.retype(t.seL4_X86_PDPTObject, 0, root, 0, 0, pdpt.cptr(), 1), null);
    expect("retype page directory", ut.retype(t.seL4_X86_PageDirectoryObject, 0, root, 0, 0, pd.cptr(), 1), null);
    expect("retype page table", ut.retype(t.seL4_X86_PageTableObject, 0, root, 0, 0, pt.cptr(), 1), null);
    expect("map pdpt", pdpt.map(vspace, vaddr, t.seL4_X86_Default_VMAttributes), null);
    expect("map the frame without a page directory", frame.map(vspace.any(), vaddr, t.seL4_ReadWrite, t.seL4_X86_Default_VMAttributes), error.FailedLookup);
    expect("map page directory", pd.map(vspace.any(), vaddr, t.seL4_X86_Default_VMAttributes), null);
    expect("map page table", pt.map(vspace.any(), vaddr, t.seL4_X86_Default_VMAttributes), null);
    expect("map the frame", frame.map(vspace.any(), vaddr, t.seL4_ReadWrite, t.seL4_X86_Default_VMAttributes), null);
    const word: *volatile u64 = @ptrFromInt(vaddr + 8);
    expectEq("the new frame's word", word.*, 0);
    word.* = 0xfeed;
    expectEq("written and read back", word.*, 0xfeed);
    if (frame.getAddress()) |paddr| {
        const inside = info.paddr <= paddr and paddr < info.paddr + (@as(u64, 1) << cast(u6, info.sizeBits));
        expectEq("frame address inside the untyped", @intFromBool(inside), 1);
    } else |e| expect("frame address", e, null);
    expect("unmap the frame", frame.unmap(), null);
    expect("unmap it again", frame.unmap(), null);

    // ---- a thread ----
    expect("priority above the root's", tcb.setPriority(self_tcb, 256), error.RangeError);
    const err = rt.Thread.start(.{
        .tcb = tcb.cptr(),
        .priority = 100,
        .ipc_buffer = &thread_ipc,
        .ipc_buffer_frame = rt.imageFrameCap(bi, @intFromPtr(&thread_ipc)),
        .stack = &thread_stack,
        .tls = &thread_tls,
        .entry = &threadMain,
        .name = "caps-thread",
    });
    expect("start the thread", caps.check(err), null);
    expect("set its priority", tcb.setPriority(self_tcb, 120), null);

    // Call it through the badged copy with 6 words (2 through the IPC
    // buffer).
    for (0..6) |i| caps.setMR(i, 0x10 + i);
    const answer = badged.call(caps.message(0x77, 6, 0));
    expectEq("reply label", answer.get_label(), 0x51);
    expectEq("badge it saw", caps.getMR(0), 0xbad9e);
    expectEq("sum it saw", caps.getMR(1), 0x10 + 0x11 + 0x12 + 0x13 + 0x14 + 0x15);
    expectEq("signal", ntfn.wait(), 0);
    expect("suspend it", tcb.@"suspend"(), null);

    print("ZEL4-CAPS-END failures={d}\n", .{failures});
    if (failures == 0) print("ZEL4-CAPS-OK\n", .{});
}

// SPDX-License-Identifier: BSD-2-Clause
//
// Section 3: endpoints, notifications, cap transfer, reply caps and fault
// delivery. Uses the workers made in section 2.

const std = @import("std");
const sel4 = @import("sel4.zig");
const c = @import("common.zig");
const w = @import("workers.zig");
const Word = sel4.Word;
const Msg = sel4.Msg;
const print = c.print;
const expect = c.expect;
const root = c.root;
const depth = c.depth;
const slot = c.slot;

const self = sel4.CapInitThreadTCB;

fn showMsg(name: []const u8, m: Msg) void {
    print("{s}: badge={x} label={x} len={d} extraCaps={d} unwrapped={b}", .{ name, m.badge, m.info.label, m.info.length, m.info.extraCaps, m.info.capsUnwrapped });
    for (0..@min(m.info.length, sel4.MsgMaxLength)) |i| c.printMR(m, i);
    print("\n", .{});
}

/// Show a fault message, then restart worker i at its entry point and
/// reply to the fault so it runs again (waiting for its next command).
fn faultAndRestart(name: []const u8, i: Word) void {
    showMsg(name, sel4.recv(w.faultEp()));
    const regs = w.startRegs(i);
    expect("restart", w.writeRegisters(w.tcbSlot(i), false, &regs), sel4.NoError);
    sel4.reply(0, &.{}, &.{});
}

fn setReceiveSlot(index: Word) void {
    const buf = sel4.ipcBuffer();
    buf.receiveCNode = root;
    buf.receiveIndex = index;
    buf.receiveDepth = depth;
}

pub fn run() void {
    print("== ipc\n", .{});

    const ep = slot(200);
    const ep_badged = slot(201);
    const ntfn = slot(202);
    const ntfn_a = slot(203);
    const ntfn_b = slot(204);
    const recv_slot = slot(205);
    const reply_slot = slot(206);
    const ep2 = slot(207);
    c.check("retype ep", c.retypeAt(sel4.EndpointObject, 0, ep));
    c.check("retype ntfn", c.retypeAt(sel4.NotificationObject, 0, ntfn));
    c.check("retype ep2", c.retypeAt(sel4.EndpointObject, 0, ep2));
    c.check("mint badged ep", sel4.cnodeMint(root, ep_badged, depth, root, ep, depth, sel4.AllRights, 0xb0));
    c.check("mint ntfn a", sel4.cnodeMint(root, ntfn_a, depth, root, ntfn, depth, sel4.AllRights, 0x1));
    c.check("mint ntfn b", sel4.cnodeMint(root, ntfn_b, depth, root, ntfn, depth, sel4.AllRights, 0x4));

    // Long messages: MRs past the first four go through the IPC buffers.
    var long: [sel4.MsgMaxLength]Word = undefined;
    for (&long, 0..) |*v, i| v.* = 0x1000 + i;
    showMsg("echo 10", w.run(0, .echo, long[0..10]));
    showMsg("echo 120", w.run(0, .echo, long[0..120]));

    // Send and receive between threads, badged and not.
    w.start(0, .send, &.{ ep_badged, 0x77, 1, 2, 3, 4, 5, 6 });
    showMsg("recv badged send", sel4.recv(ep));
    showMsg("worker0 send report", w.report());
    w.start(0, .send, &.{ ep, 0x78, 9 });
    showMsg("recv unbadged send", sel4.recv(ep));
    _ = w.report();
    // Call and reply, and reply to nobody.
    w.start(0, .call, &.{ ep_badged, 0x79, 0xa, 0xb });
    showMsg("recv call", sel4.recv(ep));
    sel4.reply(0x80, &.{ 0xc, 0xd, 0xe, 0xf, 0x10 }, &.{});
    showMsg("worker0 call result", w.report());
    sel4.reply(0x81, &.{}, &.{});
    print("reply with no caller: returned\n", .{});
    // ReplyRecv: answer one call and wait for the next.
    w.start(0, .call, &.{ ep, 1 });
    showMsg("recv first call", sel4.recv(ep));
    w.start(1, .call, &.{ ep_badged, 2 });
    showMsg("replyrecv", sel4.replyRecv(ep, 0x90, &.{0x91}, &.{}));
    // Worker 0, just answered, must be queued with its report before worker 1
    // is: otherwise both are runnable and the timer decides the order.
    w.settle();
    sel4.reply(0x92, &.{0x93}, &.{});
    showMsg("worker report", w.report());
    showMsg("worker report", w.report());
    // Non-blocking operations with nobody on the other side.
    sel4.nbSend(ep, 1, &.{2}, &.{});
    print("nbsend with no receiver: returned\n", .{});
    showMsg("nbrecv with no sender", sel4.nbRecv(ep));
    // Two senders queue in order. The first must be queued before the second
    // starts, or the timer can decide the order.
    w.start(0, .send, &.{ ep, 0xa0 });
    w.settle();
    w.start(1, .send, &.{ ep_badged, 0xa1 });
    expect("root lowers itself", w.setPriority(self, self, 50), sel4.NoError);
    expect("root raises itself", w.setPriority(self, self, 255), sel4.NoError);
    showMsg("first sender", sel4.recv(ep));
    showMsg("second sender", sel4.recv(ep));
    _ = w.report();
    _ = w.report();

    // Cap transfer. With grant, the cap arrives in the receive slot; a
    // badged cap to the endpoint it is sent on arrives unwrapped (only its
    // badge is delivered).
    setReceiveSlot(recv_slot);
    w.start(0, .send_cap, &.{ ep, ntfn_a });
    showMsg("recv cap", sel4.recv(ep));
    print("received cap type: {d}\n", .{sel4.capIdentify(recv_slot)});
    _ = w.report();
    w.start(0, .send_cap, &.{ ep, ep_badged });
    const unwrapped = sel4.recv(ep);
    showMsg("recv unwrapped", unwrapped);
    print("unwrapped badge: {x}\n", .{unwrapped.caps[0]});
    _ = w.report();
    // Receive slot occupied: the cap is not transferred.
    w.start(0, .send_cap, &.{ ep, ntfn_b });
    showMsg("recv into full slot", sel4.recv(ep));
    _ = w.report();
    expect("delete received", sel4.cnodeDelete(root, recv_slot, depth), sel4.NoError);
    // Without grant rights on the send cap, no cap is transferred.
    const ep_nogrant = slot(208);
    c.check("mint ep without grant", sel4.cnodeMint(root, ep_nogrant, depth, root, ep, depth, 0x3, 0));
    w.start(0, .send_cap, &.{ ep_nogrant, ntfn_a });
    showMsg("recv cap without grant", sel4.recv(ep));
    print("receive slot type: {d}\n", .{sel4.capIdentify(recv_slot)});
    _ = w.report();
    // A send cap without write right cannot be used.
    const ep_ro = slot(209);
    c.check("mint ep read-only", sel4.cnodeMint(root, ep_ro, depth, root, ep, depth, 0x2, 0));
    showMsg("send on read-only cap", w.run(0, .nbsend, &.{ ep_ro, 1 }));
    setReceiveSlot(0);

    // Save the caller's reply cap and answer through it later.
    w.start(0, .call, &.{ ep, 0x55 });
    showMsg("recv call to save", sel4.recv(ep));
    expect("save caller", sel4.cnodeSaveCaller(root, reply_slot, depth), sel4.NoError);
    print("saved reply cap type: {d}\n", .{sel4.capIdentify(reply_slot)});
    sel4.send(reply_slot, 0x56, &.{0x57}, &.{});
    showMsg("answered through saved reply", w.report());
    print("reply slot after use: {d}\n", .{sel4.capIdentify(reply_slot)});

    // Notifications: badges accumulate until received.
    sel4.signal(ntfn_a);
    sel4.signal(ntfn_b);
    print("poll: {x}\n", .{sel4.poll(ntfn)});
    print("poll empty: {x}\n", .{sel4.poll(ntfn)});
    w.start(0, .signal, &.{ntfn_b});
    print("wait: {x}\n", .{sel4.wait(ntfn)});
    _ = w.report();
    w.start(0, .wait, &.{ntfn});
    sel4.signal(ntfn_a);
    showMsg("worker waited", w.report());
    // A bound notification wakes its thread from an endpoint receive.
    expect("bind ntfn to root", sel4.invoke(self, .TCBBindNotification, &.{}, &.{ntfn}), sel4.NoError);
    expect("bind again", sel4.invoke(self, .TCBBindNotification, &.{}, &.{ntfn}), sel4.IllegalOperation);
    expect("bind to another", sel4.invoke(w.tcbSlot(1), .TCBBindNotification, &.{}, &.{ntfn}), sel4.IllegalOperation);
    w.start(0, .signal, &.{ntfn_b});
    showMsg("recv woken by bound ntfn", sel4.recv(ep));
    _ = w.report();
    sel4.signal(ntfn_a);
    showMsg("recv with pending signal", sel4.recv(ep));
    w.start(0, .send, &.{ ep, 0x66 });
    showMsg("recv message while bound", sel4.recv(ep));
    _ = w.report();
    expect("unbind", sel4.invoke(self, .TCBUnbindNotification, &.{}, &.{}), sel4.NoError);

    // Cancelling badged sends removes the blocked senders with that badge.
    w.start(0, .send, &.{ ep_badged, 0xc0 });
    w.start(1, .send, &.{ ep, 0xc1 });
    expect("root lowers itself", w.setPriority(self, self, 50), sel4.NoError);
    expect("root raises itself", w.setPriority(self, self, 255), sel4.NoError);
    sel4.dumpScheduler();
    expect("cancel badged sends", sel4.cnodeCancelBadgedSends(root, ep_badged, depth), sel4.NoError);
    sel4.dumpScheduler();
    showMsg("remaining sender", sel4.recv(ep));
    _ = w.report();
    // worker0 was restarted: its send is retried and blocks again.
    showMsg("restarted sender", sel4.recv(ep));
    _ = w.report();

    // Deleting an endpoint with a waiting receiver restarts it; its receive
    // then fails to look up the cap and it faults.
    expect("copy ep2", sel4.cnodeCopy(root, slot(210), depth, root, ep2, depth, sel4.AllRights), sel4.NoError);
    w.start(0, .recv, &.{slot(210)});
    expect("root lowers itself", w.setPriority(self, self, 50), sel4.NoError);
    expect("root raises itself", w.setPriority(self, self, 255), sel4.NoError);
    expect("revoke ep2", sel4.cnodeRevoke(root, ep2, depth), sel4.NoError);
    expect("delete ep2", sel4.cnodeDelete(root, ep2, depth), sel4.NoError);
    faultAndRestart("receive on deleted ep", 0);

    // Faults, each delivered to the worker's fault endpoint.
    w.start(0, .ud2, &.{});
    faultAndRestart("user exception", 0);
    w.start(0, .read, &.{0x10});
    faultAndRestart("vm fault read", 0);
    w.start(0, .write, &.{ 0x3ff000, 1 });
    faultAndRestart("vm fault write", 0);
    w.start(0, .read, &.{0xffffff8000000000});
    faultAndRestart("vm fault kernel address", 0);
    w.start(0, .syscall, &.{ 100, 1, 2, 3, 4, 5, 6 });
    const us = sel4.recv(w.faultEp());
    showMsg("unknown syscall", us);
    // The reply sets the registers from the message (in the fault's order:
    // rax, rbx, rcx, rdx, rsi, rdi, ...) and the syscall runs again: make it
    // a seL4_Yield, which leaves rsi and rdi alone.
    var us_regs = us.mr;
    us_regs[3] = @bitCast(@as(i64, -7));
    us_regs[4] = 0x105;
    us_regs[5] = 0x106;
    sel4.reply(0, us_regs[0..us.info.length], &.{});
    showMsg("after unknown syscall", w.report());
    // An empty slot is an error reply; a failed lookup (guard mismatch) is
    // a cap fault.
    showMsg("call empty slot", w.run(0, .call, &.{ slot(0xff0), 0 }));
    w.start(0, .call, &.{ 1 << 40, 0 });
    faultAndRestart("cap fault", 0);
    w.start(0, .call, &.{ sel4.CapInitThreadTCB, 0 });
    showMsg("call with no rights", w.report());
    // Replying to a user exception with a label != 0 leaves the thread
    // inactive.
    w.start(0, .ud2, &.{});
    showMsg("ud2 again", sel4.recv(w.faultEp()));
    sel4.reply(1, &.{}, &.{});
    sel4.dumpScheduler();
    const regs0 = w.startRegs(0);
    expect("restart inactive worker0", w.writeRegisters(w.tcbSlot(0), true, &regs0), sel4.NoError);
    showMsg("worker0 back", w.run(0, .hello, &.{}));

    // A fault with no handler: worker1's fault endpoint slot is emptied, so
    // the kernel reports a double fault and the thread stops.
    expect("delete worker1 fault ep", sel4.cnodeDelete(root, w.faultSlot(1), depth), sel4.NoError);
    w.start(1, .ud2, &.{});
    expect("root lowers itself", w.setPriority(self, self, 50), sel4.NoError);
    expect("root raises itself", w.setPriority(self, self, 255), sel4.NoError);
    sel4.dumpScheduler();
}

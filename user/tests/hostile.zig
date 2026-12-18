// SPDX-License-Identifier: BSD-2-Clause
//
// Section 6: arguments no well-behaved client sends, and traps. These look
// for kernel paths where C wraps or truncates a user value and a Zig port
// could panic instead: out-of-range syscall numbers, oversized message
// info, register counts, port numbers, a thread without an IPC buffer, and
// CPU exceptions with and without error codes.

const std = @import("std");
const sel4 = @import("sel4.zig");
const c = @import("common.zig");
const w = @import("workers.zig");
const api = @import("api");
const Word = sel4.Word;
const Msg = sel4.Msg;
const print = c.print;
const expect = c.expect;
const root = c.root;
const depth = c.depth;
const slot = c.slot;

fn showMsg(name: []const u8, m: Msg) void {
    print("{s}: badge={x} label={x} len={d} extraCaps={d}", .{ name, m.badge, m.info.label, m.info.length, m.info.extraCaps });
    for (0..@min(m.info.length, 24)) |i| c.printMR(m, i);
    print("\n", .{});
}

/// Have worker i run a command; show its fault (and restart it) or its
/// report.
fn tryCmd(name: []const u8, i: Word, cmd: w.Cmd, mrs: []const Word) void {
    w.start(i, cmd, mrs);
    w.settle();
    const f = sel4.nbRecv(w.faultEp());
    // A fault carries the worker's fault badge; a failed non-blocking
    // receive has badge 0 (and no defined message info).
    if (f.badge != 0) {
        // In a user exception fault (label 3: ip, sp, flags, number, code),
        // the flags' RF bit (16) depends on timing for a trap such as int3:
        // it is set when the worker last entered the kernel by an interrupt
        // and resumed straight into the trap. It is not shown.
        var shown = f;
        if (shown.info.label == 3 and shown.info.length == 5) shown.mr[2] &= ~@as(Word, 1 << 16);
        showMsg(name, shown);
        const regs = w.startRegs(i);
        expect("restart", w.writeRegisters(w.tcbSlot(i), false, &regs), sel4.NoError);
        sel4.reply(0, &.{}, &.{});
        w.settle();
    } else {
        showMsg(name, w.report());
    }
}

/// One past the configuration's last system call number: -15 on one core,
/// -17 in the SMP configuration (SysDebugSendIPI, SysDebugGetThreadAffinity).
const first_unused_syscall: i64 = blk: {
    var last: i64 = 0;
    for (std.enums.values(api.syscall_t)) |v| last = @min(last, @intFromEnum(v));
    break :blk last - 1;
};

fn neg(v: i64) Word {
    return @bitCast(v);
}

pub fn run() void {
    print("== hostile arguments and traps\n", .{});

    // CPU exceptions in a worker, each a user exception fault.
    tryCmd("hlt", 0, .hlt, &.{});
    tryCmd("int3", 0, .int3, &.{});
    tryCmd("int 0x80", 0, .int80, &.{});
    tryCmd("divide by zero", 0, .div0, &.{});

    // Syscall numbers outside the defined range.
    tryCmd(std.fmt.comptimePrint("syscall {d}", .{first_unused_syscall}), 0, .syscall, &.{ neg(first_unused_syscall), 1, 2 });
    tryCmd("syscall 1", 0, .syscall, &.{ 1, 1, 2 });
    tryCmd("syscall 1<<63", 0, .syscall, &.{ 1 << 63, 1, 2 });
    tryCmd("syscall -1<<31", 0, .syscall, &.{ neg(-1 << 31), 1, 2 });

    // Message info with every field at its maximum.
    {
        const buf = sel4.ipcBuffer();
        buf.caps_or_badges = .{ root, root, root };
        var r: sel4.Regs = .{ .rdi = root };
        r.rsi = @bitCast(sel4.MessageInfo{ .label = @backingInt(sel4.Label.CNodeCopy), .length = 127, .extraCaps = 3, .capsUnwrapped = 7 });
        r.mr = .{ slot(500), depth, sel4.CapInitThreadTCB, depth };
        for (4..120) |k| buf.msg[k] = sel4.AllRights;
        sel4.sys(.SysCall, &r);
        print("call with length 127, 3 caps, all unwrapped bits:\n", .{});
        const info: sel4.MessageInfo = @bitCast(r.rsi);
        print("  reply label={d} len={d} extraCaps={d}\n", .{ info.label, info.length, info.extraCaps });
        print("  slot type: {d}\n", .{sel4.capIdentify(slot(500))});
        _ = sel4.cnodeDelete(root, slot(500), depth);
        r = .{ .rdi = root };
        r.rsi = @bitCast(sel4.MessageInfo{ .label = (1 << 52) - 1 });
        sel4.sys(.SysCall, &r);
        const info2: sel4.MessageInfo = @bitCast(r.rsi);
        print("call with label 2^52-1: label={d} len={d}\n", .{ info2.label, info2.length });
    }

    // Register counts.
    const t = slot(501);
    c.check("retype tcb", c.retypeAt(sel4.TCBObject, 0, t));
    var regs: [20]Word = @splat(0);
    c.show("writeregs count 21", sel4.invoke(t, .TCBWriteRegisters, &(.{ 0, 21 } ++ regs), &.{}));
    c.show("writeregs count 2^63", sel4.invoke(t, .TCBWriteRegisters, &(.{ 0, 1 << 63 } ++ regs), &.{}));
    regs[0] = 0x401000;
    c.show("writeregs count 1000, 4 regs", sel4.invoke(t, .TCBWriteRegisters, &.{ 0, 1000, 1, 2 }, &.{}));
    c.show("writeregs flags all set", sel4.invoke(t, .TCBWriteRegisters, &(.{ ~@as(Word, 0), 2 } ++ regs), &.{}));
    c.show("readregs count 2^63", w.readRegisters(t, false, 1 << 63));
    c.show("readregs flags all set", sel4.invoke(t, .TCBReadRegisters, &.{ ~@as(Word, 0), 3 }, &.{}));
    c.show("copyregs flags all set", sel4.invoke(t, .TCBCopyRegisters, &.{~@as(Word, 0)}, &.{w.tcbSlot(0)}));
    c.show("setprio 2^64-1", w.setPriority(t, sel4.CapInitThreadTCB, ~@as(Word, 0)));
    c.show("setflags all bits", sel4.invoke(t, .TCBSetFlags, &.{ ~@as(Word, 0), ~@as(Word, 0) }, &.{}));
    c.show("settlsbase non-canonical", sel4.invoke(t, .TCBSetTLSBase, &.{0x8000000000000000}, &.{}));
    expect("delete tcb", sel4.cnodeDelete(root, t, depth), sel4.NoError);

    // Port numbers and data wider than the instructions take.
    const ports = slot(502);
    const top_ports = slot(503);
    c.show("issue ports above 0xffff", sel4.invoke(sel4.CapIOPortControl, .X86IOPortControlIssue, &.{ 0x10070, 0x10071, ports, depth }, &.{root}));
    print("  cap type: {d}\n", .{sel4.capIdentify(ports)});
    c.show("out8 port 0x10070 data 0x15a", sel4.invoke(ports, .X86IOPortOut8, &.{ 0x10070, 0x15a }, &.{}));
    _ = sel4.cnodeDelete(root, ports, depth);
    c.show("issue top ports", sel4.invoke(sel4.CapIOPortControl, .X86IOPortControlIssue, &.{ 0xfff0, 0xffff, top_ports, depth }, &.{root}));
    c.show("in32 at 0xfffe", sel4.invoke(top_ports, .X86IOPortIn32, &.{0xfffe}, &.{}));
    c.show("in16 at 0xffff", sel4.invoke(top_ports, .X86IOPortIn16, &.{0xffff}, &.{}));
    c.show("out32 at 0xfffd", sel4.invoke(top_ports, .X86IOPortOut32, &.{ 0xfffd, 0 }, &.{}));
    _ = sel4.cnodeDelete(root, top_ports, depth);

    // A thread with no IPC buffer: only the register MRs reach it and
    // leave it, and it can send no caps.
    w.create(2, "worker2");
    expect("drop worker2 ipc buffer", sel4.invoke(w.tcbSlot(2), .TCBSetIPCBuffer, &.{0}, &.{0}), sel4.NoError);
    w.settle();
    var long: [10]Word = undefined;
    for (&long, 0..) |*v, k| v.* = 0x2000 + k;
    showMsg("echo 10 to bufferless", w.run(2, .echo, &long));
    const ep = slot(200); // from the ipc section
    const ntfn_a = slot(203);
    sel4.ipcBuffer().receiveCNode = root;
    sel4.ipcBuffer().receiveIndex = slot(504);
    sel4.ipcBuffer().receiveDepth = depth;
    w.start(2, .send_cap, &.{ ep, ntfn_a });
    showMsg("cap from bufferless", sel4.recv(ep));
    print("  receive slot type: {d}\n", .{sel4.capIdentify(slot(504))});
    _ = w.report();
    sel4.ipcBuffer().receiveIndex = 0;
    tryCmd("bufferless call to empty slot", 2, .call, &.{ slot(0xff1), 0 });
    tryCmd("bufferless ud2", 2, .ud2, &.{});
}

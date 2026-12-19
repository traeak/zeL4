// SPDX-License-Identifier: BSD-2-Clause
//
// Section 2: TCB invocations, thread switching, priorities, yield, FPU
// state across switches.

const std = @import("std");
const sel4 = @import("sel4.zig");
const c = @import("common.zig");
const w = @import("workers.zig");
const Word = sel4.Word;
const Msg = sel4.Msg;
const print = c.print;
const expect = c.expect;
const expectEq = c.expectEq;
const root = c.root;
const depth = c.depth;
const slot = c.slot;

const self = sel4.CapInitThreadTCB;

/// Set by worker0 in the yield test.
var yield_flag: u8 = 0;

fn showReport(name: []const u8, m: Msg) void {
    print("{s}: badge={x} label={d} len={d}", .{ name, m.badge, m.info.label, m.info.length });
    for (m.mr[0..@min(m.info.length, 8)]) |v| print(" {x}", .{v});
    print("\n", .{});
}

/// ReadRegisters of a thread that has run: rsp, rcx and r11 depend on
/// whether its last kernel entry was its syscall or a timer interrupt (the
/// two save them differently), which is timing, so they are not shown.
fn showRanRegs(name: []const u8, m: Msg) void {
    print("{s}: label={d} len={d}", .{ name, m.info.label, m.info.length });
    for (m.mr[0..@min(m.info.length, 20)], 0..) |v, i| {
        if (i == 1 or i == 5 or i == 13) print(" -", .{}) else print(" {x}", .{v});
    }
    print("\n", .{});
}

fn setYmm7(v: Word) void {
    asm volatile ("vpbroadcastq %[v], %%ymm7"
        :
        : [v] "x" (v),
        : .{ .xmm7 = true });
}

fn getYmm7() [4]Word {
    var lanes: [4]Word align(32) = undefined;
    asm volatile ("vmovdqa %%ymm7, (%[p])"
        :
        : [p] "r" (&lanes),
        : .{ .memory = true });
    return lanes;
}

pub fn run() void {
    print("== threads\n", .{});
    w.createShared();

    // A TCB to try invocations on before it is configured.
    const t = slot(150);
    c.check("retype tcb", c.retypeAt(sel4.TCBObject, 0, t));
    sel4.nameThread(t, "scratch");

    // Decode errors.
    expect("tcb bad label", sel4.invoke(t, .CNodeCopy, &.{}, &.{}), sel4.IllegalOperation);
    expect("setprio truncated", sel4.invoke(t, .TCBSetPriority, &.{}, &.{self}), sel4.TruncatedMessage);
    expect("setprio no authority", sel4.invoke(t, .TCBSetPriority, &.{10}, &.{}), sel4.TruncatedMessage);
    expect("setprio authority not tcb", w.setPriority(t, root, 10), sel4.InvalidCapability);
    expect("setprio 256", w.setPriority(t, self, 256), sel4.RangeError);
    expect("setprio huge", w.setPriority(t, self, 1 << 63), sel4.RangeError);
    expect("setprio 10", w.setPriority(t, self, 10), sel4.NoError);
    expect("setmcp 300", sel4.invoke(t, .TCBSetMCPriority, &.{300}, &.{self}), sel4.RangeError);
    expect("setmcp 50", sel4.invoke(t, .TCBSetMCPriority, &.{50}, &.{self}), sel4.NoError);
    expect("setprio with low-mcp authority", w.setPriority(self, t, 60), sel4.RangeError);
    expect("setschedparams", sel4.invoke(t, .TCBSetSchedParams, &.{ 40, 30 }, &.{self}), sel4.NoError);
    expect("setschedparams prio over mcp", sel4.invoke(t, .TCBSetSchedParams, &.{ 255, 256 }, &.{self}), sel4.RangeError);
    expect("configure truncated", sel4.invoke(t, .TCBConfigure, &.{ 0, 0, 0, 0 }, &.{ root, sel4.CapInitThreadVSpace }), sel4.TruncatedMessage);
    expect("configure cspace not cnode", sel4.invoke(t, .TCBConfigure, &.{ 0, 0, 0, 0 }, &.{ self, sel4.CapInitThreadVSpace, 0 }), sel4.IllegalOperation);
    expect("configure vspace not vtable", sel4.invoke(t, .TCBConfigure, &.{ 0, 0, 0, 0 }, &.{ root, self, 0 }), sel4.IllegalOperation);
    expect("configure misaligned buffer", w.configure(t, 0, w.ipcBufferAddr(3) + 8, w.frameCap(w.ipcBufferAddr(3))), sel4.AlignmentError);
    expect("configure buffer not frame", w.configure(t, 0, w.ipcBufferAddr(3), self), sel4.IllegalOperation);
    expect("configure no buffer", w.configure(t, 0, 0, 0), sel4.NoError);
    expect("configure with buffer", w.configure(t, 0, w.ipcBufferAddr(3), w.frameCap(w.ipcBufferAddr(3))), sel4.NoError);
    expect("setipcbuffer misaligned", sel4.invoke(t, .TCBSetIPCBuffer, &.{w.ipcBufferAddr(3) + 512}, &.{w.frameCap(w.ipcBufferAddr(3))}), sel4.AlignmentError);
    expect("setipcbuffer none", sel4.invoke(t, .TCBSetIPCBuffer, &.{0}, &.{0}), sel4.NoError);
    expect("setspace", sel4.invoke(t, .TCBSetSpace, &.{ 0, 0, 0 }, &.{ root, sel4.CapInitThreadVSpace }), sel4.NoError);
    expect("setspace guard too big", sel4.invoke(t, .TCBSetSpace, &.{ 0, 0x7f << 6 | 0x3f, 0 }, &.{ root, sel4.CapInitThreadVSpace }), sel4.IllegalOperation);
    expect("readregs count 0", w.readRegisters(t, false, 0), sel4.RangeError);
    expect("readregs count 21", w.readRegisters(t, false, 21), sel4.RangeError);
    c.show("readregs inactive", w.readRegisters(t, false, 20));
    expect("readregs self", w.readRegisters(self, false, 20), sel4.IllegalOperation);
    expect("writeregs truncated", sel4.invoke(t, .TCBWriteRegisters, &.{ 0, 20, 1, 2 }, &.{}), sel4.TruncatedMessage);
    expect("writeregs self", w.writeRegisters(self, false, &.{ 0, 0 }), sel4.IllegalOperation);
    // Non-canonical and odd values are sanitised, not rejected.
    expect("writeregs odd values", w.writeRegisters(t, false, &.{ 0xffff800000000000, 0x1234, 0xffffffffffffffff, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 0xffff800000000000, 0x8000000000000000 }), sel4.NoError);
    c.show("readregs after write", w.readRegisters(t, false, 20));
    expect("copyregs source not tcb", sel4.invoke(t, .TCBCopyRegisters, &.{0}, &.{root}), sel4.InvalidCapability);
    expect("copyregs from self", sel4.invoke(t, .TCBCopyRegisters, &.{0b1100}, &.{self}), sel4.NoError);
    expect("settlsbase", sel4.invoke(t, .TCBSetTLSBase, &.{0x1234000}, &.{}), sel4.NoError);
    expect("settlsbase truncated", sel4.invoke(t, .TCBSetTLSBase, &.{}, &.{}), sel4.TruncatedMessage);
    c.show("setflags set fpu disabled", sel4.invoke(t, .TCBSetFlags, &.{ 0, 1 }, &.{}));
    c.show("setflags clear all", sel4.invoke(t, .TCBSetFlags, &.{ ~@as(Word, 0), 0 }, &.{}));
    c.show("setflags unknown bits", sel4.invoke(t, .TCBSetFlags, &.{ 0, 0xff00 }, &.{}));
    expect("bind non-notification", sel4.invoke(t, .TCBBindNotification, &.{}, &.{root}), sel4.IllegalOperation);
    expect("unbind unbound", sel4.invoke(t, .TCBUnbindNotification, &.{}, &.{}), sel4.IllegalOperation);
    expect("suspend inactive", sel4.invoke(t, .TCBSuspend, &.{}, &.{}), sel4.NoError);
    expect("delete scratch tcb", sel4.cnodeDelete(root, t, depth), sel4.NoError);

    // Two workers, below the root task's priority.
    w.create(0, "worker0");
    w.create(1, "worker1");
    sel4.dumpScheduler();

    showReport("worker0 hello", w.run(0, .hello, &.{}));
    showReport("worker1 echo", w.run(1, .echo, &.{ 1, 2, 3, 4, 5, 6, 7 }));

    // Registers of a worker blocked in seL4_Recv.
    showRanRegs("worker0 registers", w.readRegisters(w.tcbSlot(0), false, 20));

    // The GS base belongs to each thread across kernel entries and switches
    // (under SMP the kernel keeps its own GS base and swaps: swapgs), and
    // ReadRegisters sees the value the thread set.
    showReport("worker0 gs set", w.run(0, .gs, &.{0x5a5a5000}));
    showReport("worker1 gs set", w.run(1, .gs, &.{0x6b6b6000}));
    showRanRegs("worker0 registers after gs", w.readRegisters(w.tcbSlot(0), false, 20));
    showReport("worker0 gs get", w.run(0, .gs, &.{0}));
    showReport("worker1 gs get", w.run(1, .gs, &.{0}));

    // FPU state belongs to each thread across switches.
    setYmm7(0xaaaa);
    showReport("worker0 fpu set", w.run(0, .fpu_set, &.{0x1111}));
    showReport("worker1 fpu set", w.run(1, .fpu_set, &.{0x2222}));
    showReport("worker0 fpu get", w.run(0, .fpu_get, &.{}));
    expectEq("root ymm7 lane 0", getYmm7()[0], 0xaaaa);
    showReport("worker1 fpu get", w.run(1, .fpu_get, &.{}));
    // All 256 bits, across a switch to a thread using the same register:
    // the root task and worker0 at the same priority yield to each other.
    expect("raise worker0 for fpu", w.setPriority(w.tcbSlot(0), self, 255), sel4.NoError);
    w.start(0, .fpu_yield, &.{0x5555});
    const lanes = sel4.yieldKeepingYmm7(0x7777);
    print("root ymm7 after yield: {x} {x} {x} {x}\n", .{ lanes[0], lanes[1], lanes[2], lanes[3] });
    for (lanes) |l| if (l != 0x7777) {
        print("  FAIL: root ymm7 changed\n", .{});
        c.failures += 1;
    };
    showReport("worker0 ymm7 after yield", w.report());
    expect("lower worker0 after fpu", w.setPriority(w.tcbSlot(0), self, w.prio), sel4.NoError);

    // A worker with its FPU disabled faults on its first FPU instruction.
    c.show("worker1 disable fpu", sel4.invoke(w.tcbSlot(1), .TCBSetFlags, &.{ 0, 1 }, &.{}));
    w.start(1, .fpu_get, &.{});
    const fault = sel4.recv(w.faultEp());
    showReport("fpu-disabled fault", fault);
    // Restart the worker at its entry point and resume it.
    const regs = w.startRegs(1);
    expect("restart worker1", w.writeRegisters(w.tcbSlot(1), false, &regs), sel4.NoError);
    c.show("worker1 enable fpu", sel4.invoke(w.tcbSlot(1), .TCBSetFlags, &.{ 1, 0 }, &.{}));
    sel4.reply(0, &.{}, &.{});
    showReport("worker1 fpu get after restart", w.run(1, .fpu_get, &.{}));

    // Suspend and resume a waiting worker; it waits again.
    expect("suspend worker1", sel4.invoke(w.tcbSlot(1), .TCBSuspend, &.{}, &.{}), sel4.NoError);
    sel4.dumpScheduler();
    expect("resume worker1", sel4.invoke(w.tcbSlot(1), .TCBResume, &.{}, &.{}), sel4.NoError);
    expect("resume running", sel4.invoke(self, .TCBResume, &.{}, &.{}), sel4.NoError);
    showReport("worker1 after resume", w.run(1, .hello, &.{}));

    // Equal priority: the root task yields to a worker raised to its level.
    expect("raise worker0", w.setPriority(w.tcbSlot(0), self, 255), sel4.NoError);
    // Only one of two threads at equal priority may print: either one's
    // timeslice can end inside a print, and the other then flushes the
    // shared print buffer again. A slow console (zeL4's framebuffer
    // console, Debug, emulated) made that happen here, so the root task
    // prints before worker0 can run, and worker0 does not print: it sets a
    // flag, which shows whether the yield let it run.
    print("root: before yield\n", .{});
    yield_flag = 0;
    w.start(0, .write, &.{ @intFromPtr(&yield_flag), 1 });
    // One yield is enough unless worker0's timeslice ends first; then it is
    // behind the root task again, which yields again (a limited number of
    // times, so a yield that does nothing shows as 0).
    const flag: *volatile u8 = &yield_flag;
    for (0..100) |_| {
        sel4.yield();
        if (flag.* != 0) break;
    }
    print("root: after yield, worker0 wrote {d}\n", .{flag.*});
    showReport("worker0 report", w.report());
    // A worker above the root task runs as soon as it is resumed.
    expect("root lowers itself", w.setPriority(self, self, 200), sel4.NoError);
    w.start(0, .hello, &.{});
    print("root: worker0 has run\n", .{});
    showReport("worker0 report", w.report());
    expect("lower worker0", w.setPriority(w.tcbSlot(0), self, w.prio), sel4.NoError);
    expect("root raises itself back", w.setPriority(self, self, 255), sel4.NoError);

    // Copy registers from a waiting worker into a new thread, which then
    // runs as a third worker sharing worker1's stack position (worker1 is
    // suspended meanwhile).
    expect("suspend worker1 again", sel4.invoke(w.tcbSlot(1), .TCBSuspend, &.{}, &.{}), sel4.NoError);
    c.check("retype tcb", c.retypeAt(sel4.TCBObject, 0, t));
    expect("configure copy", w.configure(t, w.faultSlot(1), w.ipcBufferAddr(1), w.frameCap(w.ipcBufferAddr(1))), sel4.NoError);
    expect("prio copy", w.setPriority(t, self, w.prio), sel4.NoError);
    sel4.nameThread(t, "copy-of-1");
    expect("copyregs", sel4.invoke(t, .TCBCopyRegisters, &.{0b1111}, &.{w.tcbSlot(1)}), sel4.NoError);
    showRanRegs("copied registers", w.readRegisters(t, false, 20));
    sel4.dumpScheduler();
    showReport("copy runs as worker1", w.run(1, .hello, &.{}));
    expect("delete copy", sel4.cnodeDelete(root, t, depth), sel4.NoError);
    expect("resume worker1 again", sel4.invoke(w.tcbSlot(1), .TCBResume, &.{}, &.{}), sel4.NoError);
    showReport("worker1 back", w.run(1, .hello, &.{}));
}

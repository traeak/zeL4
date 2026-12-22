// SPDX-License-Identifier: BSD-2-Clause
//
// Worker threads for user/tests. A worker shares the root task's CSpace and
// VSpace, runs below the root task's priority, and loops: receive a command
// on its command endpoint, do it, report the result on the report endpoint
// (badged with its number). The root task sends a command and then blocks
// receiving the report, so at most one thread runs at a time and the order
// of everything is fixed by priorities and blocking alone.

const std = @import("std");
const sel4 = @import("sel4.zig");
const libsel4 = @import("sel4");
const cast = libsel4.cast;
const rt = @import("rt");
const c = @import("common.zig");
const Word = sel4.Word;
const Msg = sel4.Msg;
const print = c.print;
const root = c.root;
const depth = c.depth;
const slot = c.slot;

pub const max = 4;
pub const prio = 100;

// Slots (offsets from c.slot_base), above section 1's.
pub fn tcbSlot(i: Word) Word {
    return slot(100 + i);
}
pub fn cmdSlot(i: Word) Word {
    return slot(110 + i);
}
/// Badged copies of the report and fault endpoints, one per worker.
pub fn reportSlot(i: Word) Word {
    return slot(120 + i);
}
pub fn faultSlot(i: Word) Word {
    return slot(130 + i);
}
pub const report_ep = 140;
pub const fault_ep = 141;

pub fn reportEp() Word {
    return slot(report_ep);
}
pub fn faultEp() Word {
    return slot(fault_ep);
}

var stacks: [max][16 * 1024]u8 align(4096) = undefined;
/// Each worker's IPC buffer: 1 KiB each, all in one page.
var ipc: [max]sel4.IPCBuffer align(4096) = undefined;
var tls: [max][4096]u8 align(64) = undefined;

comptime {
    std.debug.assert(@sizeOf(sel4.IPCBuffer) == 1024);
}

const image_base = 0x400000;

/// The cap to the root task image frame holding `vaddr`: the kernel gives
/// the image's frames in address order from the image base.
pub fn frameCap(vaddr: Word) Word {
    return c.bi.userImageFrames.start + (vaddr - image_base) / 4096;
}

pub fn ipcBufferAddr(i: Word) Word {
    return @intFromPtr(&ipc[i]);
}

/// Commands (the message label).
pub const Cmd = enum(Word) {
    /// Print a line, report nothing else.
    hello = 1,
    /// Report the message back unchanged.
    echo,
    /// Execute ud2.
    ud2,
    /// Read the byte at mr0.
    read,
    /// Write mr1 to the byte at mr0.
    write,
    /// Make syscall number mr0, with mr1.. in rdi, rsi.
    syscall,
    /// seL4_Call cap mr0 with label mr1 and MRs mr2...
    call,
    /// seL4_Send cap mr0 with label mr1 and MRs mr2...
    send,
    /// seL4_NBSend, like send.
    nbsend,
    /// seL4_Recv on cap mr0; report badge, label, length and MRs.
    recv,
    /// seL4_Signal cap mr0.
    signal,
    /// seL4_Wait on cap mr0; report the badge.
    wait,
    /// Set ymm7 to mr0 in every lane.
    fpu_set,
    /// Report ymm7's lowest lane (compiled code may clear the upper ones).
    fpu_get,
    /// seL4_Send cap mr0 with the cap mr1 as an extra cap.
    send_cap,
    /// seL4_Call cap mr0 with the cap mr1 as an extra cap.
    call_cap,
    /// seL4_Yield, then report.
    yield,
    /// Set all of ymm7 to mr0, yield, report all four lanes.
    fpu_yield,
    /// Execute a privileged or trapping instruction: hlt (#GP), int3 (#BP),
    /// int $0x80 (a software interrupt), divide by zero (#DE).
    hlt,
    int3,
    int80,
    div0,
    /// Report the GS base, then set it to mr0 (wrgsbase).
    gs,
    _,
};

var report_buf: [sel4.MsgMaxLength]Word = undefined;

fn handle(id: Word, m: Msg) Msg {
    var r: Msg = .{};
    r.info.label = m.info.label;
    switch (@as(Cmd, @fromBackingInt(cast(u64, m.info.label)))) {
        .hello => print("worker {d}: hello\n", .{id}),
        .echo => {
            r = m;
        },
        .ud2 => {
            asm volatile ("ud2");
            r.mr[0] = 0xd2;
            r.info.length = 1;
        },
        .read => {
            const p: *volatile u8 = @ptrFromInt(m.mr[0]);
            r.mr[0] = p.*;
            r.info.length = 1;
        },
        .write => {
            const p: *volatile u8 = @ptrFromInt(m.mr[0]);
            p.* = @truncate(m.mr[1]);
        },
        .syscall => {
            var regs: sel4.Regs = .{ .rdi = m.mr[1], .rsi = m.mr[2], .mr = .{ m.mr[3], m.mr[4], m.mr[5], m.mr[6] } };
            regs.rdx = m.mr[0];
            sel4.rawSys(&regs);
            r.mr[0] = regs.rdi;
            r.mr[1] = regs.rsi;
            r.mr[2] = regs.mr[0];
            r.info.length = 3;
        },
        .call => {
            const n = m.info.length - 2;
            r = sel4.call(m.mr[0], m.mr[1], copyMrs(m, 2, n), &.{});
        },
        .send => sel4.send(m.mr[0], m.mr[1], copyMrs(m, 2, m.info.length - 2), &.{}),
        .nbsend => sel4.nbSend(m.mr[0], m.mr[1], copyMrs(m, 2, m.info.length - 2), &.{}),
        .recv => r = sel4.recv(m.mr[0]),
        .signal => sel4.signal(m.mr[0]),
        .wait => {
            r.mr[0] = sel4.wait(m.mr[0]);
            r.info.length = 1;
        },
        .fpu_set => {
            asm volatile ("vpbroadcastq %[v], %%ymm7"
                :
                : [v] "x" (m.mr[0]),
                : .{ .xmm7 = true });
        },
        .gs => {
            r.mr[0] = asm volatile ("rdgsbase %[b]"
                : [b] "=r" (-> Word),
            );
            asm volatile ("wrgsbase %[b]"
                :
                : [b] "r" (m.mr[0]),
            );
            r.info.length = 1;
        },
        .fpu_get => {
            var lanes: [4]Word align(32) = undefined;
            asm volatile ("vmovdqa %%ymm7, (%[p])"
                :
                : [p] "r" (&lanes),
                : .{ .memory = true });
            r.mr[0] = lanes[0];
            r.info.length = 1;
        },
        .send_cap => sel4.send(m.mr[0], 0, &.{}, &.{m.mr[1]}),
        .call_cap => r = sel4.call(m.mr[0], 0, &.{}, &.{m.mr[1]}),
        .yield => sel4.yield(),
        .hlt => asm volatile ("hlt"),
        .int3 => asm volatile ("int3"),
        .int80 => asm volatile ("int $0x80"),
        .div0 => asm volatile (
            \\xorl %%ecx, %%ecx
            \\movl $1, %%eax
            \\xorl %%edx, %%edx
            \\divl %%ecx
            ::: .{ .rax = true, .rcx = true, .rdx = true }),
        .fpu_yield => {
            const lanes = sel4.yieldKeepingYmm7(m.mr[0]);
            for (lanes, 0..) |l, k| r.mr[k] = l;
            r.info.length = 4;
        },
        _ => {
            r.mr[0] = 0xbad;
            r.info.length = 1;
        },
    }
    return r;
}

/// MRs i..i+n of a message, in a buffer that survives reuse of the IPC
/// buffer.
fn copyMrs(m: Msg, i: usize, n: usize) []const Word {
    for (0..n) |k| report_buf[k] = m.mr[i + k];
    return report_buf[0..n];
}

fn workerMain(id: Word) callconv(.c) noreturn {
    while (true) {
        const m = sel4.recv(cmdSlot(id));
        const r = handle(id, m);
        sel4.send(reportSlot(id), r.info.label, r.mr[0..r.info.length], &.{});
    }
}

export fn zel4_worker_entry() callconv(.naked) noreturn {
    // rdi holds the worker number; rsp the top of its stack.
    asm volatile (
        \\call %[main:P]
        \\ud2
        :
        : [main] "X" (&workerMain),
    );
}

/// The registers a worker starts with (seL4_UserContext order).
pub fn startRegs(i: Word) [20]Word {
    // A fresh TLS block, whose __sel4_ipc_buffer is the worker's buffer.
    const tp = rt.tlsInit(&tls[i]);
    rt.tlsVarIn(tp, *sel4.IPCBuffer, &libsel4.sys.__sel4_ipc_buffer).* = &ipc[i];
    var regs: [20]Word = @splat(0);
    regs[0] = @intFromPtr(&zel4_worker_entry); // rip
    regs[1] = @intFromPtr(&stacks[i]) + stacks[i].len; // rsp
    regs[8] = i; // rdi
    regs[18] = tp; // fs_base
    return regs;
}

// Through libsel4's generated stubs (sel4.zig shows their whole reply).

pub fn writeRegisters(tcb: Word, resume_target: bool, regs: []const Word) Msg {
    return sel4.tcbWriteRegisters(tcb, resume_target, regs);
}

pub fn readRegisters(tcb: Word, suspend_source: bool, count: Word) Msg {
    return sel4.tcbReadRegisters(tcb, suspend_source, count);
}

pub fn configure(tcb: Word, fault: Word, buffer: Word, buffer_frame: Word) Msg {
    return sel4.tcbConfigure(tcb, fault, root, sel4.CapInitThreadVSpace, buffer, buffer_frame);
}

pub fn setPriority(tcb: Word, authority: Word, p: Word) Msg {
    return sel4.tcbSetPriority(tcb, authority, p);
}

/// Make worker i: its TCB, command endpoint and badged report and fault
/// endpoint caps (the shared endpoints must exist), started and waiting
/// for a command.
pub fn create(i: Word, name: []const u8) void {
    c.check("retype worker tcb", c.retypeAt(sel4.TCBObject, 0, tcbSlot(i)));
    c.check("retype worker cmd ep", c.retypeAt(sel4.EndpointObject, 0, cmdSlot(i)));
    c.check("mint report ep", sel4.cnodeMint(root, reportSlot(i), depth, root, reportEp(), depth, sel4.AllRights, 0x10 + i));
    c.check("mint fault ep", sel4.cnodeMint(root, faultSlot(i), depth, root, faultEp(), depth, sel4.AllRights, 0x20 + i));
    c.check("configure worker", configure(tcbSlot(i), faultSlot(i), ipcBufferAddr(i), frameCap(ipcBufferAddr(i))));
    c.check("set worker priority", setPriority(tcbSlot(i), sel4.CapInitThreadTCB, prio));
    sel4.nameThread(tcbSlot(i), name);
    const regs = startRegs(i);
    c.check("start worker", writeRegisters(tcbSlot(i), true, &regs));
}

/// Make the shared report and fault endpoints.
pub fn createShared() void {
    c.check("retype report ep", c.retypeAt(sel4.EndpointObject, 0, reportEp()));
    c.check("retype fault ep", c.retypeAt(sel4.EndpointObject, 0, faultEp()));
}

/// Send worker i a command without waiting for its report.
pub fn start(i: Word, cmd: Cmd, mrs: []const Word) void {
    sel4.send(cmdSlot(i), @backingInt(cmd), mrs, &.{});
}

/// Receive the next report. The badge says which worker sent it.
/// Then let the workers run until they block again, so the reporting
/// worker is back waiting for a command before the root task goes on (what
/// a worker does between reporting and waiting must not depend on what the
/// root task does next, e.g. disabling its FPU).
pub fn report() Msg {
    const m = sel4.recv(reportEp());
    settle();
    return m;
}

/// Let every runnable worker run until it blocks: drop the root task below
/// the workers and back.
pub fn settle() void {
    c.check("root lowers itself", setPriority(sel4.CapInitThreadTCB, sel4.CapInitThreadTCB, 50));
    c.check("root raises itself", setPriority(sel4.CapInitThreadTCB, sel4.CapInitThreadTCB, 255));
}

/// Send worker i a command and wait for its report.
pub fn run(i: Word, cmd: Cmd, mrs: []const Word) Msg {
    start(i, cmd, mrs);
    return report();
}

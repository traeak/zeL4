// SPDX-License-Identifier: BSD-2-Clause
//
// Section 9: the IPC fastpath. A kernel may take a shortcut for seL4_Call
// and seL4_ReplyRecv when the message is short and the other thread waits;
// every result must be as if it had not. Each case below either fits the
// shortcut or misses it by one condition, and shows what each thread got.
//
// Every case has its own threads, which run a list of steps the root task
// gives them and record each system call's result in one log. The root task
// prints the log once they have all blocked. Only priorities and blocking
// decide the order.

const std = @import("std");
const libsel4 = @import("sel4");
const cast = libsel4.cast;
const sel4 = @import("sel4.zig");
const c = @import("common.zig");
const w = @import("workers.zig");
const Word = sel4.Word;
const Msg = sel4.Msg;
const MessageInfo = sel4.MessageInfo;
const print = c.print;
const root = c.root;
const depth = c.depth;

/// Above every other section's slots (iommu.zig uses some from 800).
const first_slot = 1000;
fn slot(i: Word) Word {
    return c.slot(first_slot + i);
}

// ---- slots ----
const ep = slot(0); // all rights, no badge
const ep_badged = slot(1); // all rights, badge 0xb1
const ep_write = slot(2); // write only
const ep_reply = slot(3); // write and grant reply
const ep_grant = slot(4); // write and grant
const ep_read = slot(5); // read only, so receives without grant
const ep2 = slot(6);
const dead = slot(7); // where threads stop
const fault = slot(8);
const ntfn = slot(9);
const ntfn_badged = slot(10); // badge 0x40
const empty = slot(11);
const saved = slot(12);
const received = slot(13);
const bound = slot(14);
const bound_badged = slot(15); // badge 0x80
const ep_no_write = slot(16); // all but write
fn tcb(i: Word) Word {
    return slot(20 + i);
}
fn faultCap(i: Word) Word {
    return slot(30 + i);
}

// ---- system calls ----

/// One system call, with what it must not disturb: fp_sys gives rax, rbp,
/// r12, r13, r14 and every lane of ymm7 the pattern, and reports in `bad`
/// any bit that came back different (also of the syscall number in rdx).
const Regs = extern struct {
    rdx: Word,
    rdi: Word,
    rsi: Word,
    mr: [4]Word,
    pattern: Word,
    bad: Word = 0,
};

extern fn fp_sys(r: *Regs) callconv(.c) void;

comptime {
    asm (
        \\.text
        \\.globl fp_sys
        \\.type fp_sys, @function
        \\fp_sys:
        \\  pushq %rbx
        \\  pushq %rbp
        \\  pushq %r12
        \\  pushq %r13
        \\  pushq %r14
        \\  pushq %r15
        \\  pushq %rdi
        \\  movq 56(%rdi), %rax
        \\  vmovq %rax, %xmm7
        \\  vpbroadcastq %xmm7, %ymm7
        \\  movq %rax, %rbp
        \\  movq %rax, %r12
        \\  movq %rax, %r13
        \\  movq %rax, %r14
        \\  movq 0(%rdi), %rdx
        \\  movq 16(%rdi), %rsi
        \\  movq 24(%rdi), %r10
        \\  movq 32(%rdi), %r8
        \\  movq 40(%rdi), %r9
        \\  movq 48(%rdi), %r15
        \\  movq 8(%rdi), %rdi
        \\  movq %rsp, %rbx
        \\  syscall
        \\  movq %rbx, %rsp
        \\  movq %rdi, %r11
        \\  popq %rdi
        \\  movq %r11, 8(%rdi)
        \\  movq %rsi, 16(%rdi)
        \\  movq %r10, 24(%rdi)
        \\  movq %r8, 32(%rdi)
        \\  movq %r9, 40(%rdi)
        \\  movq %r15, 48(%rdi)
        \\  movq 56(%rdi), %rcx
        \\  xorq 0(%rdi), %rdx
        \\  xorq %rcx, %rax
        \\  orq %rax, %rdx
        \\  xorq %rcx, %rbp
        \\  orq %rbp, %rdx
        \\  xorq %rcx, %r12
        \\  orq %r12, %rdx
        \\  xorq %rcx, %r13
        \\  orq %r13, %rdx
        \\  xorq %rcx, %r14
        \\  orq %r14, %rdx
        \\  vmovq %xmm7, %rax
        \\  xorq %rcx, %rax
        \\  orq %rax, %rdx
        \\  vextracti128 $1, %ymm7, %xmm7
        \\  vpextrq $1, %xmm7, %rax
        \\  xorq %rcx, %rax
        \\  orq %rax, %rdx
        \\  movq %rdx, 64(%rdi)
        \\  popq %r15
        \\  popq %r14
        \\  popq %r13
        \\  popq %r12
        \\  popq %rbp
        \\  popq %rbx
        \\  ret
    );
}

fn sysNo(n: sel4.Sys) Word {
    return @bitCast(@as(i64, @backingInt(n)));
}

// ---- threads and their steps ----

const Step = struct {
    op: Op,
    cap: Word = 0,
    info: MessageInfo = .{},
    mr: [5]Word = .{ 0x10, 0x11, 0x12, 0x13, 0x14 },
    /// The caps sent, when info.extraCaps says so.
    caps: [2]Word = .{ 0, 0 },

    const Op = enum {
        call,
        recv,
        reply_recv,
        /// reply_recv with the first word received plus 2 as the first word
        /// sent: the reply that steps a thread over its ud2.
        reply_recv_skip,
        send,
        signal,
        ud2,
        /// Only record that the thread got here.
        mark,
    };
};

const max = 4;
const none: []const Step = &.{};
var steps: [max][]const Step = @splat(none);
var stacks: [max][16 * 1024]u8 align(4096) = undefined;
var ipc: [max]sel4.IPCBuffer align(4096) = undefined;
/// Where each thread stops: an endpoint nobody sends to.
var park: [max]Word = @splat(dead);

const Entry = struct { id: u8, op: Step.Op, badge: Word = 0, info: MessageInfo = .{}, mr: [5]Word = @splat(0), bad: Word = 0, fs_ok: bool = true };
var entries: [64]Entry = undefined;
var entry_count: usize = 0;

fn fsBase(i: Word) Word {
    return 0x10_0000_0000 + i * 0x1000;
}

fn record(e: Entry) void {
    if (entry_count < entries.len) entries[entry_count] = e;
    entry_count += 1;
}

fn threadMain(id: Word) callconv(.c) noreturn {
    const buf: *volatile sel4.IPCBuffer = &ipc[id];
    var last_mr0: Word = 0;
    for (steps[id]) |s| {
        switch (s.op) {
            .ud2 => {
                asm volatile ("ud2" ::: .{ .memory = true });
                record(.{ .id = cast(u8, id), .op = .ud2 });
                continue;
            },
            .mark => {
                record(.{ .id = cast(u8, id), .op = .mark });
                continue;
            },
            else => {},
        }
        var r: Regs = .{
            .rdx = sysNo(switch (s.op) {
                .call => .SysCall,
                .recv => .SysRecv,
                .reply_recv, .reply_recv_skip => .SysReplyRecv,
                .send, .signal => .SysSend,
                else => unreachable,
            }),
            .rdi = s.cap,
            .rsi = @bitCast(s.info),
            .mr = s.mr[0..4].*,
            .pattern = 0x0101010101010101 *% (id + 0xa1),
        };
        if (s.op == .reply_recv_skip) r.mr[0] = last_mr0 + 2;
        // A value neither side sends, to show whether a fifth word arrived.
        buf.msg[4] = if (4 < s.info.length) s.mr[4] else 0xdead;
        for (0..2) |k| buf.caps_or_badges[k] = s.caps[k];
        fp_sys(&r);
        last_mr0 = r.mr[0];
        const fs = asm volatile ("rdfsbase %[b]"
            : [b] "=r" (-> Word),
        );
        if (s.op == .send or s.op == .signal) {
            record(.{ .id = cast(u8, id), .op = s.op, .bad = r.bad, .fs_ok = fs == fsBase(id) });
        } else {
            record(.{
                .id = cast(u8, id),
                .op = s.op,
                .badge = r.rdi,
                .info = @bitCast(r.rsi),
                .mr = r.mr ++ .{buf.msg[4]},
                .bad = r.bad,
                .fs_ok = fs == fsBase(id),
            });
        }
    }
    while (true) {
        var r: Regs = .{ .rdx = sysNo(.SysRecv), .rdi = park[id], .rsi = 0, .mr = @splat(0), .pattern = 0 };
        fp_sys(&r);
    }
}

export fn fp_thread_entry() callconv(.naked) noreturn {
    asm volatile (
        \\call %[main:P]
        \\ud2
        :
        : [main] "X" (&threadMain),
    );
}

/// Give thread i its steps and priority and make it runnable.
fn start(i: Word, prio: Word, list: []const Step) void {
    steps[i] = list;
    c.check("thread priority", sel4.tcbSetPriority(tcb(i), sel4.CapInitThreadTCB, prio));
    resumeAt(i);
}

fn resumeAt(i: Word) void {
    var regs: [20]Word = @splat(0);
    regs[0] = @intFromPtr(&fp_thread_entry);
    regs[1] = @intFromPtr(&stacks[i]) + stacks[i].len;
    regs[8] = i;
    regs[18] = fsBase(i);
    c.check("start thread", sel4.tcbWriteRegisters(tcb(i), true, &regs));
}

/// Let the threads run until all have blocked, then print what they did
/// and any fault.
fn settle() void {
    w.settle();
    for (entries[0..@min(entry_count, entries.len)]) |*entry| {
        // A user exception's message (label 3: ip, sp, flags, number, code)
        // has the thread's saved registers. For a fault recorded earlier, sp
        // is from the last entry that saved it, which a system call does not
        // and a timer interrupt does; the flags' RF bit depends on timing too
        // (hostile.zig). Neither is shown.
        if (entry.info.label == 3 and entry.info.length == 5) {
            entry.mr[1] = 0;
            entry.mr[2] &= ~@as(Word, 1 << 16);
        }
        const e = entry.*;
        print("  t{d} {s}", .{ e.id, @tagName(e.op) });
        switch (e.op) {
            .call, .recv, .reply_recv, .reply_recv_skip => {
                print(": badge={x} label={x} len={d} caps={d} unwrapped={d}", .{ e.badge, e.info.label, e.info.length, e.info.extraCaps, e.info.capsUnwrapped });
                for (e.mr) |v| print(" {x}", .{v});
            },
            else => {},
        }
        print("\n", .{});
        if (e.bad != 0 or !e.fs_ok) {
            print("  FAIL: registers changed: {x}, fs base kept: {}\n", .{ e.bad, e.fs_ok });
            c.failures += 1;
        }
    }
    if (entries.len < entry_count) {
        print("  FAIL: log overflow\n", .{});
        c.failures += 1;
    }
    entry_count = 0;
}

/// Take a waiting fault message, if any, and print it.
fn takeFault() bool {
    var f = sel4.nbRecv(fault);
    if (f.badge == 0) return false;
    // The flags' RF bit depends on timing (hostile.zig).
    if (f.info.label == 3 and f.info.length == 5) f.mr[2] &= ~@as(Word, 1 << 16);
    print("  fault: badge={x} label={d}", .{ f.badge, f.info.label });
    for (f.mr[0..@min(f.info.length, 8)]) |v| print(" {x}", .{v});
    print("\n", .{});
    return true;
}

/// End a case: print the threads' states, then stop them all.
fn end() void {
    while (takeFault()) {}
    sel4.dumpScheduler();
    for (0..max) |i| c.check("suspend thread", sel4.invoke(tcb(i), .TCBSuspend, &.{}, &.{}));
}

fn case(name: []const u8) void {
    print("-- {s}\n", .{name});
}

// ---- steps ----

fn call(cap: Word, len: u7) Step {
    return .{ .op = .call, .cap = cap, .info = .{ .label = 0x77, .length = len }, .mr = .{ 0x100, 0x101, 0x102, 0x103, 0x104 } };
}
fn recv(cap: Word) Step {
    return .{ .op = .recv, .cap = cap };
}
fn replyRecv(cap: Word, len: u7) Step {
    return .{ .op = .reply_recv, .cap = cap, .info = .{ .label = 0x55, .length = len }, .mr = .{ 0x200, 0x201, 0x202, 0x203, 0x204 } };
}
fn signal(cap: Word) Step {
    return .{ .op = .signal, .cap = cap };
}
/// A kernel invocation by a thread.
fn invoke(cap: Word, label: sel4.Label, mrs: []const Word, caps: []const Word) Step {
    var s: Step = .{ .op = .call, .cap = cap, .info = .{ .label = cast(u52, @backingInt(label)), .length = cast(u7, mrs.len), .extraCaps = cast(u2, caps.len) } };
    @memcpy(s.mr[0..mrs.len], mrs);
    @memcpy(s.caps[0..caps.len], caps);
    return s;
}

/// Client (t0) below the server (t1), one call, then the given replies.
fn simple(name: []const u8, client: []const Step, server: []const Step) void {
    case(name);
    start(1, 160, server);
    start(0, 150, client);
    settle();
    end();
}

fn setup() void {
    c.check("retype ep", c.retypeAt(sel4.EndpointObject, 0, ep));
    c.check("retype ep2", c.retypeAt(sel4.EndpointObject, 0, ep2));
    c.check("retype dead", c.retypeAt(sel4.EndpointObject, 0, dead));
    c.check("retype fault", c.retypeAt(sel4.EndpointObject, 0, fault));
    c.check("retype ntfn", c.retypeAt(sel4.NotificationObject, 0, ntfn));
    c.check("retype bound", c.retypeAt(sel4.NotificationObject, 0, bound));
    const mints = [_]struct { src: Word, dest: Word, rights: Word, badge: Word }{
        .{ .src = ep, .dest = ep_badged, .rights = sel4.AllRights, .badge = 0xb1 },
        .{ .src = ep, .dest = ep_write, .rights = 0x1, .badge = 0xb2 },
        .{ .src = ep, .dest = ep_reply, .rights = 0x9, .badge = 0xb3 },
        .{ .src = ep, .dest = ep_grant, .rights = 0x5, .badge = 0xb4 },
        .{ .src = ep, .dest = ep_read, .rights = 0x2, .badge = 0xb5 },
        .{ .src = ep, .dest = ep_no_write, .rights = 0xe, .badge = 0xb6 },
        .{ .src = ntfn, .dest = ntfn_badged, .rights = sel4.AllRights, .badge = 0x40 },
        .{ .src = bound, .dest = bound_badged, .rights = sel4.AllRights, .badge = 0x80 },
    };
    for (mints) |m| c.check("mint", sel4.cnodeMint(root, m.dest, depth, root, m.src, depth, m.rights, m.badge));
    for (0..max) |i| {
        c.check("retype tcb", c.retypeAt(sel4.TCBObject, 0, tcb(i)));
        c.check("mint fault", sel4.cnodeMint(root, faultCap(i), depth, root, fault, depth, sel4.AllRights, 0x60 + i));
        const buf: Word = @intFromPtr(&ipc[i]);
        c.check("configure", sel4.tcbConfigure(tcb(i), faultCap(i), root, sel4.CapInitThreadVSpace, buf, w.frameCap(buf)));
        sel4.nameThread(tcb(i), switch (i) {
            0 => "t0",
            1 => "t1",
            2 => "t2",
            else => "t3",
        });
        ipc[i].receiveCNode = root;
        ipc[i].receiveIndex = received;
        ipc[i].receiveDepth = depth;
    }
}

pub fn run() void {
    print("== fastpath\n", .{});
    setup();
    messages();
    rights();
    queues();
    notifications();
    callerCaps();
    faults();
    priorities();
    if (1 < libsel4.types.CONFIG_NUM_DOMAINS) domains();
    cspaces();
    vspaces();
}

fn messages() void {
    simple("lengths", &.{
        call(ep_badged, 0), call(ep_badged, 1), call(ep_badged, 2),   call(ep_badged, 3),
        call(ep_badged, 4), call(ep_badged, 5), call(ep_badged, 120), call(ep, 127),
        call(ep, 0),
    }, &.{
        recv(ep),         replyRecv(ep, 0), replyRecv(ep, 1), replyRecv(ep, 2),   replyRecv(ep, 3),
        replyRecv(ep, 4), replyRecv(ep, 5), replyRecv(ep, 6), replyRecv(ep, 127), replyRecv(ep, 0),
    });
    // Every bit of the label and the bits the kernel owns.
    var odd_call = call(ep_badged, 2);
    odd_call.info.label = ~@as(u52, 0);
    odd_call.info.capsUnwrapped = 7;
    var odd_reply = replyRecv(ep, 2);
    odd_reply.info.label = ~@as(u52, 0);
    odd_reply.info.capsUnwrapped = 7;
    simple("whole label, capsUnwrapped set", &.{ odd_call, odd_call }, &.{ recv(ep), odd_reply, odd_reply });

    // Caps go the long way: unwrapped for the endpoint itself, copied to the
    // receive slot for another object, and in a reply only if the server's
    // receive right included grant.
    var cap_call = call(ep_badged, 1);
    cap_call.info.extraCaps = 1;
    cap_call.caps[0] = ep_badged;
    var ntfn_call = cap_call;
    ntfn_call.caps[0] = ntfn;
    simple("caps in the call", &.{ cap_call, ntfn_call }, &.{ recv(ep), replyRecv(ep, 0), replyRecv(ep, 0) });
    print("received: type {d}\n", .{sel4.capIdentify(received)});
    c.check("delete received", sel4.cnodeDelete(root, received, depth));
    var cap_reply = replyRecv(ep, 1);
    cap_reply.info.extraCaps = 1;
    cap_reply.caps[0] = ntfn;
    simple("cap in the reply, with grant", &.{ call(ep_badged, 1), call(ep_badged, 1) }, &.{ recv(ep), replyRecv(ep, 0), cap_reply });
    print("received: type {d}\n", .{sel4.capIdentify(received)});
    c.check("delete received", sel4.cnodeDelete(root, received, depth));
    cap_reply.cap = ep_read;
    simple("cap in the reply, without grant", &.{ call(ep_badged, 1), call(ep_badged, 1) }, &.{ recv(ep_read), replyRecv(ep_read, 0), cap_reply });
    print("received: type {d}\n", .{sel4.capIdentify(received)});
    c.check("delete received", sel4.cnodeDelete(root, received, depth));
}

fn rights() void {
    const serve: []const Step = &.{ recv(ep), replyRecv(ep, 1), replyRecv(ep, 1) };
    simple("call with grant reply only", &.{ call(ep_reply, 1), call(ep_reply, 1) }, serve);
    simple("call with grant only", &.{ call(ep_grant, 1), call(ep_grant, 1) }, serve);
    simple("call with neither", &.{call(ep_write, 1)}, serve);
    simple("call without write", &.{call(ep_read, 1)}, serve);
    simple("call without write, with grant", &.{call(ep_no_write, 1)}, serve);
    simple("call an empty slot", &.{call(empty, 1)}, serve);
    simple("call a notification", &.{call(ntfn, 1)}, serve);
    simple("call a tcb", &.{call(tcb(3), 1)}, serve);
    simple("reply_recv without read", &.{call(ep_badged, 1)}, &.{ recv(ep), replyRecv(ep_write, 1) });
    simple("reply_recv on an empty slot", &.{call(ep_badged, 1)}, &.{ recv(ep), replyRecv(empty, 1) });
    simple("reply_recv on a notification", &.{call(ep_badged, 1)}, &.{ recv(ep), replyRecv(ntfn, 1) });
    simple("reply_recv on another endpoint", &.{ call(ep_badged, 1), call(ep2, 2) }, &.{ recv(ep), replyRecv(ep2, 1), replyRecv(ep2, 1) });
}

fn queues() void {
    case("call with no receiver, then with a sender queued");
    start(0, 150, &.{call(ep_badged, 1)});
    start(2, 140, &.{call(ep, 2)});
    settle();
    start(1, 160, &.{ recv(ep), replyRecv(ep, 1), replyRecv(ep, 2) });
    settle();
    end();

    // Two servers: each call takes the first in the queue, and each reply
    // puts its server behind the other.
    case("two servers");
    start(1, 160, &.{ recv(ep), replyRecv(ep, 1), replyRecv(ep, 1), replyRecv(ep, 1) });
    start(2, 155, &.{ recv(ep), replyRecv(ep, 2), replyRecv(ep, 2), replyRecv(ep, 2) });
    start(0, 150, &.{ call(ep, 0), call(ep, 1), call(ep, 2), call(ep, 3), call(ep, 4) });
    settle();
    end();

    // t2, which the server wakes, queues its call before the server replies.
    case("reply_recv with a sender queued");
    start(2, 140, &.{ recv(ntfn), call(ep_badged, 2) });
    start(1, 120, &.{ recv(ep), signal(ntfn_badged), replyRecv(ep, 1), replyRecv(ep, 1) });
    settle();
    start(0, 150, &.{call(ep, 1)});
    settle();
    end();

    // A chain: the middle server calls on before it replies.
    case("nested calls");
    start(2, 170, &.{ recv(ep2), replyRecv(ep2, 3), replyRecv(ep2, 3) });
    start(1, 160, &.{ recv(ep), call(ep2, 4), replyRecv(ep, 2), call(ep2, 4), replyRecv(ep, 2) });
    start(0, 150, &.{ call(ep_badged, 1), call(ep_badged, 1) });
    settle();
    end();
}

fn notifications() void {
    c.check("bind", sel4.invoke(tcb(1), .TCBBindNotification, &.{}, &.{bound}));
    simple("bound notification, idle", &.{ call(ep_badged, 1), call(ep_badged, 1) }, &.{ recv(ep), replyRecv(ep, 1), replyRecv(ep, 1) });
    simple("bound notification, active", &.{ call(ep_badged, 1), call(ep_badged, 1) }, &.{ recv(ep), signal(bound_badged), replyRecv(ep, 1), recv(ep), replyRecv(ep, 1) });
    c.check("unbind", sel4.invoke(tcb(1), .TCBUnbindNotification, &.{}, &.{}));
}

fn callerCaps() void {
    simple("reply_recv without a caller", &.{call(ep_badged, 1)}, &.{ replyRecv(ep, 1), replyRecv(ep, 1), replyRecv(ep, 1) });
    simple("save the caller, reply through the copy", &.{ call(ep_badged, 1), call(ep_badged, 2) }, &.{
        recv(ep),
        invoke(root, .CNodeSaveCaller, &.{ saved, depth }, &.{}),
        .{ .op = .send, .cap = saved, .info = .{ .label = 0x66, .length = 2 } },
        .{ .op = .send, .cap = saved, .info = .{ .label = 0x67, .length = 2 } },
        replyRecv(ep, 1),
        recv(ep),
    });
    print("saved: type {d}\n", .{sel4.capIdentify(saved)});
    simple("save the caller, delete the copy", &.{call(ep_badged, 1)}, &.{
        recv(ep),
        invoke(root, .CNodeSaveCaller, &.{ saved, depth }, &.{}),
        invoke(root, .CNodeDelete, &.{ saved, depth }, &.{}),
        replyRecv(ep, 1),
    });
    simple("suspend the caller", &.{call(ep_badged, 1)}, &.{
        recv(ep),
        invoke(tcb(0), .TCBSuspend, &.{}, &.{}),
        replyRecv(ep, 1),
    });
    // Received again without replying: the first caller is forgotten.
    simple("receive twice", &.{call(ep_badged, 1)}, &.{ recv(ep), recv(ep) });
}

fn faults() void {
    // The server is also the client's fault handler: replying to a fault is
    // not an IPC reply.
    c.check("ep as fault ep", sel4.tcbConfigure(tcb(0), ep_badged, root, sel4.CapInitThreadVSpace, @intFromPtr(&ipc[0]), w.frameCap(@intFromPtr(&ipc[0]))));
    // Label 0 restarts a thread after its fault, here at its ud2 again.
    var again = replyRecv(ep, 0);
    again.info.label = 0;
    case("reply_recv to a fault");
    start(1, 160, &.{ recv(ep), again, .{ .op = .reply_recv_skip, .cap = ep, .info = .{ .length = 1 } }, replyRecv(ep, 1) });
    start(0, 150, &.{ .{ .op = .ud2 }, call(ep_badged, 1) });
    settle();
    end();
    c.check("fault ep back", sel4.tcbConfigure(tcb(0), faultCap(0), root, sel4.CapInitThreadVSpace, @intFromPtr(&ipc[0]), w.frameCap(@intFromPtr(&ipc[0]))));

    // A thread restarted before anyone received its fault still has the fault
    // recorded, and the next reply to it counts as the fault's: with label 0
    // it makes its call again.
    case("call with a fault recorded");
    start(1, 160, &.{ recv(ep), again, replyRecv(ep, 1) });
    start(0, 150, &.{.{ .op = .ud2 }});
    settle();
    start(0, 150, &.{call(ep_badged, 1)});
    settle();
    end();
    case("reply_recv with a fault recorded");
    start(1, 160, &.{.{ .op = .ud2 }});
    settle();
    start(1, 160, &.{ recv(ep), replyRecv(ep, 1), replyRecv(ep, 1) });
    start(0, 150, &.{ call(ep_badged, 1), call(ep_badged, 1) });
    settle();
    end();
    // The server never got a reply, so its fault is still recorded. Stopping
    // it once a fault of its own has been received clears it, so that the
    // cases below can take the fastpath.
    case("clear the recorded fault");
    start(1, 160, &.{.{ .op = .ud2 }});
    settle();
    end();
}

fn priorities() void {
    // The server is below t2, which the client has just woken.
    case("call past a thread that should run first");
    start(1, 120, &.{ recv(ep), replyRecv(ep, 1) });
    start(2, 140, &.{ recv(ntfn), .{ .op = .mark } });
    settle();
    start(0, 150, &.{ signal(ntfn_badged), call(ep_badged, 1) });
    settle();
    end();
    case("call to a lower thread that is next");
    start(1, 120, &.{ recv(ep), replyRecv(ep, 1) });
    start(2, 110, &.{ recv(ntfn), .{ .op = .mark } });
    settle();
    start(0, 150, &.{ signal(ntfn_badged), call(ep_badged, 1) });
    settle();
    end();
    case("reply past a thread that should run first");
    start(1, 160, &.{ recv(ep), signal(ntfn_badged), replyRecv(ep, 1) });
    start(2, 140, &.{ recv(ntfn), .{ .op = .mark } });
    settle();
    start(0, 120, &.{ call(ep_badged, 1), .{ .op = .mark } });
    settle();
    end();
}

fn setDomain(i: Word, d: Word) void {
    c.check("set domain", sel4.invoke(sel4.CapDomain, .DomainSetSet, &.{d}, &.{tcb(i)}));
}

/// Domain 3 is in no schedule, so a thread there does not run.
fn domains() void {
    case("call into another domain");
    start(1, 160, &.{ recv(ep), replyRecv(ep, 1) });
    settle();
    setDomain(1, 3);
    start(0, 150, &.{call(ep_badged, 1)});
    settle();
    sel4.dumpScheduler();
    setDomain(1, 0);
    settle();
    end();
    case("reply into another domain");
    start(1, 160, &.{ recv(ep), invoke(sel4.CapDomain, .DomainSetSet, &.{3}, &.{tcb(0)}), replyRecv(ep, 1) });
    start(0, 150, &.{call(ep_badged, 1)});
    settle();
    sel4.dumpScheduler();
    setDomain(0, 0);
    settle();
    end();
}

/// Capability lookups: the client's CSpace is a 16-slot CNode with a 4-bit
/// guard of 0xa, whose slots lead on in different ways.
fn cspaces() void {
    const l1 = slot(40);
    const l2 = slot(41);
    const l3 = slot(42);
    for ([_]Word{ l1, l2, l3 }) |cn| c.check("retype cnode", c.retypeAt(sel4.CapTableObject, 4, cn));
    const guarded = struct {
        fn mint(dest: Word, dest_index: Word, dest_depth: Word, src: Word, guard: Word, bits: Word) void {
            c.check("mint cnode", sel4.cnodeMint(dest, dest_index, dest_depth, root, src, depth, sel4.AllRights, guard << 6 | bits));
        }
    };
    const l1_guarded = slot(43);
    guarded.mint(root, l1_guarded, depth, l1, 0xa, 4);
    // Slot 1: the endpoint, with 56 bits of the address left over.
    c.check("copy ep", sel4.cnodeMint(l1, 1, 4, root, ep, depth, sel4.AllRights, 0xc1));
    // Slot 10, the guard's value: what a lookup that forgets the guard finds.
    c.check("copy ep", sel4.cnodeMint(l1, 10, 4, root, ep, depth, sel4.AllRights, 0xc5));
    // Slot 2: the second level, whose guard takes all that is left.
    guarded.mint(l1, 2, 4, l2, 0x5, 52);
    // Slot 3: the second level with no guard, 52 bits left over.
    guarded.mint(l1, 3, 4, l2, 0, 0);
    // Slot 4: the second level with a guard that takes 8 bits too many, but
    // agrees with the address as far as it goes.
    guarded.mint(l1, 4, 4, l2, 0, 60);
    c.check("copy ep", sel4.cnodeMint(l2, 0, 4, root, ep, depth, sel4.AllRights, 0xc2));
    c.check("copy ep", sel4.cnodeMint(l2, 7, 4, root, ep, depth, sel4.AllRights, 0xc3));
    // Slot 8 of the second level: a third, again without a guard.
    guarded.mint(l2, 8, 4, l3, 0, 0);
    c.check("copy ep", sel4.cnodeMint(l3, 15, 4, root, ep, depth, sel4.AllRights, 0xc4));
    // Slots 5 and 6: where the client stops, and its fault endpoint.
    c.check("copy dead", sel4.cnodeCopy(l1, 5, 4, root, dead, depth, sel4.AllRights));
    c.check("copy fault", sel4.cnodeCopy(l1, 6, 4, root, faultCap(0), depth, sel4.AllRights));
    park[0] = 0xa5 << 56;
    c.check("client cspace", sel4.invoke(tcb(0), .TCBSetSpace, &.{ 0xa6 << 56, 0, 0 }, &.{ l1_guarded, sel4.CapInitThreadVSpace }));
    const addrs = [_]struct { name: []const u8, cptr: Word }{
        .{ .name = "one level, bits left over", .cptr = 0xa1 << 56 },
        .{ .name = "one level, bits left over, not zero", .cptr = 0xa1 << 56 | 0x123456 },
        .{ .name = "two levels", .cptr = 0xa2 << 56 | 0x5 << 4 | 7 },
        .{ .name = "two levels, empty slot", .cptr = 0xa2 << 56 | 0x5 << 4 | 6 },
        .{ .name = "wrong first guard", .cptr = 0xb2 << 56 | 0x5 << 4 | 7 },
        .{ .name = "wrong second guard", .cptr = 0xa2 << 56 | 0x4 << 4 | 7 },
        .{ .name = "no second guard", .cptr = 0xa37 << 52 },
        .{ .name = "three levels", .cptr = 0xa38f << 48 },
        .{ .name = "three levels, empty slot", .cptr = 0xa38e << 48 },
        .{ .name = "too many bits", .cptr = 0xa4 << 56 },
        .{ .name = "empty first slot", .cptr = 0xa9 << 56 },
    };
    for (addrs) |a| simple(a.name, &.{call(a.cptr, 1)}, &.{ recv(ep), replyRecv(ep, 1) });
    park[0] = dead;
    c.check("client cspace back", sel4.tcbConfigure(tcb(0), faultCap(0), root, sel4.CapInitThreadVSpace, @intFromPtr(&ipc[0]), w.frameCap(@intFromPtr(&ipc[0]))));
}

/// The code the threads of vspaces() run, at `code_addr` in an address space
/// of their own: a system call, then ud2.
var code_page: [4096]u8 align(4096) = .{ 0x0f, 0x05, 0x0f, 0x0b } ++ @as([4092]u8, @splat(0xcc));
const code_addr: Word = 0x8000000000;

/// What happens to a thread's address space while it waits, or to the
/// thread itself.
const Change = enum { nothing, revoke_pml4, delete_pool, write_registers };

/// t3 waits in an address space of its own, in a Recv or a Call; the other
/// side's call or reply then resumes it. It goes on at its ud2 (a user
/// exception) if its address space is still there, or faults fetching it.
fn foreign(change: Change, calls: bool) void {
    print("-- own address space, {s}, {s}\n", .{ if (calls) "replied to" else "called", @tagName(change) });
    const pool_ut = slot(50);
    const pool = slot(51);
    const pml4 = slot(52);
    const pdpt = slot(53);
    const pd = slot(54);
    const pt = slot(55);
    const frame = slot(56);
    c.check("retype pool untyped", c.retypeAt(sel4.UntypedObject, 12, pool_ut));
    c.check("make pool", sel4.invoke(sel4.CapASIDControl, .X86ASIDControlMakePool, &.{ pool, depth }, &.{ pool_ut, root }));
    c.check("retype pml4", c.retypeAt(sel4.X64_PML4Object, 0, pml4));
    c.check("retype pdpt", c.retypeAt(sel4.X86_PDPTObject, 0, pdpt));
    c.check("retype pd", c.retypeAt(sel4.X86_PageDirectoryObject, 0, pd));
    c.check("retype pt", c.retypeAt(sel4.X86_PageTableObject, 0, pt));
    c.check("assign pml4", sel4.invoke(pool, .X86ASIDPoolAssign, &.{}, &.{pml4}));
    c.check("map pdpt", sel4.invoke(pdpt, .X86PDPTMap, &.{ code_addr, 0 }, &.{pml4}));
    c.check("map pd", sel4.invoke(pd, .X86PageDirectoryMap, &.{ code_addr, 0 }, &.{pml4}));
    c.check("map pt", sel4.invoke(pt, .X86PageTableMap, &.{ code_addr, 0 }, &.{pml4}));
    c.check("copy frame", sel4.cnodeCopy(root, frame, depth, root, w.frameCap(@intFromPtr(&code_page)), depth, sel4.AllRights));
    c.check("map frame", sel4.invoke(frame, .X86PageMap, &.{ code_addr, 0x2, 0 }, &.{pml4}));
    c.check("foreign space", sel4.tcbConfigure(tcb(3), faultCap(3), root, pml4, 0, 0));
    c.check("foreign priority", sel4.tcbSetPriority(tcb(3), sel4.CapInitThreadTCB, 155));

    // rip, rsp, rflags, rax, rbx, rcx, rdx, rsi, rdi, ...
    var regs: [20]Word = @splat(0);
    regs[0] = code_addr;
    regs[1] = 0x1230;
    regs[6] = sysNo(if (calls) .SysCall else .SysRecv);
    regs[7] = @bitCast(MessageInfo{ .label = 0x33, .length = 1 });
    regs[8] = ep_badged;
    // A server for its call must be waiting first; a client comes after.
    if (calls) {
        start(1, 160, &.{ recv(ep), recv(ntfn), replyRecv(ep, 2) });
        w.settle();
    }
    c.check("start foreign", sel4.tcbWriteRegisters(tcb(3), true, &regs));
    settle();

    switch (change) {
        .nothing => {},
        .revoke_pml4 => c.check("revoke pml4", sel4.cnodeRevoke(root, pml4, depth)),
        .delete_pool => c.check("delete pool", sel4.cnodeDelete(root, pool, depth)),
        .write_registers => {
            regs[0] = code_addr + 2;
            regs[1] = 0x4560;
            regs[5] = 0x789;
            regs[8] = 0x1;
            c.check("write registers", sel4.tcbWriteRegisters(tcb(3), false, &regs));
        },
    }
    // The server got its call and waits on ntfn to reply.
    if (calls) sel4.signal(ntfn_badged) else start(0, 150, &.{call(ep_badged, 2)});
    settle();
    // rcx and rsp: the thread ran only its ud2 since it was resumed.
    const r = sel4.tcbReadRegisters(tcb(3), false, 20);
    if (change == .write_registers) {
        c.expectEq("  rip", r.mr[0], code_addr + 2);
        c.expectEq("  rsp", r.mr[1], 0x4560);
        c.expectEq("  rcx", r.mr[5], 0x789);
        // The message still arrives in its registers.
        c.expectEq("  rdi (badge)", r.mr[8], if (calls) 0 else 0xb1);
    }
    end();

    c.check("foreign space back", sel4.tcbConfigure(tcb(3), faultCap(3), root, sel4.CapInitThreadVSpace, @intFromPtr(&ipc[3]), w.frameCap(@intFromPtr(&ipc[3]))));
    for ([_]Word{ frame, pt, pd, pdpt, pml4, pool }) |cp| c.check("delete", sel4.cnodeDelete(root, cp, depth));
    c.check("revoke pool untyped", sel4.cnodeRevoke(root, pool_ut, depth));
    c.check("delete pool untyped", sel4.cnodeDelete(root, pool_ut, depth));
}

fn vspaces() void {
    for ([_]bool{ false, true }) |calls| {
        for ([_]Change{ .nothing, .revoke_pml4, .delete_pool }) |change| foreign(change, calls);
    }
}

/// For regs.zig: registers written while the thread waits must be there when
/// it goes on. The reference kernel's fastpath loses rsp and rcx.
pub fn runRegs() void {
    print("== registers written while blocked\n", .{});
    setup();
    for ([_]bool{ false, true }) |calls| foreign(.write_registers, calls);
}

// SPDX-License-Identifier: BSD-2-Clause
//
// Section 7: threads on other cores (SMP configuration only): affinity,
// migration, IPC and signals between cores, stalling a thread that runs on
// another core, its FPU state, and TLB shootdowns.
//
// Threads on other cores really run at the same time as the root task, so
// priorities alone do not order them (workers.zig's settle() only works on
// one core). Instead:
// - A remote worker answers with seL4_ReplyRecv and the root task uses
//   seL4_Call: the answer and the worker's next wait are one kernel entry,
//   so once the root task runs again the worker is blocked.
// - A command that does not answer runs until the root task stops it, and
//   the root task prints only whether a counter moved, never its value.
// - Only the root task prints, or the kernel for a worker whose answer the
//   root task is waiting for.

const std = @import("std");
const sel4 = @import("sel4.zig");
const libsel4 = @import("sel4");
const rt = @import("rt");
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
const vs = sel4.CapInitThreadVSpace;

const max = 3;

var stacks: [max][16 * 1024]u8 align(4096) = undefined;
/// 1 KiB each, all in one page.
var ipc: [max]sel4.IPCBuffer align(4096) = undefined;
var tls: [max][4096]u8 align(64) = undefined;

/// Written by the workers while the root task watches.
var counters: [max]Word align(64) = @splat(0);
var go: Word align(64) = 0;
var skipped: Word align(64) = 0;
var fpu_lanes: [4]Word align(32) = @splat(0);

fn counter(i: Word) *volatile Word {
    return &counters[i];
}

fn tcbSlot(i: Word) Word {
    return slot(600 + i);
}
fn cmdSlot(i: Word) Word {
    return slot(610 + i);
}
fn faultSlot(i: Word) Word {
    return slot(620 + i);
}
const fault_ep = 630;
const ntfn_to = 631;
const ntfn_back = 632;

const Cmd = enum(Word) {
    // Answered: use run().
    echo = 1,
    /// The initial APIC ID of the core the worker runs on (cpuid).
    apic_id,
    /// Invoke a null cap: the kernel prints an error from this core.
    bad_invoke,
    /// seL4_Call cap mr0 with one word, mr1; answer with its answer.
    call,
    /// Set ymm7's lowest lane to mr0; report it.
    fpu_set,
    fpu_get,
    // Not answered: use start().
    /// Wait on ntfn_to, then signal ntfn_back.
    wait_signal,
    /// Count in the worker's counter for ever.
    spin,
    /// The same, with a system call each time round, whose result shows
    /// whether the kernel skipped it.
    spin_syscall,
    /// Read the word at mr0 and count, for ever.
    spin_read,
    /// Read the word at mr0, count, wait for go without entering the kernel,
    /// read it again and count.
    read_twice,
    /// Set all of ymm7 to mr0, count once, wait for go without entering
    /// the kernel, store ymm7 in fpu_lanes and signal ntfn_back.
    fpu_spin,
    _,
};

fn apicId() Word {
    var ebx: u32 = undefined;
    asm volatile ("cpuid"
        : [b] "={ebx}" (ebx),
        : [a] "{eax}" (@as(u32, 1)),
          [c] "{ecx}" (@as(u32, 0)),
        : .{ .rax = true, .rcx = true, .rdx = true });
    return ebx >> 24;
}

/// Do a command; null when there is nothing to answer.
fn handle(id: Word, m: Msg) ?Msg {
    var r: Msg = .{};
    r.info.label = m.info.label;
    switch (@as(Cmd, @fromBackingInt(@intCast(m.info.label)))) {
        .echo => r = m,
        .apic_id => {
            r.mr[0] = apicId();
            r.info.length = 1;
        },
        .bad_invoke => r = sel4.call(slot(699), 0, &.{}, &.{}),
        .call => r = sel4.call(m.mr[0], @backingInt(Cmd.echo), &.{m.mr[1]}, &.{}),
        .fpu_set => asm volatile ("vpbroadcastq %[v], %%ymm7"
            :
            : [v] "x" (m.mr[0]),
            : .{ .xmm7 = true }),
        .fpu_get => {
            var lanes: [4]Word align(32) = undefined;
            asm volatile ("vmovdqa %%ymm7, (%[p])"
                :
                : [p] "r" (&lanes),
                : .{ .memory = true });
            r.mr[0] = lanes[0];
            r.info.length = 1;
        },
        .wait_signal => {
            _ = sel4.wait(slot(ntfn_to));
            sel4.signal(slot(ntfn_back));
            return null;
        },
        .spin => asm volatile (
            \\1: incq (%[n])
            \\jmp 1b
            :
            : [n] "r" (&counters[id]),
            : .{ .memory = true }),
        .spin_syscall => while (true) {
            if (sel4.capIdentify(cmdSlot(id)) != m.mr[0]) {
                @as(*volatile Word, &skipped).* += 1;
            }
            counter(id).* +%= 1;
        },
        .spin_read => asm volatile (
            \\1: movq (%[p]), %%rax
            \\incq (%[n])
            \\jmp 1b
            :
            : [p] "r" (m.mr[0]),
              [n] "r" (&counters[id]),
            : .{ .rax = true, .memory = true }),
        // lfence: the second read must not run ahead of the wait.
        .read_twice => asm volatile (
            \\movq (%[p]), %%rax
            \\incq (%[n])
            \\1: pause
            \\cmpq $0, (%[go])
            \\je 1b
            \\lfence
            \\movq (%[p]), %%rax
            \\incq (%[n])
            \\2: pause
            \\jmp 2b
            :
            : [p] "r" (m.mr[0]),
              [n] "r" (&counters[id]),
              [go] "r" (&go),
            : .{ .rax = true, .memory = true }),
        .fpu_spin => {
            asm volatile (
                \\vmovq %[v], %%xmm7
                \\vpbroadcastq %%xmm7, %%ymm7
                \\incq (%[n])
                \\1: pause
                \\cmpq $0, (%[go])
                \\je 1b
                \\vmovdqa %%ymm7, (%[p])
                :
                : [v] "r" (m.mr[0]),
                  [n] "r" (&counters[id]),
                  [go] "r" (&go),
                  [p] "r" (&fpu_lanes),
                : .{ .xmm7 = true, .memory = true });
            sel4.signal(slot(ntfn_back));
            return null;
        },
        _ => {
            r.mr[0] = 0xbad;
            r.info.length = 1;
        },
    }
    return r;
}

fn remoteMain(id: Word) callconv(.c) noreturn {
    var m = sel4.recv(cmdSlot(id));
    while (true) {
        if (handle(id, m)) |r| {
            m = sel4.replyRecv(cmdSlot(id), r.info.label, r.mr[0..r.info.length], &.{});
        } else {
            m = sel4.recv(cmdSlot(id));
        }
    }
}

export fn zel4_remote_entry() callconv(.naked) noreturn {
    // rdi holds the worker number; rsp the top of its stack.
    asm volatile (
        \\call %[main:P]
        \\ud2
        :
        : [main] "X" (&remoteMain),
    );
}

/// (Re)start worker i at its entry point. It must not be running.
fn restart(i: Word) void {
    const tp = rt.tlsInit(&tls[i]);
    rt.tlsVarIn(tp, *sel4.IPCBuffer, &libsel4.sys.__sel4_ipc_buffer).* = &ipc[i];
    var regs: [20]Word = @splat(0);
    regs[0] = @intFromPtr(&zel4_remote_entry); // rip
    regs[1] = @intFromPtr(&stacks[i]) + stacks[i].len; // rsp
    regs[8] = i; // rdi
    regs[18] = tp; // fs_base
    c.check("restart remote", w.writeRegisters(tcbSlot(i), true, &regs));
}

fn create(i: Word, name: []const u8) void {
    c.check("retype remote tcb", c.retypeAt(sel4.TCBObject, 0, tcbSlot(i)));
    c.check("mint remote fault ep", sel4.cnodeMint(root, faultSlot(i), depth, root, slot(fault_ep), depth, sel4.AllRights, 0x40 + i));
    const buffer = @intFromPtr(&ipc[i]);
    c.check("configure remote", w.configure(tcbSlot(i), faultSlot(i), buffer, w.frameCap(buffer)));
    c.check("set remote priority", w.setPriority(tcbSlot(i), self, w.prio));
    sel4.nameThread(tcbSlot(i), name);
}

fn setAffinity(tcb: Word, core: Word) Msg {
    return sel4.invoke(tcb, .TCBSetAffinity, &.{core}, &.{});
}

fn doSuspend(i: Word) void {
    expect("suspend", sel4.invoke(tcbSlot(i), .TCBSuspend, &.{}, &.{}), sel4.NoError);
}

/// Send worker i a command and wait for its answer.
fn run1(name: []const u8, i: Word, cmd: Cmd, mrs: []const Word) void {
    c.show(name, sel4.call(cmdSlot(i), @backingInt(cmd), mrs, &.{}));
}

/// Send worker i a command that is not answered.
fn start(i: Word, cmd: Cmd, mrs: []const Word) void {
    counter(i).* = 0;
    sel4.send(cmdSlot(i), @backingInt(cmd), mrs, &.{});
}

fn rdtsc() Word {
    var lo: u32 = undefined;
    var hi: u32 = undefined;
    asm volatile ("rdtsc"
        : [lo] "={eax}" (lo),
          [hi] "={edx}" (hi),
    );
    return @as(Word, hi) << 32 | lo;
}

/// Whether worker i's counter changes from what it is now, given time.
fn moves(i: Word) bool {
    const old = counter(i).*;
    const t0 = rdtsc();
    while (rdtsc() -% t0 < 40_000_000_000) {
        if (counter(i).* != old) return true;
        std.atomic.spinLoopHint();
    }
    return false;
}

/// Wait until worker i has counted: it runs its command.
fn started(i: Word) void {
    const t0 = rdtsc();
    while (counter(i).* == 0) {
        if (40_000_000_000 <= rdtsc() -% t0) {
            print("  FAIL: worker {d} did not start\n", .{i});
            c.failures += 1;
            return;
        }
        std.atomic.spinLoopHint();
    }
}

/// Whether worker i's counter stays the same for a while.
fn still(i: Word) bool {
    const old = counter(i).*;
    const t0 = rdtsc();
    while (rdtsc() -% t0 < 3_000_000) std.atomic.spinLoopHint();
    return counter(i).* == old;
}

fn expectTrue(name: []const u8, got: bool) void {
    expectEq(name, @intFromBool(got), 1);
}

pub fn run() void {
    print("== smp\n", .{});
    const n: Word = c.bi.numNodes;

    c.check("retype remote fault ep", c.retypeAt(sel4.EndpointObject, 0, slot(fault_ep)));
    c.check("retype ntfn", c.retypeAt(sel4.NotificationObject, 0, slot(ntfn_to)));
    c.check("retype ntfn", c.retypeAt(sel4.NotificationObject, 0, slot(ntfn_back)));
    for (0..max) |i| c.check("retype remote cmd ep", c.retypeAt(sel4.EndpointObject, 0, cmdSlot(i)));
    create(0, "remote0");
    create(1, "remote1");
    create(2, "remote2");

    expect("setaffinity truncated", sel4.invoke(tcbSlot(0), .TCBSetAffinity, &.{}, &.{}), sel4.TruncatedMessage);
    expect("setaffinity past the last core", setAffinity(tcbSlot(0), n), sel4.IllegalOperation);
    expect("setaffinity 2^64-1", setAffinity(tcbSlot(0), ~@as(Word, 0)), sel4.IllegalOperation);
    expect("setaffinity to its own core", setAffinity(tcbSlot(0), 0), sel4.NoError);
    expectEq("affinity", libsel4.sys.seL4_DebugGetThreadAffinity(tcbSlot(0)), 0);
    if (n == 1) return;

    // One worker on each of up to three cores: the other cores, then core 0.
    for (0..max) |i| {
        const core = (i + 1) % n;
        expect("setaffinity", setAffinity(tcbSlot(i), core), sel4.NoError);
        expectEq("affinity", libsel4.sys.seL4_DebugGetThreadAffinity(tcbSlot(i)), core);
        restart(i);
        run1("echo", i, .echo, &.{ 1, 2, 3, 4, 5, 6 });
        run1("apic id", i, .apic_id, &.{});
        run1("bad invoke", i, .bad_invoke, &.{});
    }
    sel4.dumpScheduler();

    // IPC and signals between cores.
    run1("worker 0 calls worker 1", 0, .call, &.{ cmdSlot(1), 0x123 });
    run1("worker 1 calls worker 2", 1, .call, &.{ cmdSlot(2), 0x456 });
    start(0, .wait_signal, &.{});
    sel4.signal(slot(ntfn_to));
    _ = sel4.wait(slot(ntfn_back));
    run1("echo after signals", 0, .echo, &.{7});

    migration(n);
    stalls();
    priorities();
    shootdowns();

    // Deleting a thread that runs on another core stops it.
    start(0, .spin, &.{});
    started(0);
    expect("delete running remote", sel4.cnodeDelete(root, tcbSlot(0), depth), sel4.NoError);
    expectTrue("deleted thread is stopped", still(0));
    sel4.dumpScheduler();
    expect("delete remote1", sel4.cnodeDelete(root, tcbSlot(1), depth), sel4.NoError);
    expect("delete remote2", sel4.cnodeDelete(root, tcbSlot(2), depth), sel4.NoError);
}

fn migration(n: Word) void {
    // A blocked thread whose FPU registers are still in core 1.
    run1("fpu set", 0, .fpu_set, &.{0x3333});
    expect("move to core 0", setAffinity(tcbSlot(0), 0), sel4.NoError);
    run1("apic id", 0, .apic_id, &.{});
    run1("fpu get", 0, .fpu_get, &.{});
    expect("move to the last core", setAffinity(tcbSlot(0), n - 1), sel4.NoError);
    run1("apic id", 0, .apic_id, &.{});
    run1("fpu get", 0, .fpu_get, &.{});
    expect("move to core 1", setAffinity(tcbSlot(0), 1), sel4.NoError);

    // A running thread, all 256 bits of a register.
    @atomicStore(Word, &go, 0, .release);
    start(0, .fpu_spin, &.{0x4444});
    started(0);
    expect("move running thread to the last core", setAffinity(tcbSlot(0), n - 1), sel4.NoError);
    expect("and to core 0", setAffinity(tcbSlot(0), 0), sel4.NoError);
    expect("and back to core 1", setAffinity(tcbSlot(0), 1), sel4.NoError);
    @atomicStore(Word, &go, 1, .release);
    _ = sel4.wait(slot(ntfn_back));
    for (@as(*volatile [4]Word, &fpu_lanes)) |l| expectEq("ymm7 lane", l, 0x4444);
    run1("apic id", 0, .apic_id, &.{});

    // The root task moves itself.
    const home = apicId();
    expect("root moves to core 1", setAffinity(self, 1), sel4.NoError);
    expectTrue("root is on another core", apicId() != home);
    expectEq("root affinity", libsel4.sys.seL4_DebugGetThreadAffinity(self), 1);
    c.show("bad invoke from core 1", sel4.call(slot(699), 0, &.{}, &.{}));
    run1("worker on the same core", 0, .echo, &.{8});
    run1("worker on another core", 1, .echo, &.{9});
    sel4.dumpScheduler();
    expect("root moves back", setAffinity(self, 0), sel4.NoError);
    expectTrue("root is back", apicId() == home);
}

fn stalls() void {
    // Suspend stops a running thread before it returns.
    start(0, .spin, &.{});
    started(0);
    doSuspend(0);
    expectTrue("suspended thread is stopped", still(0));
    expect("resume", sel4.invoke(tcbSlot(0), .TCBResume, &.{}, &.{}), sel4.NoError);
    expectTrue("resumed thread runs", moves(0));
    expect("setpriority of running thread", w.setPriority(tcbSlot(0), self, w.prio + 1), sel4.NoError);
    expectTrue("it still runs", moves(0));
    expect("readregs, suspending it", .{ .info = .{ .label = w.readRegisters(tcbSlot(0), true, 2).info.label } }, sel4.NoError);
    expectTrue("it is stopped", still(0));
    restart(0);
    run1("echo after restart", 0, .echo, &.{10});

    // The same while the thread keeps entering the kernel, so that some
    // stalls find it waiting for the kernel lock.
    start(0, .spin_syscall, &.{sel4.capIdentify(cmdSlot(0))});
    started(0);
    var bad: Word = 0;
    for (0..2000) |_| {
        bad += sel4.invoke(tcbSlot(0), .TCBSuspend, &.{}, &.{}).info.label;
        const old = counter(0).*;
        for (0..50) |_| std.atomic.spinLoopHint();
        if (counter(0).* != old) bad += 1;
        bad += sel4.invoke(tcbSlot(0), .TCBResume, &.{}, &.{}).info.label;
    }
    expectEq("suspend and resume, 2000 times: failures", bad, 0);
    expectTrue("the thread runs", moves(0));
    doSuspend(0);
    expectTrue("the thread is stopped", still(0));
    expectEq("skipped system calls", @as(*volatile Word, &skipped).*, 0);
    restart(0);
    run1("echo after restart", 0, .echo, &.{11});
}

/// A thread raised above the one running on its core takes over.
fn priorities() void {
    expect("worker 1 to core 1", setAffinity(tcbSlot(1), 1), sel4.NoError);
    expect("worker 1 below worker 0", w.setPriority(tcbSlot(1), self, 50), sel4.NoError);
    // Worker 1 first, so that it is in its loop when worker 0 takes over.
    start(1, .spin, &.{});
    started(1);
    start(0, .spin, &.{});
    started(0);
    expectTrue("lower thread is preempted", still(1));
    expect("raise worker 1", w.setPriority(tcbSlot(1), self, 150), sel4.NoError);
    expectTrue("raised thread runs", moves(1));
    expectTrue("the other is preempted", still(0));
    doSuspend(1);
    expectTrue("the other runs again", moves(0));
    doSuspend(0);
    restart(0);
    restart(1);
    run1("echo", 0, .echo, &.{12});
    run1("echo", 1, .echo, &.{13});
}

/// Unmap a page at each level while its translation is in another core's TLB:
/// that core's next read must fault. At the page level the other core reads
/// all the time. At the levels above, the reference kernel flushes before it
/// clears the entry, so such a reader can load the translation again and read
/// on (PLAN.md, M8 step 7); there the other core waits without reading.
fn shootdowns() void {
    const base: Word = 3 << 39; // PML4 slot 3: not used elsewhere
    const caps = [4]Word{ slot(640), slot(641), slot(642), slot(643) };
    c.check("retype frame", c.retypeAt(sel4.X86_4K, 0, caps[0]));
    c.check("retype pt", c.retypeAt(sel4.X86_PageTableObject, 0, caps[1]));
    c.check("retype pd", c.retypeAt(sel4.X86_PageDirectoryObject, 0, caps[2]));
    c.check("retype pdpt", c.retypeAt(sel4.X86_PDPTObject, 0, caps[3]));
    const names = [5][]const u8{ "unmap page being read", "unmap page", "unmap pt", "unmap pd", "unmap pdpt" };
    const levels = [5]usize{ 0, 0, 1, 2, 3 };
    const unmaps = [4]sel4.Label{ .X86PageUnmap, .X86PageTableUnmap, .X86PageDirectoryUnmap, .X86PDPTUnmap };

    for (names, levels, 0..) |name, level, i| {
        c.check("map pdpt", sel4.invoke(caps[3], .X86PDPTMap, &.{ base, 0 }, &.{vs}));
        c.check("map pd", sel4.invoke(caps[2], .X86PageDirectoryMap, &.{ base, 0 }, &.{vs}));
        c.check("map pt", sel4.invoke(caps[1], .X86PageTableMap, &.{ base, 0 }, &.{vs}));
        c.check("map page", sel4.invoke(caps[0], .X86PageMap, &.{ base, 0x3, 0 }, &.{vs}));
        @atomicStore(Word, &go, 0, .release);
        start(0, if (i == 0) .spin_read else .read_twice, &.{base});
        started(0);
        expect(name, sel4.invoke(caps[level], unmaps[level], &.{}, &.{}), sel4.NoError);
        @atomicStore(Word, &go, 1, .release);
        // Without a flush the worker reads on: then no fault comes.
        const t0 = rdtsc();
        var m: Msg = .{};
        while (m.badge == 0 and rdtsc() -% t0 < 40_000_000_000) m = sel4.nbRecv(slot(fault_ep));
        expectEq("fault from worker", m.badge, 0x40);
        if (m.badge != 0) c.show("fault", m);
        doSuspend(0);
        restart(0);
        run1("echo after fault", 0, .echo, &.{i});
        for (caps, unmaps) |cap, unmap| c.check("unmap the rest", sel4.invoke(cap, unmap, &.{}, &.{}));
    }
}

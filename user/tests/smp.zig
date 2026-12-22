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
const cast = libsel4.cast;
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
    /// Set another FS base before each system call, for ever, and count in
    /// `skipped` how often it is not there afterwards (races.zig).
    spin_base,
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
    switch (@as(Cmd, @fromBackingInt(cast(u64, m.info.label)))) {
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
        .spin_base => while (true) {
            const n = counter(id).*;
            const lost = asm volatile (
                \\rdfsbase %%r8
                \\movq %%rsp, %%rbx
                \\wrfsbase %[v]
                \\syscall
                \\movq %%rbx, %%rsp
                \\rdfsbase %%rax
                \\wrfsbase %%r8
                \\subq %[v], %%rax
                : [r] "={rax}" (-> Word),
                : [v] "{r12}" ((n & 0xffff) + 1 << 12),
                  [yield] "{rdx}" (@as(i64, @backingInt(sel4.Sys.SysYield))),
                : .{ .rbx = true, .rcx = true, .rdx = true, .r8 = true, .r11 = true, .memory = true });
            if (lost != 0) @as(*volatile Word, &skipped).* += 1;
            counter(id).* = n +% 1;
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

fn setup() void {
    c.check("retype remote fault ep", c.retypeAt(sel4.EndpointObject, 0, slot(fault_ep)));
    c.check("retype ntfn", c.retypeAt(sel4.NotificationObject, 0, slot(ntfn_to)));
    c.check("retype ntfn", c.retypeAt(sel4.NotificationObject, 0, slot(ntfn_back)));
    for (0..max) |i| c.check("retype remote cmd ep", c.retypeAt(sel4.EndpointObject, 0, cmdSlot(i)));
    create(0, "remote0");
    create(1, "remote1");
    create(2, "remote2");
}

pub fn run() void {
    print("== smp\n", .{});
    const n: Word = c.bi.numNodes;

    setup();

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

const base: Word = 3 << 39; // PML4 slot 3: not used elsewhere
/// A frame, page table, page directory and PDPT for it.
const caps = [4]Word{ slot(640), slot(641), slot(642), slot(643) };
const unmaps = [4]sel4.Label{ .X86PageUnmap, .X86PageTableUnmap, .X86PageDirectoryUnmap, .X86PDPTUnmap };

fn retypePaging() void {
    c.check("retype frame", c.retypeAt(sel4.X86_4K, 0, caps[0]));
    c.check("retype pt", c.retypeAt(sel4.X86_PageTableObject, 0, caps[1]));
    c.check("retype pd", c.retypeAt(sel4.X86_PageDirectoryObject, 0, caps[2]));
    c.check("retype pdpt", c.retypeAt(sel4.X86_PDPTObject, 0, caps[3]));
}

/// Map the frame at `base` in the root task's VSpace, through all levels.
fn mapAll() void {
    c.check("map pdpt", sel4.invoke(caps[3], .X86PDPTMap, &.{ base, 0 }, &.{vs}));
    c.check("map pd", sel4.invoke(caps[2], .X86PageDirectoryMap, &.{ base, 0 }, &.{vs}));
    c.check("map pt", sel4.invoke(caps[1], .X86PageTableMap, &.{ base, 0 }, &.{vs}));
    c.check("map page", sel4.invoke(caps[0], .X86PageMap, &.{ base, 0x3, 0 }, &.{vs}));
}

/// Unmap whatever is left of it.
fn unmapAll() void {
    for (caps, unmaps) |cap, unmap| c.check("unmap the rest", sel4.invoke(cap, unmap, &.{}, &.{}));
}

/// Unmap a page at each level while its translation is in another core's TLB:
/// that core's next read must fault. At the page level the other core reads
/// all the time. At the levels above, the reference kernel flushes before it
/// clears the entry, so such a reader can load the translation again and read
/// on (PLAN.md, M8 step 7); there the other core waits without reading.
fn shootdowns() void {
    retypePaging();
    const names = [5][]const u8{ "unmap page being read", "unmap page", "unmap pt", "unmap pd", "unmap pdpt" };
    const levels = [5]usize{ 0, 0, 1, 2, 3 };

    for (names, levels, 0..) |name, level, i| {
        mapAll();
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
        unmapAll();
    }
}

// ---- races (races.zig) ----

/// Checks that the reference kernel fails (PLAN.md, M8 steps 7 and 8): the
/// root task of test-races-smp, which only zeL4 runs. Nothing here depends on
/// how long anything takes: a failure is a read or a system call that went
/// wrong, counted.
pub fn races() void {
    print("== races\n", .{});
    if (c.bi.numNodes == 1) {
        print("  FAIL: needs more than one core\n", .{});
        c.failures += 1;
        return;
    }
    setup();
    expect("setaffinity", setAffinity(tcbSlot(0), 1), sel4.NoError);
    restart(0);
    run1("echo", 0, .echo, &.{1});
    retypePaging();

    // A thread on another core reads the page all the time while the root
    // task unmaps it, at each level.
    for ([4][]const u8{ "page", "pt", "pd", "pdpt" }, 0..) |name, level| {
        var bad: Word = 0;
        for (0..100) |_| {
            mapAll();
            start(0, .spin_read, &.{base});
            started(0);
            c.check("unmap", sel4.invoke(caps[level], unmaps[level], &.{}, &.{}));
            // One count may belong to a read from before the unmap.
            if (!faults(counter(0).* +% 2)) bad += 1;
            c.check("suspend reader", sel4.invoke(tcbSlot(0), .TCBSuspend, &.{}, &.{}));
            restart(0);
            unmapAll();
        }
        print("unmap {s} under a reader, 100 times: ", .{name});
        expectEq("reads after it", bad, 0);
    }

    // The same by a thread in another address space, at the levels whose
    // unmap flushes more than one page. The reader waits without reading, so
    // only a missing flush can let it read on.
    makeOther(sel4.CapInitThreadASIDPool, c.ut);
    for ([4][]const u8{ "page", "pt", "pd", "pdpt" }, 0..) |name, level| {
        // Many times: a hypervisor can flush a TLB at any moment, which
        // hides a missing flush.
        var bad: Word = 0;
        for (0..50) |_| {
            mapAll();
            @atomicStore(Word, &go, 0, .release);
            start(0, .read_twice, &.{base});
            started(0);
            if (otherInvokes(caps[level], unmaps[level]) != sel4.NoError) bad += 1;
            @atomicStore(Word, &go, 1, .release);
            if (!faults(2)) bad += 1;
            c.check("suspend reader", sel4.invoke(tcbSlot(0), .TCBSuspend, &.{}, &.{}));
            restart(0);
            unmapAll();
        }
        print("unmap {s} from another address space, 50 times: ", .{name});
        expectEq("reads after it", bad, 0);
    }

    c.check("delete other tcb", sel4.cnodeDelete(root, other_tcb, depth));
    for ([_]Word{ other_pml4, other_ep, slot(653), slot(654), slot(655), slot(656) }) |cap| {
        c.check("delete", sel4.cnodeDelete(root, cap, depth));
    }

    // Deleting the address space a thread on another core runs in.
    for ([_]bool{ false, true }) |calls| {
        for ([_]Deletion{ .vspace, .untyped, .pool }, [_][]const u8{ "vspace", "untyped", "asid pool" }) |what, name| {
            var bad: Word = 0;
            for (0..50) |_| {
                if (!deleteRunning(what, calls)) bad += 1;
            }
            print("delete {s} of a running thread{s}, 50 times: ", .{ name, if (calls) " making system calls" else "" });
            expectEq("ran on after it", bad, 0);
        }
    }

    var kept: Word = 0;
    for (0..50) |_| {
        if (!unmapAfterCall()) kept += 1;
    }
    print("unmap a page in an address space entered by a call, 50 times: ", .{});
    expectEq("reads after it", kept, 0);

    // Stalls of a thread that sets its FS base and enters the kernel, with
    // threads on the remaining cores keeping the kernel lock busy.
    for (1..max) |i| if (i + 1 < c.bi.numNodes) {
        c.check("setaffinity", setAffinity(tcbSlot(i), i + 1));
        restart(i);
        start(i, .spin_syscall, &.{sel4.capIdentify(cmdSlot(i))});
        started(i);
    };
    skipped = 0;
    start(0, .spin_base, &.{});
    started(0);
    for (0..20000) |_| {
        c.check("suspend", sel4.invoke(tcbSlot(0), .TCBSuspend, &.{}, &.{}));
        c.check("resume", sel4.invoke(tcbSlot(0), .TCBResume, &.{}, &.{}));
    }
    expectTrue("the thread runs", moves(0));
    doSuspend(0);
    expectEq("lost FS bases in 20000 stalls", @as(*volatile Word, &skipped).*, 0);
}

/// Whether worker 0 faults before its counter reaches `limit`.
fn faults(limit: Word) bool {
    return faultsBefore(counter(0), limit);
}

/// Whether a fault arrives before `count` reaches `limit`.
fn faultsBefore(count: *volatile Word, limit: Word) bool {
    const t0 = rdtsc();
    while (rdtsc() -% t0 < 40_000_000_000) {
        const m = sel4.nbRecv(slot(fault_ep));
        if (m.badge != 0) return true;
        if (limit <= count.*) return false;
        std.atomic.spinLoopHint();
    }
    return false;
}

const other_tcb = slot(650);
const other_pml4 = slot(651);
const other_ep = slot(652);

/// The only page in the other address space. Makes the system call its
/// registers hold, sends the reply's tag to the endpoint r13 and spins.
export fn zel4_other_entry() align(4096) callconv(.naked) noreturn {
    asm volatile (
        \\movq %rsp, %rbx
        \\syscall
        \\movq %rsi, %r10
        \\movq %r13, %rdi
        \\movq %rbp, %rsi
        \\movq %r14, %rdx
        \\syscall
        \\1: pause
        \\jmp 1b
        // zel4_other_spin: count at rdi for ever.
        \\.global zel4_other_spin
        \\zel4_other_spin:
        \\incq (%rdi)
        \\jmp zel4_other_spin
        // zel4_other_calls: the same with a system call (rdx) each time.
        \\.global zel4_other_calls
        \\zel4_other_calls:
        \\incq (%rdi)
        \\syscall
        \\jmp zel4_other_calls
        // zel4_other_reads: a system call, then read at r12 and count at r13
        // for ever.
        \\.global zel4_other_reads
        \\zel4_other_reads:
        \\syscall
        \\1: movq (%r12), %rax
        \\incq (%r13)
        \\jmp 1b
    );
}
extern const zel4_other_spin: u8;
extern const zel4_other_calls: u8;
extern const zel4_other_reads: u8;

/// What deleteRunning deletes.
const Deletion = enum {
    /// The PML4's capabilities, the thread's own first.
    vspace,
    /// Its untyped's children: the thread's own capability is the last, and
    /// still in place when the address space goes.
    untyped,
    /// The ASID pool.
    pool,
};

/// Delete the address space, or its ASID pool, of a thread that runs on
/// another core: it must not run on there once the deletion returns. With
/// `calls` it makes system calls, so that it is often waiting for the kernel
/// lock when its address space goes.
fn deleteRunning(what: Deletion, calls: bool) bool {
    const pool = what == .pool;
    const pool_ut = slot(660);
    const pool_cap = slot(661);
    const code = @intFromPtr(&zel4_other_entry);
    // In the other address space the counter's frame is in the code's page
    // table, at an address its code does not use.
    const there = (code & ~@as(Word, 0x1fffff)) + 0x1ff000;
    const copy = slot(662);
    if (pool) {
        c.check("retype pool untyped", c.retypeAt(sel4.UntypedObject, 12, pool_ut));
        c.check("make pool", sel4.invoke(sel4.CapASIDControl, .X86ASIDControlMakePool, &.{ pool_cap, depth }, &.{ pool_ut, root }));
    }
    if (what == .untyped) c.check("retype pml4 untyped", c.retypeAt(sel4.UntypedObject, 12, pool_ut));
    makeOther(if (pool) pool_cap else sel4.CapInitThreadASIDPool, if (what == .untyped) pool_ut else c.ut);
    mapAll();
    const count: *volatile Word = @ptrFromInt(base);
    count.* = 0;
    c.check("copy counter frame", sel4.cnodeCopy(root, copy, depth, root, caps[0], depth, sel4.AllRights));
    c.check("map counter", sel4.invoke(copy, .X86PageMap, &.{ there, 0x3, 0 }, &.{other_pml4}));
    c.check("move other", setAffinity(other_tcb, 1));
    var regs: [20]Word = @splat(0);
    regs[0] = @intFromPtr(if (calls) &zel4_other_calls else &zel4_other_spin); // rip
    regs[6] = @bitCast(@as(i64, @backingInt(sel4.Sys.SysYield))); // rdx
    regs[8] = there; // rdi
    c.check("start other", w.writeRegisters(other_tcb, true, &regs));
    const t0 = rdtsc();
    while (count.* == 0 and rdtsc() -% t0 < 40_000_000_000) std.atomic.spinLoopHint();
    const ran = count.* != 0;

    switch (what) {
        .vspace => {
            c.check("revoke pml4", sel4.cnodeRevoke(root, other_pml4, depth));
            c.check("delete pml4", sel4.cnodeDelete(root, other_pml4, depth));
        },
        .untyped, .pool => c.check("revoke untyped", sel4.cnodeRevoke(root, pool_ut, depth)),
    }
    const ok = ran and faultsBefore(count, count.* +% 2);

    c.check("delete other tcb", sel4.cnodeDelete(root, other_tcb, depth));
    unmapAll();
    for ([_]Word{ other_pml4, other_ep, slot(653), slot(654), slot(655), slot(656), copy, pool_ut }) |cap| {
        c.check("delete", sel4.cnodeDelete(root, cap, depth));
    }
    return ok;
}

var data_page: [4096]u8 align(4096) = @splat(0);

/// Unmap a page that a thread on another core reads, after an IPC switched
/// that core to its address space. While the thread waited, its core left
/// the set of cores that may hold translations of that address space
/// (tlb_bitmap), so the switch, which the fastpath makes, must put it back.
fn unmapAfterCall() bool {
    const code = @intFromPtr(&zel4_other_entry);
    const there = (code & ~@as(Word, 0x1fffff)) + 0x1ff000;
    const copy = slot(662);
    const data = slot(663);
    const pd2 = slot(664);
    makeOther(sel4.CapInitThreadASIDPool, c.ut);
    mapAll();
    const count: *volatile Word = @ptrFromInt(base);
    count.* = 0;
    c.check("copy counter frame", sel4.cnodeCopy(root, copy, depth, root, caps[0], depth, sel4.AllRights));
    c.check("map counter", sel4.invoke(copy, .X86PageMap, &.{ there, 0x3, 0 }, &.{other_pml4}));
    c.check("copy data frame", sel4.cnodeCopy(root, data, depth, root, w.frameCap(@intFromPtr(&data_page)), depth, sel4.AllRights));
    c.check("map data", sel4.invoke(data, .X86PageMap, &.{ there - 0x1000, 0x3, 0 }, &.{other_pml4}));
    c.check("retype pd2", c.retypeAt(sel4.X86_PageDirectoryObject, 0, pd2));
    c.check("map pd2", sel4.invoke(pd2, .X86PageDirectoryMap, &.{ code + (1 << 30), 0 }, &.{other_pml4}));
    c.check("move other", setAffinity(other_tcb, 1));
    var regs: [20]Word = @splat(0);
    regs[0] = @intFromPtr(&zel4_other_reads); // rip
    regs[6] = @bitCast(@as(i64, @backingInt(sel4.Sys.SysRecv))); // rdx
    regs[8] = other_ep; // rdi
    regs[14] = there - 0x1000; // r12
    regs[15] = there; // r13
    c.check("start other", w.writeRegisters(other_tcb, true, &regs));
    // Worker 0, on the same core with the same priority, answers after it has
    // run, so it waits by then.
    _ = sel4.call(cmdSlot(0), @backingInt(Cmd.echo), &.{}, &.{});
    // Flushes the whole address space, on core 1 too, which is not in it.
    c.check("unmap pd2", sel4.invoke(pd2, .X86PageDirectoryUnmap, &.{}, &.{}));
    start(0, .call, &.{ other_ep, 1 });
    const t0 = rdtsc();
    while (count.* == 0 and rdtsc() -% t0 < 40_000_000_000) std.atomic.spinLoopHint();
    const ran = count.* != 0;
    c.check("unmap data", sel4.invoke(data, .X86PageUnmap, &.{}, &.{}));
    const ok = ran and faultsBefore(count, count.* +% 2);

    c.check("suspend caller", sel4.invoke(tcbSlot(0), .TCBSuspend, &.{}, &.{}));
    restart(0);
    c.check("delete other tcb", sel4.cnodeDelete(root, other_tcb, depth));
    unmapAll();
    for ([_]Word{ other_pml4, other_ep, slot(653), slot(654), slot(655), slot(656), copy, data, pd2 }) |cap| {
        c.check("delete", sel4.cnodeDelete(root, cap, depth));
    }
    return ok;
}

/// A thread on the root task's core, below it, in an address space with
/// nothing but zel4_other_entry's page.
fn makeOther(asid_pool: Word, pml4_ut: Word) void {
    const code = @intFromPtr(&zel4_other_entry);
    const frame = slot(653);
    c.check("retype pml4", sel4.untypedRetype(pml4_ut, sel4.X64_PML4Object, 0, root, 0, 0, other_pml4, 1));
    c.check("assign asid", sel4.invoke(asid_pool, .X86ASIDPoolAssign, &.{}, &.{other_pml4}));
    c.check("retype pdpt", c.retypeAt(sel4.X86_PDPTObject, 0, slot(654)));
    c.check("retype pd", c.retypeAt(sel4.X86_PageDirectoryObject, 0, slot(655)));
    c.check("retype pt", c.retypeAt(sel4.X86_PageTableObject, 0, slot(656)));
    c.check("map pdpt", sel4.invoke(slot(654), .X86PDPTMap, &.{ code, 0 }, &.{other_pml4}));
    c.check("map pd", sel4.invoke(slot(655), .X86PageDirectoryMap, &.{ code, 0 }, &.{other_pml4}));
    c.check("map pt", sel4.invoke(slot(656), .X86PageTableMap, &.{ code, 0 }, &.{other_pml4}));
    c.check("copy code frame", sel4.cnodeCopy(root, frame, depth, root, w.frameCap(code), depth, sel4.AllRights));
    c.check("map code frame", sel4.invoke(frame, .X86PageMap, &.{ code, 0x2, 0 }, &.{other_pml4}));
    c.check("retype ep", c.retypeAt(sel4.EndpointObject, 0, other_ep));
    c.check("retype tcb", c.retypeAt(sel4.TCBObject, 0, other_tcb));
    c.check("configure other", sel4.tcbConfigure(other_tcb, faultSlot(0), root, other_pml4, 0, 0));
    c.check("set other priority", w.setPriority(other_tcb, self, w.prio));
}

/// Have that thread invoke `cap`, without arguments; the reply's label.
fn otherInvokes(cap: Word, label: sel4.Label) Word {
    c.check("suspend other", sel4.invoke(other_tcb, .TCBSuspend, &.{}, &.{}));
    var regs: [20]Word = @splat(0);
    regs[0] = @intFromPtr(&zel4_other_entry); // rip
    regs[6] = @bitCast(@as(i64, @backingInt(sel4.Sys.SysCall))); // rdx
    regs[7] = @bitCast(sel4.MessageInfo{ .label = @truncate(@backingInt(label)) }); // rsi
    regs[8] = cap; // rdi
    regs[9] = @bitCast(sel4.MessageInfo{ .length = 1 }); // rbp
    regs[15] = other_ep; // r13
    regs[16] = @bitCast(@as(i64, @backingInt(sel4.Sys.SysSend))); // r14
    c.check("start other", w.writeRegisters(other_tcb, true, &regs));
    const reply: sel4.MessageInfo = @bitCast(sel4.recv(other_ep).mr[0]);
    return reply.label;
}

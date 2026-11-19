// SPDX-License-Identifier: GPL-2.0-only
//
// The scheduler. Ported from seL4 src/kernel/thread.c and
// include/kernel/thread.h (non-MCS):
//   Copyright 2014, General Dynamics C4 Systems
//
// M3 scope: scheduling, thread switch and timer ticks. IPC transfer,
// suspend/restart and fault delivery come with M4.

const std = @import("std");
const config = @import("config");
const t = @import("../types.zig");
const sel4 = @import("../api/sel4.zig");
const st = @import("../object/structures.zig");
const tcbq = @import("../object/tcb.zig");
const ks = @import("../model/statedata.zig");
const fpu = @import("../machine/fpu.zig");
const arch = @import("../arch/x86/kernel/thread.zig");

const tcb_t = st.tcb_t;

pub inline fn isRunnable(thread: *const tcb_t) bool {
    const ts = thread.tcbState.get_tsType();
    return ts == st.ThreadState_Running or ts == st.ThreadState_Restart or
        (config.vtx and ts == st.ThreadState_RunningVM);
}

/// Without MCS every runnable thread is schedulable.
pub inline fn isSchedulable(thread: *const tcb_t) bool {
    return isRunnable(thread);
}

pub inline fn isBlocked(thread: *const tcb_t) bool {
    return switch (thread.tcbState.get_tsType()) {
        st.ThreadState_BlockedOnReceive,
        st.ThreadState_BlockedOnSend,
        st.ThreadState_BlockedOnNotification,
        st.ThreadState_BlockedOnReply,
        => true,
        else => false,
    };
}

pub fn getHighestPrio(dom: t.word_t) st.prio_t {
    std.debug.assert(ks.ksReadyQueuesL1Bitmap[dom] != 0);
    const l1index = t.seL4_WordBits - 1 - @clz(ks.ksReadyQueuesL1Bitmap[dom]);
    const l1index_inverted = tcbq.invert_l1index(l1index);
    std.debug.assert(ks.ksReadyQueuesL2Bitmap[dom][l1index_inverted] != 0);
    const l2index = t.seL4_WordBits - 1 - @clz(ks.ksReadyQueuesL2Bitmap[dom][l1index_inverted]);
    return tcbq.l1index_to_prio(l1index) | l2index;
}

pub fn isHighestPrio(dom: t.word_t, prio: st.prio_t) bool {
    return ks.ksReadyQueuesL1Bitmap[dom] == 0 or prio >= getHighestPrio(dom);
}

/// The pending scheduler action as a TCB (only when it names one).
inline fn schedulerActionTcb() *tcb_t {
    return st.TCB_PTR(ks.ksSchedulerAction);
}

pub fn configureIdleThread(tcb: *tcb_t) void {
    tcb.tcbFlags = sel4.seL4_TCBFlag_fpuDisabled;
    arch.Arch_configureIdleThread(tcb);
    setThreadState(tcb, st.ThreadState_IdleThreadState);
}

pub fn activateThread() void {
    const cur = ks.ksCurThread;
    switch (cur.tcbState.get_tsType()) {
        st.ThreadState_Running => {},
        st.ThreadState_Restart => {
            const pc = arch.getRestartPC(cur);
            arch.setNextPC(cur, pc);
            setThreadState(cur, st.ThreadState_Running);
        },
        st.ThreadState_IdleThreadState => arch.Arch_activateIdleThread(cur),
        else => @panic("Current thread is blocked"),
    }
}

fn prepareNextDomain() void {
    arch.Arch_prepareNextDomain();
    // Save FPU state now to avoid touching cross-domain state later.
    if (config.have_fpu) fpu.switchLocalFpuOwner(null);
}

fn nextDomain() void {
    ks.ksDomScheduleIdx += 1;
    if (ks.dschedule_is_end_marker(ks.ksDomScheduleIdx)) {
        ks.ksDomScheduleIdx = ks.ksDomScheduleStart;
    }
    ks.ksWorkUnitsCompleted = 0;
    ks.ksCurDomain = ks.dschedule_domain(ks.ksDomSchedule[ks.ksDomScheduleIdx]);
    ks.ksDomainTime = ks.dschedule_duration(ks.ksDomSchedule[ks.ksDomScheduleIdx]);
}

fn scheduleChooseNewThread() void {
    if (ks.ksDomainTime == 0) {
        prepareNextDomain();
        nextDomain();
    }
    chooseThread();
}

pub fn schedule() void {
    if (ks.ksSchedulerAction != ks.SchedulerAction_ResumeCurrentThread) {
        var was_runnable: bool = undefined;
        if (isSchedulable(ks.ksCurThread)) {
            was_runnable = true;
            tcbq.tcbSchedEnqueue(ks.ksCurThread);
        } else {
            was_runnable = false;
        }

        if (ks.ksSchedulerAction == ks.SchedulerAction_ChooseNewThread) {
            scheduleChooseNewThread();
        } else {
            const candidate = schedulerActionTcb();
            std.debug.assert(isSchedulable(candidate));
            // Avoid checking the bitmap when ksCurThread has higher
            // priority, to match the fastpath. Don't look at ksCurThread's
            // priority when it is idle, to respect information flow in
            // non-fastpath cases.
            const fastfail = ks.ksCurThread == ks.ksIdleThread or
                candidate.tcbPriority < ks.ksCurThread.tcbPriority;
            if (fastfail and !isHighestPrio(ks.ksCurDomain, candidate.tcbPriority)) {
                tcbq.tcbSchedEnqueue(candidate);
                // we can't, need to reschedule
                ks.ksSchedulerAction = ks.SchedulerAction_ChooseNewThread;
                scheduleChooseNewThread();
            } else if (was_runnable and candidate.tcbPriority == ks.ksCurThread.tcbPriority) {
                // Append the candidate to the end of the queue, so that the
                // current thread, enqueued at the start, is picked.
                tcbq.tcbSchedAppend(candidate);
                ks.ksSchedulerAction = ks.SchedulerAction_ChooseNewThread;
                scheduleChooseNewThread();
            } else {
                std.debug.assert(candidate != ks.ksCurThread);
                switchToThread(candidate);
            }
        }
    }
    ks.ksSchedulerAction = ks.SchedulerAction_ResumeCurrentThread;
}

pub fn chooseThread() void {
    const dom: t.word_t = if (ks.numDomains > 1) ks.ksCurDomain else 0;
    if (ks.ksReadyQueuesL1Bitmap[dom] != 0) {
        const prio = getHighestPrio(dom);
        const thread = ks.ksReadyQueues[tcbq.ready_queues_index(dom, prio)].head.?;
        std.debug.assert(isSchedulable(thread));
        switchToThread(thread);
    } else {
        switchToIdleThread();
    }
}

pub fn switchToThread(thread: *tcb_t) void {
    arch.Arch_switchToThread(thread);
    if (config.have_fpu) fpu.lazyFPURestore(thread);
    tcbq.tcbSchedDequeue(thread);
    ks.ksCurThread = thread;
}

pub fn switchToIdleThread() void {
    arch.Arch_switchToIdleThread();
    ks.ksCurThread = ks.ksIdleThread;
}

pub fn setMCPriority(tptr: *tcb_t, mcp: st.prio_t) void {
    tptr.tcbMCP = mcp;
}

/// Note that this thread will possibly continue at the end of this kernel
/// entry. Do not queue it yet: it waits in ksSchedulerAction, on which the
/// scheduler acts.
pub fn possibleSwitchTo(target: *tcb_t) void {
    if (ks.ksCurDomain != target.tcbDomain) {
        tcbq.tcbSchedEnqueue(target);
    } else if (ks.ksSchedulerAction != ks.SchedulerAction_ResumeCurrentThread) {
        // Too many threads want special treatment, use regular queues.
        rescheduleRequired();
        tcbq.tcbSchedEnqueue(target);
    } else {
        ks.ksSchedulerAction = st.TCB_REF(target);
    }
}

pub fn setThreadState(tptr: *tcb_t, ts: t.word_t) void {
    tptr.tcbState.ptr_set_tsType(ts);
    scheduleTCB(tptr);
}

pub fn scheduleTCB(tptr: *tcb_t) void {
    if (tptr == ks.ksCurThread and
        ks.ksSchedulerAction == ks.SchedulerAction_ResumeCurrentThread and
        !isSchedulable(tptr))
    {
        // Short-cut rescheduleRequired(): we know what the action is.
        ks.ksSchedulerAction = ks.SchedulerAction_ChooseNewThread;
    }
}

pub fn timerTick() void {
    const cur = ks.ksCurThread;
    const ts = cur.tcbState.get_tsType();
    if (ts == st.ThreadState_Running or (config.vtx and ts == st.ThreadState_RunningVM)) {
        if (cur.tcbTimeSlice > 1) {
            cur.tcbTimeSlice -= 1;
        } else {
            cur.tcbTimeSlice = config.time_slice;
            tcbq.tcbSchedAppend(cur);
            rescheduleRequired();
        }
    }
    if (ks.numDomains > 1) {
        ks.ksDomainTime -= 1;
        if (ks.ksDomainTime == 0) rescheduleRequired();
    }
}

pub fn rescheduleRequired() void {
    if (ks.ksSchedulerAction != ks.SchedulerAction_ResumeCurrentThread and
        ks.ksSchedulerAction != ks.SchedulerAction_ChooseNewThread)
    {
        tcbq.tcbSchedEnqueue(schedulerActionTcb());
    }
    ks.ksSchedulerAction = ks.SchedulerAction_ChooseNewThread;
}

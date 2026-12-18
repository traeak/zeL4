// SPDX-License-Identifier: GPL-2.0-only
//
// Threads: scheduling, IPC transfer, suspend/restart. Ported from seL4 src/kernel/thread.c and
// include/kernel/thread.h (non-MCS):
//   Copyright 2014, General Dynamics C4 Systems
//
// Fault delivery itself is in faulthandler.zig.

const std = @import("std");
const config = @import("config");
const s = @import("structures");
const t = @import("../types.zig");
const sel4 = @import("../api/sel4.zig");
const f = @import("../api/failures.zig");
const faults = @import("../api/faults.zig");
const st = @import("../object/structures.zig");
const tcbq = @import("../object/tcb.zig");
const cnode = @import("../object/cnode.zig");
const objecttype = @import("../object/objecttype.zig");
const endpoint = @import("../object/endpoint.zig");
const ks = @import("../model/statedata.zig");
const fpu = @import("../machine/fpu.zig");
const arch = @import("../arch/x86/kernel/thread.zig");
const sd = @import("../arch/x86/model/statedata.zig");
const vspace = @import("../arch/x86/kernel/vspace.zig");
const ipi = @import("../smp/ipi.zig");

const tcb_t = st.tcb_t;
const word_t = t.word_t;
const seL4_MessageInfo_t = @import("shared_types").seL4_MessageInfo_t;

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

pub inline fn isStopped(thread: *const tcb_t) bool {
    return switch (thread.tcbState.get_tsType()) {
        st.ThreadState_Inactive,
        st.ThreadState_BlockedOnReceive,
        st.ThreadState_BlockedOnSend,
        st.ThreadState_BlockedOnNotification,
        st.ThreadState_BlockedOnReply,
        => true,
        else => false,
    };
}

/// Update a thread's FaultIP to match its NextIP: the thread has completed
/// its fault, so if it is restarted it does not cause the fault again.
pub inline fn updateRestartPC(tcb: *tcb_t) void {
    sd.setRegister(tcb, sd.FaultIP, sd.getRegister(tcb, sd.NextIP));
}

pub fn getHighestPrio(dom: t.word_t) st.prio_t {
    std.debug.assert(ks.NODE_STATE().ksReadyQueuesL1Bitmap[dom] != 0);
    const l1index = t.seL4_WordBits - 1 - @clz(ks.NODE_STATE().ksReadyQueuesL1Bitmap[dom]);
    const l1index_inverted = tcbq.invert_l1index(l1index);
    std.debug.assert(ks.NODE_STATE().ksReadyQueuesL2Bitmap[dom][l1index_inverted] != 0);
    const l2index = t.seL4_WordBits - 1 - @clz(ks.NODE_STATE().ksReadyQueuesL2Bitmap[dom][l1index_inverted]);
    return tcbq.l1index_to_prio(l1index) | l2index;
}

pub fn isHighestPrio(dom: t.word_t, prio: st.prio_t) bool {
    return ks.NODE_STATE().ksReadyQueuesL1Bitmap[dom] == 0 or getHighestPrio(dom) <= prio;
}

/// The pending scheduler action as a TCB (only when it names one).
inline fn schedulerActionTcb() *tcb_t {
    return st.TCB_PTR(ks.NODE_STATE().ksSchedulerAction);
}

pub fn configureIdleThread(tcb: *tcb_t) void {
    tcb.tcbFlags = sel4.seL4_TCBFlag_fpuDisabled;
    arch.Arch_configureIdleThread(tcb);
    setThreadState(tcb, st.ThreadState_IdleThreadState);
}

pub fn activateThread() void {
    const cur = ks.NODE_STATE().ksCurThread;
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

/// `suspend` is a Zig keyword, hence the quoted name.
pub fn @"suspend"(target: *tcb_t) void {
    endpoint.cancelIPC(target);
    if (target.tcbState.get_tsType() == st.ThreadState_Running) {
        // Whilst running, the thread's restart PC may be stale. We don't know
        // which state it moves to after becoming inactive, so update it to
        // make it run at the right address whether restarted or resumed.
        updateRestartPC(target);
    }
    tcbq.tcbSchedDequeue(target);
    setThreadState(target, st.ThreadState_Inactive);
}

pub fn restart(target: *tcb_t) void {
    if (isStopped(target)) {
        endpoint.cancelIPC(target);
        cnode.setupReplyMaster(target);
        setThreadState(target, st.ThreadState_Restart);
        tcbq.SCHED_ENQUEUE(target);
        possibleSwitchTo(target);
    }
}

pub fn doIPCTransfer(sender: *tcb_t, ep: ?*s.endpoint_t, badge: word_t, grant: bool, receiver: *tcb_t) void {
    const receiveBuffer = vspace.lookupIPCBuffer(true, receiver);

    if (sender.tcbFault.get_seL4_FaultType() == .NullFault) {
        const sendBuffer = vspace.lookupIPCBuffer(false, sender);
        doNormalTransfer(sender, sendBuffer, ep, badge, grant, receiver, receiveBuffer);
    } else {
        doFaultTransfer(badge, sender, receiver, receiveBuffer);
    }
}

pub fn doReplyTransfer(sender: *tcb_t, receiver: *tcb_t, slot: *st.cte_t, grant: bool) void {
    std.debug.assert(receiver.tcbState.get_tsType() == st.ThreadState_BlockedOnReply);

    if (receiver.tcbFault.get_seL4_FaultType() == .NullFault) {
        doIPCTransfer(sender, null, 0, grant, receiver);
        cnode.cteDeleteOne(slot);
        setThreadState(receiver, st.ThreadState_Running);
        possibleSwitchTo(receiver);
    } else {
        cnode.cteDeleteOne(slot);
        const restart_ = faults.handleFaultReply(receiver, sender);
        receiver.tcbFault = s.seL4_Fault_t.NullFault_new();
        if (restart_) {
            setThreadState(receiver, st.ThreadState_Restart);
            possibleSwitchTo(receiver);
        } else {
            setThreadState(receiver, st.ThreadState_Inactive);
        }
    }
}

pub fn doNormalTransfer(sender: *tcb_t, sendBuffer: ?[*]word_t, ep: ?*s.endpoint_t, badge: word_t, canGrant: bool, receiver: *tcb_t, receiveBuffer: ?[*]word_t) void {
    var tag = sel4.messageInfoFromWord(sd.getRegister(sender, sd.msgInfoRegister));

    if (canGrant) {
        const status = tcbq.lookupExtraCaps(sender, sendBuffer, tag);
        if (status != .EXCEPTION_NONE) {
            tcbq.current_extra_caps.excaprefs[0] = null;
        }
    } else {
        tcbq.current_extra_caps.excaprefs[0] = null;
    }

    const msgTransferred = tcbq.copyMRs(sender, sendBuffer, receiver, receiveBuffer, tag.get_length());

    tag = transferCaps(tag, ep, receiver, receiveBuffer);

    tag = tag.set_length(msgTransferred);
    sd.setRegister(receiver, sd.msgInfoRegister, sel4.wordFromMessageInfo(tag));
    sd.setRegister(receiver, sd.badgeRegister, badge);
}

pub fn doFaultTransfer(badge: word_t, sender: *tcb_t, receiver: *tcb_t, receiverIPCBuffer: ?[*]word_t) void {
    const sent = faults.setMRs_fault(sender, receiver, receiverIPCBuffer);
    const msgInfo = seL4_MessageInfo_t.new(@backingInt(sender.tcbFault.get_seL4_FaultType()), 0, 0, sent);
    sd.setRegister(receiver, sd.msgInfoRegister, sel4.wordFromMessageInfo(msgInfo));
    sd.setRegister(receiver, sd.badgeRegister, badge);
}

/// Like getReceiveSlots, this is specialised for single-cap transfer.
fn transferCaps(info_in: seL4_MessageInfo_t, ep: ?*s.endpoint_t, receiver: *tcb_t, receiveBuffer_in: ?[*]word_t) seL4_MessageInfo_t {
    const excaprefs = &tcbq.current_extra_caps.excaprefs;

    var info = info_in.set_extraCaps(0);
    info = info.set_capsUnwrapped(0);

    if (excaprefs[0] == null or receiveBuffer_in == null) {
        return info;
    }
    const receiveBuffer = receiveBuffer_in.?;

    var destSlot = cnode.getReceiveSlots(receiver, receiveBuffer);

    var i: word_t = 0;
    while (i < sel4.seL4_MsgMaxExtraCaps and excaprefs[i] != null) : (i += 1) {
        const slot = excaprefs[i].?;
        const cap = slot.cap;

        if (cap.get_capType() == .endpoint_cap and
            cap.endpoint_cap_get_capEPPtr() == @intFromPtr(ep))
        {
            // If this is a cap to the endpoint on which the message was
            // sent, only transfer the badge, not the cap.
            tcbq.setExtraBadge(receiveBuffer, cap.endpoint_cap_get_capEPBadge(), i);

            info = info.set_capsUnwrapped(info.get_capsUnwrapped() | t.BIT(i));
        } else {
            if (destSlot == null) break;

            const dc_ret = objecttype.deriveCap(slot, cap);

            if (dc_ret.status != .EXCEPTION_NONE) break;
            if (dc_ret.cap.get_capType() == .null_cap) break;

            cnode.cteInsert(dc_ret.cap, slot, destSlot.?);

            destSlot = null;
        }
    }

    return info.set_extraCaps(i);
}

pub fn doNBRecvFailedTransfer(thread: *tcb_t) void {
    // Set the badge register to 0 to indicate there was no message
    sd.setRegister(thread, sd.badgeRegister, 0);
}

pub fn prepareSetDomain(tptr: *tcb_t, dom: st.dom_t) void {
    if (ks.ksCurDomain != dom) {
        arch.Arch_prepareSetDomain(tptr, dom);
        // Save FPU state now to avoid touching cross-domain state later
        if (config.have_fpu) fpu.fpuRelease(tptr);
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
    if (ks.NODE_STATE().ksSchedulerAction != ks.SchedulerAction_ResumeCurrentThread) {
        var was_runnable: bool = undefined;
        if (isSchedulable(ks.NODE_STATE().ksCurThread)) {
            was_runnable = true;
            tcbq.tcbSchedEnqueue(ks.NODE_STATE().ksCurThread);
        } else {
            was_runnable = false;
        }

        if (ks.NODE_STATE().ksSchedulerAction == ks.SchedulerAction_ChooseNewThread) {
            scheduleChooseNewThread();
        } else {
            const candidate = schedulerActionTcb();
            std.debug.assert(isSchedulable(candidate));
            // Avoid checking the bitmap when ksCurThread has higher
            // priority, to match the fastpath. Don't look at ksCurThread's
            // priority when it is idle, to respect information flow in
            // non-fastpath cases.
            const fastfail = ks.NODE_STATE().ksCurThread == ks.NODE_STATE().ksIdleThread or
                candidate.tcbPriority < ks.NODE_STATE().ksCurThread.tcbPriority;
            if (fastfail and !isHighestPrio(ks.ksCurDomain, candidate.tcbPriority)) {
                tcbq.SCHED_ENQUEUE(candidate);
                // we can't, need to reschedule
                ks.NODE_STATE().ksSchedulerAction = ks.SchedulerAction_ChooseNewThread;
                scheduleChooseNewThread();
            } else if (was_runnable and candidate.tcbPriority == ks.NODE_STATE().ksCurThread.tcbPriority) {
                // Append the candidate to the end of the queue, so that the
                // current thread, enqueued at the start, is picked.
                tcbq.SCHED_APPEND(candidate);
                ks.NODE_STATE().ksSchedulerAction = ks.SchedulerAction_ChooseNewThread;
                scheduleChooseNewThread();
            } else {
                std.debug.assert(candidate != ks.NODE_STATE().ksCurThread);
                switchToThread(candidate);
            }
        }
    }
    ks.NODE_STATE().ksSchedulerAction = ks.SchedulerAction_ResumeCurrentThread;
    if (config.enable_smp_support) {
        ipi.doMaskReschedule(sd.ARCH_NODE_STATE().ipiReschedulePending);
        sd.ARCH_NODE_STATE().ipiReschedulePending = 0;
    }
}

pub fn chooseThread() void {
    const dom: t.word_t = if (1 < ks.numDomains) ks.ksCurDomain else 0;
    if (ks.NODE_STATE().ksReadyQueuesL1Bitmap[dom] != 0) {
        const prio = getHighestPrio(dom);
        const thread = ks.NODE_STATE().ksReadyQueues[tcbq.ready_queues_index(dom, prio)].head.?;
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
    ks.NODE_STATE().ksCurThread = thread;
}

pub fn switchToIdleThread() void {
    arch.Arch_switchToIdleThread();
    ks.NODE_STATE().ksCurThread = ks.NODE_STATE().ksIdleThread;
}

pub fn setDomain(tptr: *tcb_t, dom: st.dom_t) void {
    tcbq.tcbSchedDequeue(tptr);
    tptr.tcbDomain = dom;
    if (isSchedulable(tptr)) {
        tcbq.SCHED_ENQUEUE(tptr);
    }
    if (tptr == ks.NODE_STATE().ksCurThread) {
        rescheduleRequired();
    }
}

pub fn setMCPriority(tptr: *tcb_t, mcp: st.prio_t) void {
    tptr.tcbMCP = mcp;
}

pub fn setPriority(tptr: *tcb_t, prio: st.prio_t) void {
    tcbq.tcbSchedDequeue(tptr);
    tptr.tcbPriority = prio;
    if (isRunnable(tptr)) {
        if (tptr == ks.NODE_STATE().ksCurThread) {
            rescheduleRequired();
        } else {
            possibleSwitchTo(tptr);
        }
    }
}

/// Note that this thread will possibly continue at the end of this kernel
/// entry. Do not queue it yet: it waits in ksSchedulerAction, on which the
/// scheduler acts.
pub fn possibleSwitchTo(target: *tcb_t) void {
    if (ks.ksCurDomain != target.tcbDomain or
        (config.enable_smp_support and st.tcbNode(target) != ks.CURRENT_CPU_INDEX()))
    {
        tcbq.SCHED_ENQUEUE(target);
    } else if (ks.NODE_STATE().ksSchedulerAction != ks.SchedulerAction_ResumeCurrentThread) {
        // Too many threads want special treatment, use regular queues.
        rescheduleRequired();
        tcbq.SCHED_ENQUEUE(target);
    } else {
        ks.NODE_STATE().ksSchedulerAction = st.TCB_REF(target);
    }
}

pub fn setThreadState(tptr: *tcb_t, ts: t.word_t) void {
    tptr.tcbState.ptr_set_tsType(ts);
    scheduleTCB(tptr);
}

pub fn scheduleTCB(tptr: *tcb_t) void {
    if (tptr == ks.NODE_STATE().ksCurThread and
        ks.NODE_STATE().ksSchedulerAction == ks.SchedulerAction_ResumeCurrentThread and
        !isSchedulable(tptr))
    {
        // Short-cut rescheduleRequired(): we know what the action is.
        ks.NODE_STATE().ksSchedulerAction = ks.SchedulerAction_ChooseNewThread;
    }
}

pub fn timerTick() void {
    const cur = ks.NODE_STATE().ksCurThread;
    const ts = cur.tcbState.get_tsType();
    if (ts == st.ThreadState_Running or (config.vtx and ts == st.ThreadState_RunningVM)) {
        if (1 < cur.tcbTimeSlice) {
            cur.tcbTimeSlice -= 1;
        } else {
            cur.tcbTimeSlice = config.time_slice;
            tcbq.tcbSchedAppend(cur);
            rescheduleRequired();
        }
    }
    if (1 < ks.numDomains) {
        ks.ksDomainTime -= 1;
        if (ks.ksDomainTime == 0) rescheduleRequired();
    }
}

pub fn rescheduleRequired() void {
    if (ks.NODE_STATE().ksSchedulerAction != ks.SchedulerAction_ResumeCurrentThread and
        ks.NODE_STATE().ksSchedulerAction != ks.SchedulerAction_ChooseNewThread)
    {
        tcbq.SCHED_ENQUEUE(schedulerActionTcb());
    }
    ks.NODE_STATE().ksSchedulerAction = ks.SchedulerAction_ChooseNewThread;
}

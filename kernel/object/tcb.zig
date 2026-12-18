// SPDX-License-Identifier: GPL-2.0-only
//
// Ported from seL4 src/object/tcb.c and include/object/tcb.h (non-MCS,
// uniprocessor, no hardware debug API):
//   Copyright 2014, General Dynamics C4 Systems

const std = @import("std");
const config = @import("config");
const s = @import("structures");
const api = @import("api");
const t = @import("../types.zig");
const sel4 = @import("../api/sel4.zig");
const f = @import("../api/failures.zig");
const faults = @import("../api/faults.zig");
const syscall = @import("../api/syscall.zig");
const st = @import("structures.zig");
const ks = @import("../model/statedata.zig");
const io = @import("../machine/io.zig");
const fpu = @import("../machine/fpu.zig");
const cnode = @import("cnode.zig");
const objecttype = @import("objecttype.zig");
const notification = @import("notification.zig");
const arch_ipi = @import("../arch/x86/smp/ipi.zig");
const smp = @import("../model/smp.zig");
const cspace = @import("../kernel/cspace.zig");
const kthread = @import("../kernel/thread.zig");
const sd = @import("../arch/x86/model/statedata.zig");
const mode = @import("../arch/x86/64/machine/registerset.zig");
const ars = @import("../arch/x86/machine/registerset.zig");
const athread = @import("../arch/x86/kernel/thread.zig");
const atcb = @import("../arch/x86/object/tcb.zig");
const vspace = @import("../arch/x86/kernel/vspace.zig");

const tcb_t = st.tcb_t;
const tcb_queue_t = st.tcb_queue_t;
const cap_t = st.cap_t;
const cte_t = st.cte_t;
const word_t = t.word_t;
const exception_t = f.exception_t;
const seL4_MessageInfo_t = @import("shared_types").seL4_MessageInfo_t;

comptime {
    if (config.kernel_mcs) @compileError("MCS is not ported");
}

const NULL_PRIO: st.prio_t = 0;

inline fn NTFN_PTR(r: word_t) *s.notification_t {
    return @ptrFromInt(r);
}

fn checkPrio(prio: st.prio_t, auth: *tcb_t) exception_t {
    const mcp = auth.tcbMCP;

    // system invariant: existing MCPs are bounded
    std.debug.assert(mcp <= sel4.seL4_MaxPrio);

    // can't assign a priority greater than our own mcp
    if (mcp < prio) {
        f.current_syscall_error.type = f.seL4_RangeError;
        f.current_syscall_error.rangeErrorMin = sel4.seL4_MinPrio;
        f.current_syscall_error.rangeErrorMax = mcp;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    return .EXCEPTION_NONE;
}

pub inline fn ready_queues_index(dom: t.word_t, prio: t.word_t) t.word_t {
    if (1 < ks.numDomains) return dom * config.num_priorities + prio;
    std.debug.assert(dom == 0);
    return prio;
}

pub inline fn prio_to_l1index(prio: t.word_t) t.word_t {
    return prio >> ks.wordRadix;
}

pub inline fn l1index_to_prio(l1index: t.word_t) t.word_t {
    return l1index << ks.wordRadix;
}

pub inline fn invert_l1index(l1index: t.word_t) t.word_t {
    const inverted = ks.L2_BITMAP_SIZE - 1 - l1index;
    std.debug.assert(inverted < ks.L2_BITMAP_SIZE);
    return inverted;
}

fn addToBitmap(cpu: t.word_t, dom: t.word_t, prio: t.word_t) void {
    const l1index = prio_to_l1index(prio);
    const l1index_inverted = invert_l1index(l1index);
    ks.NODE_STATE_ON_CORE(cpu).ksReadyQueuesL1Bitmap[dom] |= t.BIT(l1index);
    // The L1 index is inverted for the L2 lookup so that high-priority
    // threads' L2 words share a cache line with the L1 word.
    ks.NODE_STATE_ON_CORE(cpu).ksReadyQueuesL2Bitmap[dom][l1index_inverted] |= t.BIT(prio & t.MASK(ks.wordRadix));
}

fn removeFromBitmap(cpu: t.word_t, dom: t.word_t, prio: t.word_t) void {
    const l1index = prio_to_l1index(prio);
    const l1index_inverted = invert_l1index(l1index);
    ks.NODE_STATE_ON_CORE(cpu).ksReadyQueuesL2Bitmap[dom][l1index_inverted] &= ~t.BIT(prio & t.MASK(ks.wordRadix));
    if (ks.NODE_STATE_ON_CORE(cpu).ksReadyQueuesL2Bitmap[dom][l1index_inverted] == 0) {
        ks.NODE_STATE_ON_CORE(cpu).ksReadyQueuesL1Bitmap[dom] &= ~t.BIT(l1index);
    }
}

pub inline fn tcb_queue_empty(queue: tcb_queue_t) bool {
    return queue.head == null;
}

pub fn tcb_queue_prepend(queue_in: tcb_queue_t, tcb: *tcb_t) tcb_queue_t {
    var queue = queue_in;
    if (tcb_queue_empty(queue)) {
        queue.end = tcb;
    } else {
        tcb.tcbSchedNext = queue.head;
        queue.head.?.tcbSchedPrev = tcb;
    }
    queue.head = tcb;
    return queue;
}

pub fn tcb_queue_append(queue_in: tcb_queue_t, tcb: *tcb_t) tcb_queue_t {
    var queue = queue_in;
    if (tcb_queue_empty(queue)) {
        queue.head = tcb;
    } else {
        tcb.tcbSchedPrev = queue.end;
        queue.end.?.tcbSchedNext = tcb;
    }
    queue.end = tcb;
    return queue;
}

/// Insert a TCB into a queue immediately before another item in the queue
/// (the queue must initially contain at least two items).
pub inline fn tcb_queue_insert(tcb: *tcb_t, after: *tcb_t) void {
    const before = after.tcbSchedPrev;

    std.debug.assert(before != null);
    std.debug.assert(before != after);

    tcb.tcbSchedPrev = before;
    tcb.tcbSchedNext = after;

    after.tcbSchedPrev = tcb;
    before.?.tcbSchedNext = tcb;
}

pub fn tcb_queue_remove(queue_in: tcb_queue_t, tcb: *tcb_t) tcb_queue_t {
    var queue = queue_in;
    const before = tcb.tcbSchedPrev;
    const after = tcb.tcbSchedNext;
    if (queue.head == tcb and queue.end == tcb) {
        queue.head = null;
        queue.end = null;
    } else if (queue.head == tcb) {
        after.?.tcbSchedPrev = null;
        tcb.tcbSchedNext = null;
        queue.head = after;
    } else if (queue.end == tcb) {
        before.?.tcbSchedNext = null;
        tcb.tcbSchedPrev = null;
        queue.end = before;
    } else {
        before.?.tcbSchedNext = after;
        after.?.tcbSchedPrev = before;
        tcb.tcbSchedPrev = null;
        tcb.tcbSchedNext = null;
    }
    return queue;
}

/// Add a TCB to the head of its scheduler queue.
pub fn tcbSchedEnqueue(tcb: *tcb_t) void {
    if (tcb.tcbState.get_tcbQueued() == 0) {
        const dom = tcb.tcbDomain;
        const prio = tcb.tcbPriority;
        const idx = ready_queues_index(dom, prio);
        const queue = ks.NODE_STATE_ON_CORE(st.tcbNode(tcb)).ksReadyQueues[idx];
        if (tcb_queue_empty(queue)) addToBitmap(st.tcbNode(tcb), dom, prio);
        ks.NODE_STATE_ON_CORE(st.tcbNode(tcb)).ksReadyQueues[idx] = tcb_queue_prepend(queue, tcb);
        tcb.tcbState.ptr_set_tcbQueued(1);
    }
}

/// Add a TCB to the end of its scheduler queue.
pub fn tcbSchedAppend(tcb: *tcb_t) void {
    if (tcb.tcbState.get_tcbQueued() == 0) {
        const dom = tcb.tcbDomain;
        const prio = tcb.tcbPriority;
        const idx = ready_queues_index(dom, prio);
        const queue = ks.NODE_STATE_ON_CORE(st.tcbNode(tcb)).ksReadyQueues[idx];
        if (tcb_queue_empty(queue)) addToBitmap(st.tcbNode(tcb), dom, prio);
        ks.NODE_STATE_ON_CORE(st.tcbNode(tcb)).ksReadyQueues[idx] = tcb_queue_append(queue, tcb);
        tcb.tcbState.ptr_set_tcbQueued(1);
    }
}

/// Remove a TCB from its scheduler queue.
pub fn tcbSchedDequeue(tcb: *tcb_t) void {
    if (tcb.tcbState.get_tcbQueued() != 0) {
        const dom = tcb.tcbDomain;
        const prio = tcb.tcbPriority;
        const idx = ready_queues_index(dom, prio);
        const new_queue = tcb_queue_remove(ks.NODE_STATE_ON_CORE(st.tcbNode(tcb)).ksReadyQueues[idx], tcb);
        ks.NODE_STATE_ON_CORE(st.tcbNode(tcb)).ksReadyQueues[idx] = new_queue;
        tcb.tcbState.ptr_set_tcbQueued(0);
        if (tcb_queue_empty(new_queue)) removeFromBitmap(st.tcbNode(tcb), dom, prio);
    }
}

/// SCHED_ENQUEUE: for a thread that may belong to another node.
pub inline fn SCHED_ENQUEUE(tcb: *tcb_t) void {
    tcbSchedEnqueue(tcb);
    if (config.enable_smp_support) remoteQueueUpdate(tcb);
}

/// SCHED_APPEND, like SCHED_ENQUEUE.
pub inline fn SCHED_APPEND(tcb: *tcb_t) void {
    tcbSchedAppend(tcb);
    if (config.enable_smp_support) remoteQueueUpdate(tcb);
}

/// Prepend a TCB to the debug list of its node's TCBs.
pub fn tcbDebugAppend(tcb: *tcb_t) void {
    const debug_tcb = st.TCB_PTR_DEBUG_PTR(tcb);
    debug_tcb.tcbDebugPrev = null;
    debug_tcb.tcbDebugNext = ks.NODE_STATE_ON_CORE(st.tcbNode(tcb)).ksDebugTCBs;
    if (ks.NODE_STATE_ON_CORE(st.tcbNode(tcb)).ksDebugTCBs) |head| st.TCB_PTR_DEBUG_PTR(head).tcbDebugPrev = tcb;
    ks.NODE_STATE_ON_CORE(st.tcbNode(tcb)).ksDebugTCBs = tcb;
}

pub fn tcbDebugRemove(tcb: *tcb_t) void {
    const debug_tcb = st.TCB_PTR_DEBUG_PTR(tcb);

    std.debug.assert(ks.NODE_STATE_ON_CORE(st.tcbNode(tcb)).ksDebugTCBs != null);
    if (tcb == ks.NODE_STATE_ON_CORE(st.tcbNode(tcb)).ksDebugTCBs) {
        ks.NODE_STATE_ON_CORE(st.tcbNode(tcb)).ksDebugTCBs = st.TCB_PTR_DEBUG_PTR(ks.NODE_STATE_ON_CORE(st.tcbNode(tcb)).ksDebugTCBs.?).tcbDebugNext;
    } else {
        std.debug.assert(debug_tcb.tcbDebugPrev != null);
        st.TCB_PTR_DEBUG_PTR(debug_tcb.tcbDebugPrev.?).tcbDebugNext = debug_tcb.tcbDebugNext;
    }

    if (debug_tcb.tcbDebugNext) |next| {
        st.TCB_PTR_DEBUG_PTR(next).tcbDebugPrev = debug_tcb.tcbDebugPrev;
    }

    debug_tcb.tcbDebugPrev = null;
    debug_tcb.tcbDebugNext = null;
}

/// Add TCB to the end of an endpoint queue.
pub fn tcbEPAppend(tcb: *tcb_t, queue_in: tcb_queue_t) tcb_queue_t {
    var queue = queue_in;
    if (queue.head == null) { // Empty list
        queue.head = tcb;
    } else {
        queue.end.?.tcbEPNext = tcb;
    }
    tcb.tcbEPPrev = queue.end;
    tcb.tcbEPNext = null;
    queue.end = tcb;

    return queue;
}

/// Remove TCB from an endpoint queue.
pub fn tcbEPDequeue(tcb: *tcb_t, queue_in: tcb_queue_t) tcb_queue_t {
    var queue = queue_in;
    if (tcb.tcbEPPrev) |prev| {
        prev.tcbEPNext = tcb.tcbEPNext;
    } else {
        queue.head = tcb.tcbEPNext;
    }

    if (tcb.tcbEPNext) |next| {
        next.tcbEPPrev = tcb.tcbEPPrev;
    } else {
        queue.end = tcb.tcbEPPrev;
    }

    return queue;
}

/// The buffer must be present (C dereferences it unchecked).
pub fn getExtraCPtr(bufferPtr: ?[*]word_t, i: word_t) word_t {
    return bufferPtr.?[sel4.seL4_MsgMaxLength + 2 + i];
}

pub fn setExtraBadge(bufferPtr: ?[*]word_t, badge: word_t, i: word_t) void {
    bufferPtr.?[sel4.seL4_MsgMaxLength + 2 + i] = badge;
}

pub fn setupCallerCap(sender: *tcb_t, receiver: *tcb_t, canGrant: bool) void {
    kthread.setThreadState(sender, st.ThreadState_BlockedOnReply);
    const replySlot = st.TCB_PTR_CTE_PTR(sender, st.tcbReply);
    const masterCap = replySlot.cap;
    // Haskell error: "Sender must have a valid master reply cap"
    std.debug.assert(masterCap.get_capType() == .reply_cap);
    std.debug.assert(masterCap.reply_cap_get_capReplyMaster() != 0);
    std.debug.assert(masterCap.reply_cap_get_capReplyCanGrant() != 0);
    std.debug.assert(masterCap.reply_cap_get_capTCBPtr() == st.TCB_REF(sender));
    const callerSlot = st.TCB_PTR_CTE_PTR(receiver, st.tcbCaller);
    // Haskell error: "Caller cap must not already exist"
    std.debug.assert(callerSlot.cap.get_capType() == .null_cap);
    cnode.cteInsert(cap_t.reply_cap_new(@intFromBool(canGrant), 0, st.TCB_REF(sender)), replySlot, callerSlot);
}

pub fn deleteCallerCap(receiver: *tcb_t) void {
    const callerSlot = st.TCB_PTR_CTE_PTR(receiver, st.tcbCaller);
    cnode.cteDeleteOne(callerSlot);
}

/// seL4 extra_caps_t (include/compound_types.h).
pub const extra_caps_t = struct {
    excaprefs: [sel4.seL4_MsgMaxExtraCaps]?*cte_t,
};

pub var current_extra_caps: extra_caps_t = .{ .excaprefs = @splat(null) };

pub fn lookupExtraCaps(thread: *tcb_t, bufferPtr_in: ?[*]word_t, info: seL4_MessageInfo_t) exception_t {
    const bufferPtr = bufferPtr_in orelse {
        current_extra_caps.excaprefs[0] = null;
        return .EXCEPTION_NONE;
    };

    const length = info.get_extraCaps();

    var i: word_t = 0;
    while (i < length) : (i += 1) {
        const cptr = getExtraCPtr(bufferPtr, i);

        const lu_ret = cspace.lookupSlot(thread, cptr);
        if (lu_ret.status != .EXCEPTION_NONE) {
            f.current_fault = s.seL4_Fault_t.CapFault_new(cptr, 0);
            return lu_ret.status;
        }

        current_extra_caps.excaprefs[i] = lu_ret.slot;
    }
    if (i < sel4.seL4_MsgMaxExtraCaps) {
        current_extra_caps.excaprefs[i] = null;
    }

    return .EXCEPTION_NONE;
}

/// include/object/tcb.h: store message register `offset`, in a register or
/// (when there is one) the IPC buffer. Returns the next offset, or
/// n_msgRegisters when the buffer is missing.
pub inline fn setMR(receiver: *tcb_t, receiveIPCBuffer: ?[*]word_t, offset: word_t, reg: word_t) word_t {
    if (mode.n_msgRegisters <= offset) {
        if (receiveIPCBuffer) |buf| {
            buf[offset + 1] = reg;
            return offset + 1;
        } else {
            return mode.n_msgRegisters;
        }
    } else {
        sd.setRegister(receiver, mode.msgRegisters[offset], reg);
        return offset + 1;
    }
}

/// Copy IPC MRs from one thread to another.
pub fn copyMRs(sender: *tcb_t, sendBuf: ?[*]word_t, receiver: *tcb_t, recvBuf: ?[*]word_t, n: word_t) word_t {
    var i: word_t = 0;

    // Copy inline words
    while (i < n and i < mode.n_msgRegisters) : (i += 1) {
        sd.setRegister(receiver, mode.msgRegisters[i], sd.getRegister(sender, mode.msgRegisters[i]));
    }

    if (recvBuf == null or sendBuf == null) {
        return i;
    }

    // Copy out-of-line words
    while (i < n) : (i += 1) {
        recvBuf.?[i + 1] = sendBuf.?[i + 1];
    }

    return i;
}

/// This checks if the current updated to scheduler queue is changing the previous scheduling
/// decision made by the scheduler. If its a case, an `irq_reschedule_ipi` is sent
pub fn remoteQueueUpdate(tcb: *tcb_t) void {
    if (config.enable_smp_support) {
        // only ipi if the target is for the current domain
        if (tcb.tcbAffinity != ks.CURRENT_CPU_INDEX() and tcb.tcbDomain == ks.ksCurDomain) {
            const targetCurThread = ks.NODE_STATE_ON_CORE(tcb.tcbAffinity).ksCurThread;

            // reschedule if the target core is idle or we are waking a higher priority thread (or
            // if a new irq would need to be set on MCS)
            if (targetCurThread == ks.NODE_STATE_ON_CORE(tcb.tcbAffinity).ksIdleThread or
                targetCurThread.tcbPriority < tcb.tcbPriority)
            {
                sd.ARCH_NODE_STATE().ipiReschedulePending |= t.BIT(tcb.tcbAffinity);
            }
        }
    }
}

/// This makes sure the the TCB is not being run on other core.
/// It would request 'IpiRemoteCall_Stall' to switch the core from this TCB
/// We also request the 'irq_reschedule_ipi' to restore the state of target core
pub fn remoteTCBStall(tcb: *tcb_t) void {
    if (config.enable_smp_support) {
        if (tcb.tcbAffinity != ks.CURRENT_CPU_INDEX() and
            ks.NODE_STATE_ON_CORE(tcb.tcbAffinity).ksCurThread == tcb)
        {
            arch_ipi.doRemoteStall(tcb.tcbAffinity);
            sd.ARCH_NODE_STATE().ipiReschedulePending |= t.BIT(tcb.tcbAffinity);
        }
    }
}

fn invokeTCB_SetAffinity(thread: *tcb_t, affinity: word_t) exception_t {
    if (config.enable_smp_support) {
        // remove the tcb from scheduler queue in case it is already in one
        // and add it to new queue if required
        tcbSchedDequeue(thread);
        smp.migrateTCB(thread, affinity);
        if (kthread.isRunnable(thread)) {
            SCHED_APPEND(thread);
        }
        // reschedule current cpu if tcb moves itself
        if (thread == ks.NODE_STATE().ksCurThread) {
            kthread.rescheduleRequired();
        }
    }
    return .EXCEPTION_NONE;
}

fn decodeSetAffinity(cap: cap_t, length: word_t, buffer: ?[*]word_t) exception_t {
    if (length < 1) {
        io.userError(@src(), "TCB SetAffinity: Truncated message.", .{});
        f.current_syscall_error.type = f.seL4_TruncatedMessage;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    const tcb = st.TCB_PTR(cap.thread_cap_get_capTCBPtr());

    const affinity = syscall.getSyscallArg(0, buffer);
    if (ks.ksNumCPUs <= affinity) {
        io.userError(@src(), "TCB SetAffinity: Requested CPU does not exist.", .{});
        f.current_syscall_error.type = f.seL4_IllegalOperation;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    kthread.setThreadState(ks.NODE_STATE().ksCurThread, st.ThreadState_Restart);
    return invokeTCB_SetAffinity(tcb, affinity);
}

fn invokeSetTLSBase(thread: *tcb_t, tls_base: word_t) exception_t {
    const archInfo = athread.Arch_getSanitiseRegisterInfo(thread);
    sd.setRegister(thread, sd.TLS_BASE, ars.sanitiseRegister(sd.TLS_BASE, tls_base, archInfo));
    if (thread == ks.NODE_STATE().ksCurThread) {
        // If this is the current thread force a reschedule to ensure that
        // any changes to the TLS_BASE are realized
        kthread.rescheduleRequired();
    }

    return .EXCEPTION_NONE;
}

fn decodeSetTLSBase(cap: cap_t, length: word_t, buffer: ?[*]word_t) exception_t {
    if (length < 1) {
        io.userError(@src(), "TCB SetTLSBase: Truncated message.", .{});
        f.current_syscall_error.type = f.seL4_TruncatedMessage;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    const tls_base = syscall.getSyscallArg(0, buffer);

    kthread.setThreadState(ks.NODE_STATE().ksCurThread, st.ThreadState_Restart);
    return invokeSetTLSBase(st.TCB_PTR(cap.thread_cap_get_capTCBPtr()), tls_base);
}

fn invokeSetFlags(thread: *tcb_t, clear: word_t, set: word_t, call: bool) void {
    const cur_thread = ks.NODE_STATE().ksCurThread;
    var flags = thread.tcbFlags;

    flags &= ~clear;
    flags |= set & sel4.seL4_TCBFlag_MASK;
    thread.tcbFlags = flags;

    if (flags & sel4.seL4_TCBFlag_fpuDisabled != 0) {
        // Save current FPU state before disabling FPU:
        fpu.fpuRelease(thread);
    } else if (thread == cur_thread) {
        // Restore FPU here as switchToThread() won't be called:
        fpu.lazyFPURestore(thread);
    }
    if (call) {
        const ipcBuffer = vspace.lookupIPCBuffer(true, cur_thread);
        sd.setRegister(cur_thread, sd.badgeRegister, 0);
        const length = setMR(cur_thread, ipcBuffer, 0, flags);
        sd.setRegister(cur_thread, sd.msgInfoRegister, sel4.wordFromMessageInfo(seL4_MessageInfo_t.new(0, 0, 0, length)));
    }
    kthread.setThreadState(cur_thread, st.ThreadState_Running);
}

fn decodeSetFlags(cap: cap_t, length: word_t, call: bool, buffer: ?[*]word_t) exception_t {
    const thread = st.TCB_PTR(cap.thread_cap_get_capTCBPtr());

    if (length < 2) {
        io.userError(@src(), "TCB SetFlags: Truncated message.", .{});
        f.current_syscall_error.type = f.seL4_TruncatedMessage;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    const clear = syscall.getSyscallArg(0, buffer);
    const set = syscall.getSyscallArg(1, buffer);

    kthread.setThreadState(ks.NODE_STATE().ksCurThread, st.ThreadState_Restart);
    invokeSetFlags(thread, clear, set, call);
    return .EXCEPTION_NONE;
}

// The following functions sit in the syscall error monad, but include the
// exception cases for the preemptible bottom end, as they call the invoke
// functions directly. This is a significant deviation from the Haskell
// spec.
pub fn decodeTCBInvocation(invLabel: word_t, length: word_t, cap: cap_t, slot: *cte_t, call: bool, buffer: ?[*]word_t) exception_t {
    // Stall the core if we are operating on a remote TCB that is currently running
    if (config.enable_smp_support) remoteTCBStall(st.TCB_PTR(cap.thread_cap_get_capTCBPtr()));

    switch (@as(api.invocation_label_t, @fromBackingInt(@intCast(invLabel)))) {
        // Second level of decoding
        .TCBReadRegisters => return decodeReadRegisters(cap, length, call, buffer),
        .TCBWriteRegisters => return decodeWriteRegisters(cap, length, buffer),
        .TCBCopyRegisters => return decodeCopyRegisters(cap, length, buffer),
        .TCBSuspend => {
            // Jump straight to the invoke
            kthread.setThreadState(ks.NODE_STATE().ksCurThread, st.ThreadState_Restart);
            return invokeTCB_Suspend(st.TCB_PTR(cap.thread_cap_get_capTCBPtr()));
        },
        .TCBResume => {
            kthread.setThreadState(ks.NODE_STATE().ksCurThread, st.ThreadState_Restart);
            return invokeTCB_Resume(st.TCB_PTR(cap.thread_cap_get_capTCBPtr()));
        },
        .TCBConfigure => return decodeTCBConfigure(cap, length, slot, buffer),
        .TCBSetPriority => return decodeSetPriority(cap, length, buffer),
        .TCBSetMCPriority => return decodeSetMCPriority(cap, length, buffer),
        .TCBSetSchedParams => return decodeSetSchedParams(cap, length, buffer),
        .TCBSetIPCBuffer => return decodeSetIPCBuffer(cap, length, slot, buffer),
        .TCBSetSpace => return decodeSetSpace(cap, length, slot, buffer),
        .TCBBindNotification => return decodeBindNotification(cap),
        .TCBUnbindNotification => return decodeUnbindNotification(cap),
        // There is no notion of arch specific TCB invocations so this needs to go here
        .TCBSetTLSBase => return decodeSetTLSBase(cap, length, buffer),
        .TCBSetFlags => return decodeSetFlags(cap, length, call, buffer),
        else => |label| {
            if (config.enable_smp_support) {
                if (label == .TCBSetAffinity) return decodeSetAffinity(cap, length, buffer);
            }
            // Haskell: "throw IllegalOperation"
            io.userError(@src(), "TCB: Illegal operation.", .{});
            f.current_syscall_error.type = f.seL4_IllegalOperation;
            return .EXCEPTION_SYSCALL_ERROR;
        },
    }
}

// enum CopyRegistersFlags
const CopyRegisters_suspendSource = 0;
const CopyRegisters_resumeTarget = 1;
const CopyRegisters_transferFrame = 2;
const CopyRegisters_transferInteger = 3;

pub fn decodeCopyRegisters(cap: cap_t, length: word_t, buffer: ?[*]word_t) exception_t {
    if (length < 1 or current_extra_caps.excaprefs[0] == null) {
        io.userError(@src(), "TCB CopyRegisters: Truncated message.", .{});
        f.current_syscall_error.type = f.seL4_TruncatedMessage;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    const flags = syscall.getSyscallArg(0, buffer);

    const transferArch = atcb.Arch_decodeTransfer(flags >> 8);

    const source_cap = current_extra_caps.excaprefs[0].?.cap;

    var srcTCB: *tcb_t = undefined;
    if (source_cap.get_capType() == .thread_cap) {
        srcTCB = st.TCB_PTR(source_cap.thread_cap_get_capTCBPtr());
    } else {
        io.userError(@src(), "TCB CopyRegisters: Invalid source TCB.", .{});
        f.current_syscall_error.type = f.seL4_InvalidCapability;
        f.current_syscall_error.invalidCapNumber = 1;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    kthread.setThreadState(ks.NODE_STATE().ksCurThread, st.ThreadState_Restart);
    return invokeTCB_CopyRegisters(
        st.TCB_PTR(cap.thread_cap_get_capTCBPtr()),
        srcTCB,
        flags & t.BIT(CopyRegisters_suspendSource) != 0,
        flags & t.BIT(CopyRegisters_resumeTarget) != 0,
        flags & t.BIT(CopyRegisters_transferFrame) != 0,
        flags & t.BIT(CopyRegisters_transferInteger) != 0,
        transferArch,
    );
}

// enum ReadRegistersFlags
const ReadRegisters_suspend = 0;

/// C's `(int)w` for %d: the low 32 bits, signed.
inline fn cInt(w: word_t) i32 {
    return @bitCast(@as(u32, @truncate(w)));
}

pub fn decodeReadRegisters(cap: cap_t, length: word_t, call: bool, buffer: ?[*]word_t) exception_t {
    if (length < 2) {
        io.userError(@src(), "TCB ReadRegisters: Truncated message.", .{});
        f.current_syscall_error.type = f.seL4_TruncatedMessage;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    const flags = syscall.getSyscallArg(0, buffer);
    const n = syscall.getSyscallArg(1, buffer);

    if (n < 1 or mode.n_frameRegisters + mode.n_gpRegisters < n) {
        io.userError(@src(), "TCB ReadRegisters: Attempted to read an invalid number of registers ({d}).", .{cInt(n)});
        f.current_syscall_error.type = f.seL4_RangeError;
        f.current_syscall_error.rangeErrorMin = 1;
        f.current_syscall_error.rangeErrorMax = mode.n_frameRegisters + mode.n_gpRegisters;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    const transferArch = atcb.Arch_decodeTransfer(flags >> 8);

    const thread = st.TCB_PTR(cap.thread_cap_get_capTCBPtr());
    if (thread == ks.NODE_STATE().ksCurThread) {
        io.userError(@src(), "TCB ReadRegisters: Attempted to read our own registers.", .{});
        f.current_syscall_error.type = f.seL4_IllegalOperation;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    kthread.setThreadState(ks.NODE_STATE().ksCurThread, st.ThreadState_Restart);
    return invokeTCB_ReadRegisters(
        st.TCB_PTR(cap.thread_cap_get_capTCBPtr()),
        flags & t.BIT(ReadRegisters_suspend) != 0,
        n,
        transferArch,
        call,
    );
}

// enum WriteRegistersFlags
const WriteRegisters_resume = 0;

pub fn decodeWriteRegisters(cap: cap_t, length: word_t, buffer: ?[*]word_t) exception_t {
    if (length < 2) {
        io.userError(@src(), "TCB WriteRegisters: Truncated message.", .{});
        f.current_syscall_error.type = f.seL4_TruncatedMessage;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    const flags = syscall.getSyscallArg(0, buffer);
    const w = syscall.getSyscallArg(1, buffer);

    if (length - 2 < w) {
        io.userError(@src(), "TCB WriteRegisters: Message too short for requested write size ({d}/{d}).", .{ cInt(length - 2), cInt(w) });
        f.current_syscall_error.type = f.seL4_TruncatedMessage;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    const transferArch = atcb.Arch_decodeTransfer(flags >> 8);

    const thread = st.TCB_PTR(cap.thread_cap_get_capTCBPtr());
    if (thread == ks.NODE_STATE().ksCurThread) {
        io.userError(@src(), "TCB WriteRegisters: Attempted to write our own registers.", .{});
        f.current_syscall_error.type = f.seL4_IllegalOperation;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    kthread.setThreadState(ks.NODE_STATE().ksCurThread, st.ThreadState_Restart);
    return invokeTCB_WriteRegisters(thread, flags & t.BIT(WriteRegisters_resume) != 0, w, transferArch, buffer);
}

const TCBCONFIGURE_ARGS = 4;

/// TCBConfigure batches SetIPCBuffer and parts of SetSpace.
pub fn decodeTCBConfigure(cap: cap_t, length: word_t, slot: *cte_t, buffer: ?[*]word_t) exception_t {
    if (length < TCBCONFIGURE_ARGS or current_extra_caps.excaprefs[0] == null or
        current_extra_caps.excaprefs[1] == null or
        current_extra_caps.excaprefs[2] == null)
    {
        io.userError(@src(), "TCB Configure: Truncated message.", .{});
        f.current_syscall_error.type = f.seL4_TruncatedMessage;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    const faultEP = syscall.getSyscallArg(0, buffer);
    const cRootData = syscall.getSyscallArg(1, buffer);
    const vRootData = syscall.getSyscallArg(2, buffer);
    const bufferAddr = syscall.getSyscallArg(3, buffer);

    const cRootSlot = current_extra_caps.excaprefs[0].?;
    var cRootCap = current_extra_caps.excaprefs[0].?.cap;
    const vRootSlot = current_extra_caps.excaprefs[1].?;
    var vRootCap = current_extra_caps.excaprefs[1].?.cap;
    var bufferSlot: ?*cte_t = current_extra_caps.excaprefs[2].?;
    var bufferCap = current_extra_caps.excaprefs[2].?.cap;

    if (bufferAddr == 0) {
        bufferSlot = null;
    } else {
        const dc_ret = objecttype.deriveCap(bufferSlot.?, bufferCap);
        if (dc_ret.status != .EXCEPTION_NONE) {
            return dc_ret.status;
        }
        bufferCap = dc_ret.cap;

        const e = vspace.checkValidIPCBuffer(bufferAddr, bufferCap);
        if (e != .EXCEPTION_NONE) {
            return e;
        }
    }

    const target = st.TCB_PTR(cap.thread_cap_get_capTCBPtr());
    if (cnode.slotCapLongRunningDelete(st.TCB_PTR_CTE_PTR(target, st.tcbCTable)) or
        cnode.slotCapLongRunningDelete(st.TCB_PTR_CTE_PTR(target, st.tcbVTable)))
    {
        io.userError(@src(), "TCB Configure: CSpace or VSpace currently being deleted.", .{});
        f.current_syscall_error.type = f.seL4_IllegalOperation;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    if (cRootData != 0) {
        cRootCap = objecttype.updateCapData(false, cRootData, cRootCap);
    }

    var dc_ret = objecttype.deriveCap(cRootSlot, cRootCap);
    if (dc_ret.status != .EXCEPTION_NONE) {
        return dc_ret.status;
    }
    cRootCap = dc_ret.cap;

    if (cRootCap.get_capType() != .cnode_cap) {
        io.userError(@src(), "TCB Configure: CSpace cap is invalid.", .{});
        f.current_syscall_error.type = f.seL4_IllegalOperation;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    if (vRootData != 0) {
        vRootCap = objecttype.updateCapData(false, vRootData, vRootCap);
    }

    dc_ret = objecttype.deriveCap(vRootSlot, vRootCap);
    if (dc_ret.status != .EXCEPTION_NONE) {
        return dc_ret.status;
    }
    vRootCap = dc_ret.cap;

    if (!vspace.isValidVTableRoot(vRootCap)) {
        io.userError(@src(), "TCB Configure: VSpace cap is invalid.", .{});
        f.current_syscall_error.type = f.seL4_IllegalOperation;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    kthread.setThreadState(ks.NODE_STATE().ksCurThread, st.ThreadState_Restart);
    return invokeTCB_ThreadControl(
        target,
        slot,
        faultEP,
        NULL_PRIO,
        NULL_PRIO,
        cRootCap,
        cRootSlot,
        vRootCap,
        vRootSlot,
        bufferAddr,
        bufferCap,
        bufferSlot,
        thread_control_update_space | thread_control_update_ipc_buffer,
    );
}

pub fn decodeSetPriority(cap: cap_t, length: word_t, buffer: ?[*]word_t) exception_t {
    if (length < 1 or current_extra_caps.excaprefs[0] == null) {
        io.userError(@src(), "TCB SetPriority: Truncated message.", .{});
        f.current_syscall_error.type = f.seL4_TruncatedMessage;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    const newPrio: st.prio_t = syscall.getSyscallArg(0, buffer);
    const authCap = current_extra_caps.excaprefs[0].?.cap;

    if (authCap.get_capType() != .thread_cap) {
        io.userError(@src(), "Set priority: authority cap not a TCB.", .{});
        f.current_syscall_error.type = f.seL4_InvalidCapability;
        f.current_syscall_error.invalidCapNumber = 1;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    const authTCB = st.TCB_PTR(authCap.thread_cap_get_capTCBPtr());
    const status = checkPrio(newPrio, authTCB);
    if (status != .EXCEPTION_NONE) {
        io.userError(@src(), "TCB SetPriority: Requested priority {d} too high (max {d}).", .{ newPrio, authTCB.tcbMCP });
        return status;
    }

    kthread.setThreadState(ks.NODE_STATE().ksCurThread, st.ThreadState_Restart);
    return invokeTCB_ThreadControl(
        st.TCB_PTR(cap.thread_cap_get_capTCBPtr()),
        null,
        0,
        NULL_PRIO,
        newPrio,
        cap_t.null_cap_new(),
        null,
        cap_t.null_cap_new(),
        null,
        0,
        cap_t.null_cap_new(),
        null,
        thread_control_update_priority,
    );
}

pub fn decodeSetMCPriority(cap: cap_t, length: word_t, buffer: ?[*]word_t) exception_t {
    if (length < 1 or current_extra_caps.excaprefs[0] == null) {
        io.userError(@src(), "TCB SetMCPriority: Truncated message.", .{});
        f.current_syscall_error.type = f.seL4_TruncatedMessage;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    const newMcp: st.prio_t = syscall.getSyscallArg(0, buffer);
    const authCap = current_extra_caps.excaprefs[0].?.cap;

    if (authCap.get_capType() != .thread_cap) {
        io.userError(@src(), "TCB SetMCPriority: authority cap not a TCB.", .{});
        f.current_syscall_error.type = f.seL4_InvalidCapability;
        f.current_syscall_error.invalidCapNumber = 1;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    const authTCB = st.TCB_PTR(authCap.thread_cap_get_capTCBPtr());
    const status = checkPrio(newMcp, authTCB);
    if (status != .EXCEPTION_NONE) {
        io.userError(@src(), "TCB SetMCPriority: Requested maximum controlled priority {d} too high (max {d}).", .{ newMcp, authTCB.tcbMCP });
        return status;
    }

    kthread.setThreadState(ks.NODE_STATE().ksCurThread, st.ThreadState_Restart);
    return invokeTCB_ThreadControl(
        st.TCB_PTR(cap.thread_cap_get_capTCBPtr()),
        null,
        0,
        newMcp,
        NULL_PRIO,
        cap_t.null_cap_new(),
        null,
        cap_t.null_cap_new(),
        null,
        0,
        cap_t.null_cap_new(),
        null,
        thread_control_update_mcp,
    );
}

pub fn decodeSetSchedParams(cap: cap_t, length: word_t, buffer: ?[*]word_t) exception_t {
    if (length < 2 or current_extra_caps.excaprefs[0] == null) {
        io.userError(@src(), "TCB SetSchedParams: Truncated message.", .{});
        f.current_syscall_error.type = f.seL4_TruncatedMessage;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    const newMcp: st.prio_t = syscall.getSyscallArg(0, buffer);
    const newPrio: st.prio_t = syscall.getSyscallArg(1, buffer);
    const authCap = current_extra_caps.excaprefs[0].?.cap;

    if (authCap.get_capType() != .thread_cap) {
        io.userError(@src(), "TCB SetSchedParams: authority cap not a TCB.", .{});
        f.current_syscall_error.type = f.seL4_InvalidCapability;
        f.current_syscall_error.invalidCapNumber = 1;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    const authTCB = st.TCB_PTR(authCap.thread_cap_get_capTCBPtr());
    var status = checkPrio(newMcp, authTCB);
    if (status != .EXCEPTION_NONE) {
        io.userError(@src(), "TCB SetSchedParams: Requested maximum controlled priority {d} too high (max {d}).", .{ newMcp, authTCB.tcbMCP });
        return status;
    }

    status = checkPrio(newPrio, authTCB);
    if (status != .EXCEPTION_NONE) {
        io.userError(@src(), "TCB SetSchedParams: Requested priority {d} too high (max {d}).", .{ newPrio, authTCB.tcbMCP });
        return status;
    }

    kthread.setThreadState(ks.NODE_STATE().ksCurThread, st.ThreadState_Restart);
    return invokeTCB_ThreadControl(
        st.TCB_PTR(cap.thread_cap_get_capTCBPtr()),
        null,
        0,
        newMcp,
        newPrio,
        cap_t.null_cap_new(),
        null,
        cap_t.null_cap_new(),
        null,
        0,
        cap_t.null_cap_new(),
        null,
        thread_control_update_mcp | thread_control_update_priority,
    );
}

pub fn decodeSetIPCBuffer(cap: cap_t, length: word_t, slot: *cte_t, buffer: ?[*]word_t) exception_t {
    if (length < 1 or current_extra_caps.excaprefs[0] == null) {
        io.userError(@src(), "TCB SetIPCBuffer: Truncated message.", .{});
        f.current_syscall_error.type = f.seL4_TruncatedMessage;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    const cptr_bufferPtr = syscall.getSyscallArg(0, buffer);
    var bufferSlot: ?*cte_t = current_extra_caps.excaprefs[0].?;
    var bufferCap = current_extra_caps.excaprefs[0].?.cap;

    if (cptr_bufferPtr == 0) {
        bufferSlot = null;
    } else {
        const dc_ret = objecttype.deriveCap(bufferSlot.?, bufferCap);
        if (dc_ret.status != .EXCEPTION_NONE) {
            return dc_ret.status;
        }
        bufferCap = dc_ret.cap;
        const e = vspace.checkValidIPCBuffer(cptr_bufferPtr, bufferCap);
        if (e != .EXCEPTION_NONE) {
            return e;
        }
    }

    kthread.setThreadState(ks.NODE_STATE().ksCurThread, st.ThreadState_Restart);
    return invokeTCB_ThreadControl(
        st.TCB_PTR(cap.thread_cap_get_capTCBPtr()),
        slot,
        0,
        NULL_PRIO,
        NULL_PRIO,
        cap_t.null_cap_new(),
        null,
        cap_t.null_cap_new(),
        null,
        cptr_bufferPtr,
        bufferCap,
        bufferSlot,
        thread_control_update_ipc_buffer,
    );
}

const DECODE_SET_SPACE_PARAMS = 3;

pub fn decodeSetSpace(cap: cap_t, length: word_t, slot: *cte_t, buffer: ?[*]word_t) exception_t {
    if (length < DECODE_SET_SPACE_PARAMS or current_extra_caps.excaprefs[0] == null or
        current_extra_caps.excaprefs[1] == null)
    {
        io.userError(@src(), "TCB SetSpace: Truncated message.", .{});
        f.current_syscall_error.type = f.seL4_TruncatedMessage;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    const faultEP = syscall.getSyscallArg(0, buffer);
    const cRootData = syscall.getSyscallArg(1, buffer);
    const vRootData = syscall.getSyscallArg(2, buffer);

    const cRootSlot = current_extra_caps.excaprefs[0].?;
    var cRootCap = current_extra_caps.excaprefs[0].?.cap;
    const vRootSlot = current_extra_caps.excaprefs[1].?;
    var vRootCap = current_extra_caps.excaprefs[1].?.cap;

    const target = st.TCB_PTR(cap.thread_cap_get_capTCBPtr());
    if (cnode.slotCapLongRunningDelete(st.TCB_PTR_CTE_PTR(target, st.tcbCTable)) or
        cnode.slotCapLongRunningDelete(st.TCB_PTR_CTE_PTR(target, st.tcbVTable)))
    {
        io.userError(@src(), "TCB SetSpace: CSpace or VSpace currently being deleted.", .{});
        f.current_syscall_error.type = f.seL4_IllegalOperation;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    if (cRootData != 0) {
        cRootCap = objecttype.updateCapData(false, cRootData, cRootCap);
    }

    var dc_ret = objecttype.deriveCap(cRootSlot, cRootCap);
    if (dc_ret.status != .EXCEPTION_NONE) {
        return dc_ret.status;
    }
    cRootCap = dc_ret.cap;

    if (cRootCap.get_capType() != .cnode_cap) {
        io.userError(@src(), "TCB SetSpace: Invalid CNode cap.", .{});
        f.current_syscall_error.type = f.seL4_IllegalOperation;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    if (vRootData != 0) {
        vRootCap = objecttype.updateCapData(false, vRootData, vRootCap);
    }

    dc_ret = objecttype.deriveCap(vRootSlot, vRootCap);
    if (dc_ret.status != .EXCEPTION_NONE) {
        return dc_ret.status;
    }
    vRootCap = dc_ret.cap;

    if (!vspace.isValidVTableRoot(vRootCap)) {
        io.userError(@src(), "TCB SetSpace: Invalid VSpace cap.", .{});
        f.current_syscall_error.type = f.seL4_IllegalOperation;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    kthread.setThreadState(ks.NODE_STATE().ksCurThread, st.ThreadState_Restart);
    return invokeTCB_ThreadControl(
        target,
        slot,
        faultEP,
        NULL_PRIO,
        NULL_PRIO,
        cRootCap,
        cRootSlot,
        vRootCap,
        vRootSlot,
        0,
        cap_t.null_cap_new(),
        null,
        thread_control_update_space,
    );
}

pub fn decodeBindNotification(cap: cap_t) exception_t {
    if (current_extra_caps.excaprefs[0] == null) {
        io.userError(@src(), "TCB BindNotification: Truncated message.", .{});
        f.current_syscall_error.type = f.seL4_TruncatedMessage;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    const tcb = st.TCB_PTR(cap.thread_cap_get_capTCBPtr());

    if (tcb.tcbBoundNotification != null) {
        io.userError(@src(), "TCB BindNotification: TCB already has a bound notification.", .{});
        f.current_syscall_error.type = f.seL4_IllegalOperation;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    const ntfn_cap = current_extra_caps.excaprefs[0].?.cap;

    var ntfnPtr: *s.notification_t = undefined;
    if (ntfn_cap.get_capType() == .notification_cap) {
        ntfnPtr = NTFN_PTR(ntfn_cap.notification_cap_get_capNtfnPtr());
    } else {
        io.userError(@src(), "TCB BindNotification: Notification is invalid.", .{});
        f.current_syscall_error.type = f.seL4_IllegalOperation;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    if (ntfn_cap.notification_cap_get_capNtfnCanReceive() == 0) {
        io.userError(@src(), "TCB BindNotification: Insufficient access rights", .{});
        f.current_syscall_error.type = f.seL4_IllegalOperation;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    if (ntfnPtr.ptr_get_ntfnQueue_head() != 0 or ntfnPtr.ptr_get_ntfnBoundTCB() != 0) {
        io.userError(@src(), "TCB BindNotification: Notification cannot be bound.", .{});
        f.current_syscall_error.type = f.seL4_IllegalOperation;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    kthread.setThreadState(ks.NODE_STATE().ksCurThread, st.ThreadState_Restart);
    return invokeTCB_NotificationControl(tcb, ntfnPtr);
}

pub fn decodeUnbindNotification(cap: cap_t) exception_t {
    const tcb = st.TCB_PTR(cap.thread_cap_get_capTCBPtr());

    if (tcb.tcbBoundNotification == null) {
        io.userError(@src(), "TCB UnbindNotification: TCB already has no bound Notification.", .{});
        f.current_syscall_error.type = f.seL4_IllegalOperation;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    kthread.setThreadState(ks.NODE_STATE().ksCurThread, st.ThreadState_Restart);
    return invokeTCB_NotificationControl(tcb, null);
}

// The following functions sit in the preemption monad and implement the
// preemptible, non-faulting bottom end of a TCB invocation.
pub fn invokeTCB_Suspend(thread: *tcb_t) exception_t {
    kthread.@"suspend"(thread);
    return .EXCEPTION_NONE;
}

pub fn invokeTCB_Resume(thread: *tcb_t) exception_t {
    kthread.restart(thread);
    return .EXCEPTION_NONE;
}

// enum thread_control_flag (non-MCS)
pub const thread_control_flag_t = word_t;
pub const thread_control_update_priority: thread_control_flag_t = 0x1;
pub const thread_control_update_ipc_buffer: thread_control_flag_t = 0x2;
pub const thread_control_update_space: thread_control_flag_t = 0x4;
pub const thread_control_update_mcp: thread_control_flag_t = 0x8;

pub fn invokeTCB_ThreadControl(
    target: *tcb_t,
    slot: ?*cte_t,
    faultep: word_t,
    mcp: st.prio_t,
    priority: st.prio_t,
    cRoot_newCap: cap_t,
    cRoot_srcSlot: ?*cte_t,
    vRoot_newCap: cap_t,
    vRoot_srcSlot: ?*cte_t,
    bufferAddr: word_t,
    bufferCap: cap_t,
    bufferSrcSlot: ?*cte_t,
    updateFlags: thread_control_flag_t,
) exception_t {
    const tCap = cap_t.thread_cap_new(st.TCB_REF(target));

    if (updateFlags & thread_control_update_space != 0) {
        target.tcbFaultHandler = faultep;
    }

    if (updateFlags & thread_control_update_mcp != 0) {
        kthread.setMCPriority(target, mcp);
    }

    if (updateFlags & thread_control_update_space != 0) {
        const rootSlot = st.TCB_PTR_CTE_PTR(target, st.tcbCTable);
        const e = cnode.cteDelete(rootSlot, true);
        if (e != .EXCEPTION_NONE) {
            return e;
        }
        if (objecttype.sameObjectAs(cRoot_newCap, cRoot_srcSlot.?.cap) and
            objecttype.sameObjectAs(tCap, slot.?.cap))
        {
            cnode.cteInsert(cRoot_newCap, cRoot_srcSlot.?, rootSlot);
        }
    }

    if (updateFlags & thread_control_update_space != 0) {
        const rootSlot = st.TCB_PTR_CTE_PTR(target, st.tcbVTable);
        const e = cnode.cteDelete(rootSlot, true);
        if (e != .EXCEPTION_NONE) {
            return e;
        }
        if (objecttype.sameObjectAs(vRoot_newCap, vRoot_srcSlot.?.cap) and
            objecttype.sameObjectAs(tCap, slot.?.cap))
        {
            cnode.cteInsert(vRoot_newCap, vRoot_srcSlot.?, rootSlot);
        }
    }

    if (updateFlags & thread_control_update_ipc_buffer != 0) {
        const bufferSlot = st.TCB_PTR_CTE_PTR(target, st.tcbBuffer);
        const e = cnode.cteDelete(bufferSlot, true);
        if (e != .EXCEPTION_NONE) {
            return e;
        }
        target.tcbIPCBuffer = bufferAddr;

        if (bufferSrcSlot != null and objecttype.sameObjectAs(bufferCap, bufferSrcSlot.?.cap) and
            objecttype.sameObjectAs(tCap, slot.?.cap))
        {
            cnode.cteInsert(bufferCap, bufferSrcSlot.?, bufferSlot);
        }

        if (target == ks.NODE_STATE().ksCurThread) {
            kthread.rescheduleRequired();
        }
    }

    if (updateFlags & thread_control_update_priority != 0) {
        kthread.setPriority(target, priority);
    }

    return .EXCEPTION_NONE;
}

pub fn invokeTCB_CopyRegisters(
    dest: *tcb_t,
    tcb_src: *tcb_t,
    suspendSource: bool,
    resumeTarget: bool,
    transferFrame: bool,
    transferInteger: bool,
    transferArch: word_t,
) exception_t {
    if (suspendSource) {
        kthread.@"suspend"(tcb_src);
    }

    if (resumeTarget) {
        kthread.restart(dest);
    }

    // Sanitise copied values against the destination like in
    // invokeTCB_WriteRegisters(). Whether a value is legal depends on the
    // destination thread.
    const archInfo = athread.Arch_getSanitiseRegisterInfo(dest);

    if (transferFrame) {
        for (mode.frameRegisters) |r| {
            const v = sd.getRegister(tcb_src, r);
            sd.setRegister(dest, r, ars.sanitiseRegister(r, v, archInfo));
        }

        const pc = athread.getRestartPC(dest);
        athread.setNextPC(dest, pc);
    }

    if (transferInteger) {
        for (mode.gpRegisters) |r| {
            const v = sd.getRegister(tcb_src, r);
            sd.setRegister(dest, r, ars.sanitiseRegister(r, v, archInfo));
        }
    }

    athread.Arch_postModifyRegisters(dest);

    if (dest == ks.NODE_STATE().ksCurThread) {
        // If we modified the current thread we may need to reschedule due to
        // changing registers are only reloaded in Arch_switchToThread
        kthread.rescheduleRequired();
    }

    return atcb.Arch_performTransfer(transferArch, tcb_src, dest);
}

// ReadRegisters is a special case: replyFromKernel & setMRs are unfolded
// here, in order to avoid passing the large reply message up to the top
// level in a global (and double-copying). We prevent the top-level
// replyFromKernel_success_empty() from running by setting the thread state.
// Retype does this too.
pub fn invokeTCB_ReadRegisters(tcb_src: *tcb_t, suspendSource: bool, n: word_t, arch: word_t, call: bool) exception_t {
    const thread = ks.NODE_STATE().ksCurThread;

    if (suspendSource) {
        kthread.@"suspend"(tcb_src);
    }

    const e = atcb.Arch_performTransfer(arch, tcb_src, ks.NODE_STATE().ksCurThread);
    if (e != .EXCEPTION_NONE) {
        return e;
    }

    if (call) {
        const ipcBuffer = vspace.lookupIPCBuffer(true, thread);

        sd.setRegister(thread, sd.badgeRegister, 0);

        var i: word_t = 0;
        while (i < n and i < mode.n_frameRegisters and i < mode.n_msgRegisters) : (i += 1) {
            sd.setRegister(thread, mode.msgRegisters[i], sd.getRegister(tcb_src, mode.frameRegisters[i]));
        }

        if (ipcBuffer != null and i < n and i < mode.n_frameRegisters) {
            while (i < n and i < mode.n_frameRegisters) : (i += 1) {
                ipcBuffer.?[i + 1] = sd.getRegister(tcb_src, mode.frameRegisters[i]);
            }
        }

        const j = i;

        i = 0;
        while (i < mode.n_gpRegisters and i + mode.n_frameRegisters < n and
            i + mode.n_frameRegisters < mode.n_msgRegisters) : (i += 1)
        {
            sd.setRegister(thread, mode.msgRegisters[i + mode.n_frameRegisters], sd.getRegister(tcb_src, mode.gpRegisters[i]));
        }

        if (ipcBuffer != null and i < mode.n_gpRegisters and i + mode.n_frameRegisters < n) {
            while (i < mode.n_gpRegisters and i + mode.n_frameRegisters < n) : (i += 1) {
                ipcBuffer.?[i + mode.n_frameRegisters + 1] = sd.getRegister(tcb_src, mode.gpRegisters[i]);
            }
        }

        sd.setRegister(thread, sd.msgInfoRegister, sel4.wordFromMessageInfo(seL4_MessageInfo_t.new(0, 0, 0, i + j)));
    }
    kthread.setThreadState(thread, st.ThreadState_Running);

    return .EXCEPTION_NONE;
}

pub fn invokeTCB_WriteRegisters(dest: *tcb_t, resumeTarget: bool, n_in: word_t, arch: word_t, buffer: ?[*]word_t) exception_t {
    const e = atcb.Arch_performTransfer(arch, ks.NODE_STATE().ksCurThread, dest);
    if (e != .EXCEPTION_NONE) {
        return e;
    }

    var n = n_in;
    if (mode.n_frameRegisters + mode.n_gpRegisters < n) {
        n = mode.n_frameRegisters + mode.n_gpRegisters;
    }

    const archInfo = athread.Arch_getSanitiseRegisterInfo(dest);

    var i: word_t = 0;
    while (i < mode.n_frameRegisters and i < n) : (i += 1) {
        // Offset of 2 to get past the initial syscall arguments
        sd.setRegister(dest, mode.frameRegisters[i], ars.sanitiseRegister(mode.frameRegisters[i], syscall.getSyscallArg(i + 2, buffer), archInfo));
    }

    i = 0;
    while (i < mode.n_gpRegisters and i + mode.n_frameRegisters < n) : (i += 1) {
        sd.setRegister(dest, mode.gpRegisters[i], ars.sanitiseRegister(mode.gpRegisters[i], syscall.getSyscallArg(i + mode.n_frameRegisters + 2, buffer), archInfo));
    }

    const pc = athread.getRestartPC(dest);
    athread.setNextPC(dest, pc);

    athread.Arch_postModifyRegisters(dest);

    if (resumeTarget) {
        kthread.restart(dest);
    }

    if (dest == ks.NODE_STATE().ksCurThread) {
        // If we modified the current thread we may need to reschedule due to
        // changing registers are only reloaded in Arch_switchToThread
        kthread.rescheduleRequired();
    }

    return .EXCEPTION_NONE;
}

pub fn invokeTCB_NotificationControl(tcb: *tcb_t, ntfnPtr: ?*s.notification_t) exception_t {
    if (ntfnPtr) |ntfn| {
        notification.bindNotification(tcb, ntfn);
    } else {
        notification.unbindNotification(tcb);
    }

    return .EXCEPTION_NONE;
}

/// Copy `name` into the TCB's debug name (strlcpy semantics).
pub fn setThreadName(tcb: *tcb_t, name: []const u8) void {
    const dst = st.tcbName(tcb);
    const n = @min(name.len, dst.len - 1);
    @memcpy(dst[0..n], name[0..n]);
    dst[n] = 0;
}

pub fn threadName(tcb: *const tcb_t) []const u8 {
    return std.mem.sliceTo(st.tcbName(tcb), 0);
}

pub fn setMRs_syscall_error(thread: *tcb_t, receiveIPCBuffer: ?[*]word_t) word_t {
    const err = &f.current_syscall_error;
    switch (err.type) {
        f.seL4_InvalidArgument => return setMR(thread, receiveIPCBuffer, 0, err.invalidArgumentNumber),
        f.seL4_InvalidCapability => return setMR(thread, receiveIPCBuffer, 0, err.invalidCapNumber),
        f.seL4_IllegalOperation => return 0,
        f.seL4_RangeError => {
            _ = setMR(thread, receiveIPCBuffer, 0, err.rangeErrorMin);
            return setMR(thread, receiveIPCBuffer, 1, err.rangeErrorMax);
        },
        f.seL4_AlignmentError => return 0,
        f.seL4_FailedLookup => {
            _ = setMR(thread, receiveIPCBuffer, 0, @intFromBool(err.failedLookupWasSource));
            return faults.setMRs_lookup_failure(thread, receiveIPCBuffer, f.current_lookup_fault, 1);
        },
        f.seL4_TruncatedMessage, f.seL4_DeleteFirst, f.seL4_RevokeFirst => return 0,
        f.seL4_NotEnoughMemory => return setMR(thread, receiveIPCBuffer, 0, err.memoryLeft),
        else => @panic("Invalid syscall error"),
    }
}

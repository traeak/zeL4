// SPDX-License-Identifier: GPL-2.0-only
//
// Ported from seL4 src/object/endpoint.c and include/object/endpoint.h
// (non-MCS):
//   Copyright 2014, General Dynamics C4 Systems

const std = @import("std");
const config = @import("config");
const s = @import("structures");
const shared = @import("shared_types");
const t = @import("../types.zig");
const f = @import("../api/failures.zig");
const sel4 = @import("../api/sel4.zig");
const st = @import("structures.zig");
const ks = @import("../model/statedata.zig");
const sd = @import("../arch/x86/model/statedata.zig");
const thread = @import("../kernel/thread.zig");
const tcbq = @import("tcb.zig");
const cnode = @import("cnode.zig");
const notification = @import("notification.zig");
const vspace = @import("../arch/x86/kernel/vspace.zig");

comptime {
    if (config.kernel_mcs) @compileError("MCS endpoints are not ported");
}

const tcb_t = st.tcb_t;
const tcb_queue_t = st.tcb_queue_t;
const endpoint_t = s.endpoint_t;
const cap_t = st.cap_t;

inline fn EP_REF(p: *const endpoint_t) t.word_t {
    return @intFromPtr(p);
}

inline fn EP_PTR(r: t.word_t) *endpoint_t {
    return @ptrFromInt(r);
}

// ---- include/object/endpoint.h ----

pub inline fn ep_ptr_get_queue(epptr: *const endpoint_t) tcb_queue_t {
    return .{
        .head = @ptrFromInt(epptr.ptr_get_epQueue_head()),
        .end = @ptrFromInt(epptr.ptr_get_epQueue_tail()),
    };
}

pub inline fn ep_ptr_set_queue(epptr: *endpoint_t, queue: tcb_queue_t) void {
    epptr.ptr_set_epQueue_head(@intFromPtr(queue.head));
    epptr.ptr_set_epQueue_tail(@intFromPtr(queue.end));
}

// ---- src/object/endpoint.c ----

pub fn sendIPC(
    blocking: bool,
    do_call: bool,
    badge: t.word_t,
    canGrant: bool,
    canGrantReply: bool,
    thread_: *tcb_t,
    epptr: *endpoint_t,
) void {
    switch (epptr.ptr_get_state()) {
        st.EPState_Idle, st.EPState_Send => {
            if (blocking) {
                // Set thread state to BlockedOnSend
                thread_.tcbState.ptr_set_tsType(st.ThreadState_BlockedOnSend);
                thread_.tcbState.ptr_set_blockingObject(EP_REF(epptr));
                thread_.tcbState.ptr_set_blockingIPCBadge(badge);
                thread_.tcbState.ptr_set_blockingIPCCanGrant(@intFromBool(canGrant));
                thread_.tcbState.ptr_set_blockingIPCCanGrantReply(@intFromBool(canGrantReply));
                thread_.tcbState.ptr_set_blockingIPCIsCall(@intFromBool(do_call));

                thread.scheduleTCB(thread_);

                // Place calling thread in endpoint queue
                var queue = ep_ptr_get_queue(epptr);
                queue = tcbq.tcbEPAppend(thread_, queue);
                epptr.ptr_set_state(st.EPState_Send);
                ep_ptr_set_queue(epptr, queue);
            }
        },
        st.EPState_Recv => {
            // Get the head of the endpoint queue.
            var queue = ep_ptr_get_queue(epptr);
            // Haskell error "Receive endpoint queue must not be empty"
            const dest = queue.head.?;

            // Dequeue the first TCB
            queue = tcbq.tcbEPDequeue(dest, queue);
            ep_ptr_set_queue(epptr, queue);

            if (queue.head == null) {
                epptr.ptr_set_state(st.EPState_Idle);
            }

            // Do the transfer
            thread.doIPCTransfer(thread_, epptr, badge, canGrant, dest);

            const replyCanGrant = dest.tcbState.ptr_get_blockingIPCCanGrant() != 0;

            thread.setThreadState(dest, st.ThreadState_Running);
            thread.possibleSwitchTo(dest);

            if (do_call) {
                if (canGrant or canGrantReply) {
                    tcbq.setupCallerCap(thread_, dest, replyCanGrant);
                } else {
                    thread.setThreadState(thread_, st.ThreadState_Inactive);
                }
            }
        },
        else => {},
    }
}

pub fn receiveIPC(thread_: *tcb_t, cap: cap_t, isBlocking: bool) void {
    // Haskell error "receiveIPC: invalid cap"
    std.debug.assert(cap.get_capType() == .endpoint_cap);

    const epptr = EP_PTR(cap.endpoint_cap_get_capEPPtr());

    // Check for anything waiting in the notification
    const ntfnPtr = thread_.tcbBoundNotification;
    if (ntfnPtr != null and ntfnPtr.?.ptr_get_state() == st.NtfnState_Active) {
        notification.completeSignal(ntfnPtr.?, thread_);
    } else {
        switch (epptr.ptr_get_state()) {
            st.EPState_Idle, st.EPState_Recv => {
                if (isBlocking) {
                    // Set thread state to BlockedOnReceive
                    thread_.tcbState.ptr_set_tsType(st.ThreadState_BlockedOnReceive);
                    thread_.tcbState.ptr_set_blockingObject(EP_REF(epptr));
                    thread_.tcbState.ptr_set_blockingIPCCanGrant(cap.endpoint_cap_get_capCanGrant());
                    thread.scheduleTCB(thread_);

                    // Place calling thread in endpoint queue
                    var queue = ep_ptr_get_queue(epptr);
                    queue = tcbq.tcbEPAppend(thread_, queue);
                    epptr.ptr_set_state(st.EPState_Recv);
                    ep_ptr_set_queue(epptr, queue);
                } else {
                    thread.doNBRecvFailedTransfer(thread_);
                }
            },
            st.EPState_Send => {
                // Get the head of the endpoint queue.
                var queue = ep_ptr_get_queue(epptr);
                // Haskell error "Send endpoint queue must not be empty"
                const sender = queue.head.?;

                // Dequeue the first TCB
                queue = tcbq.tcbEPDequeue(sender, queue);
                ep_ptr_set_queue(epptr, queue);

                if (queue.head == null) {
                    epptr.ptr_set_state(st.EPState_Idle);
                }

                // Get sender IPC details
                const badge = sender.tcbState.ptr_get_blockingIPCBadge();
                const canGrant = sender.tcbState.ptr_get_blockingIPCCanGrant() != 0;
                const canGrantReply = sender.tcbState.ptr_get_blockingIPCCanGrantReply() != 0;

                // Do the transfer
                thread.doIPCTransfer(sender, epptr, badge, canGrant, thread_);

                const do_call = sender.tcbState.ptr_get_blockingIPCIsCall() != 0;

                if (do_call) {
                    if (canGrant or canGrantReply) {
                        tcbq.setupCallerCap(sender, thread_, cap.endpoint_cap_get_capCanGrant() != 0);
                    } else {
                        thread.setThreadState(sender, st.ThreadState_Inactive);
                    }
                } else {
                    thread.setThreadState(sender, st.ThreadState_Running);
                    thread.possibleSwitchTo(sender);
                }
            },
            else => {},
        }
    }
}

pub fn replyFromKernel_error(thread_: *tcb_t) void {
    const ipcBuffer = vspace.lookupIPCBuffer(true, thread_);
    sd.setRegister(thread_, sd.badgeRegister, 0);
    const len = tcbq.setMRs_syscall_error(thread_, ipcBuffer);
    // (CONFIG_KERNEL_INVOCATION_REPORT_ERROR_IPC is off.)
    sd.setRegister(thread_, sd.msgInfoRegister, sel4.wordFromMessageInfo(
        shared.seL4_MessageInfo_t.new(f.current_syscall_error.type, 0, 0, len),
    ));
}

pub fn replyFromKernel_success_empty(thread_: *tcb_t) void {
    sd.setRegister(thread_, sd.badgeRegister, 0);
    sd.setRegister(thread_, sd.msgInfoRegister, sel4.wordFromMessageInfo(
        shared.seL4_MessageInfo_t.new(0, 0, 0, 0),
    ));
}

pub fn cancelIPC(tptr: *tcb_t) void {
    const state = &tptr.tcbState;

    switch (state.ptr_get_tsType()) {
        st.ThreadState_BlockedOnSend, st.ThreadState_BlockedOnReceive => {
            // blockedIPCCancel state
            const epptr = EP_PTR(state.ptr_get_blockingObject());

            // Haskell error "blockedIPCCancel: endpoint must not be idle"
            std.debug.assert(epptr.ptr_get_state() != st.EPState_Idle);

            // Dequeue TCB
            var queue = ep_ptr_get_queue(epptr);
            queue = tcbq.tcbEPDequeue(tptr, queue);
            ep_ptr_set_queue(epptr, queue);

            if (queue.head == null) {
                epptr.ptr_set_state(st.EPState_Idle);
            }

            thread.setThreadState(tptr, st.ThreadState_Inactive);
        },
        st.ThreadState_BlockedOnNotification => {
            notification.cancelSignal(tptr, @ptrFromInt(state.ptr_get_blockingObject()));
        },
        st.ThreadState_BlockedOnReply => {
            tptr.tcbFault = s.seL4_Fault_t.NullFault_new();

            // Get the reply cap slot
            const slot = st.TCB_PTR_CTE_PTR(tptr, st.tcbReply);

            const callerCap: ?*st.cte_t = @ptrFromInt(slot.cteMDBNode.get_mdbNext());
            if (callerCap) |c| {
                cnode.cteDeleteOne(c);
            }
        },
        else => {},
    }
}

pub fn cancelAllIPC(epptr: *endpoint_t) void {
    switch (epptr.ptr_get_state()) {
        st.EPState_Idle => {},
        else => {
            // Clear the queue and set all blocked threads to restart
            var thread_: ?*tcb_t = @ptrFromInt(epptr.ptr_get_epQueue_head());

            // Make endpoint idle
            epptr.ptr_set_state(st.EPState_Idle);
            epptr.ptr_set_epQueue_head(0);
            epptr.ptr_set_epQueue_tail(0);

            while (thread_) |th| : (thread_ = th.tcbEPNext) {
                thread.setThreadState(th, st.ThreadState_Restart);
                tcbq.tcbSchedEnqueue(th);
            }

            thread.rescheduleRequired();
        },
    }
}

pub fn cancelBadgedSends(epptr: *endpoint_t, badge: t.word_t) void {
    switch (epptr.ptr_get_state()) {
        st.EPState_Idle, st.EPState_Recv => {},
        st.EPState_Send => {
            var queue = ep_ptr_get_queue(epptr);

            // This is a de-optimisation for verification reasons: it allows
            // the contents of the endpoint queue to be ignored during the
            // loop.
            epptr.ptr_set_state(st.EPState_Idle);
            epptr.ptr_set_epQueue_head(0);
            epptr.ptr_set_epQueue_tail(0);

            var thread_ = queue.head;
            while (thread_) |th| {
                const b = th.tcbState.ptr_get_blockingIPCBadge();
                const next = th.tcbEPNext;

                if (b == badge) {
                    thread.setThreadState(th, st.ThreadState_Restart);
                    tcbq.tcbSchedEnqueue(th);
                    queue = tcbq.tcbEPDequeue(th, queue);
                }
                thread_ = next;
            }
            ep_ptr_set_queue(epptr, queue);

            if (queue.head != null) {
                epptr.ptr_set_state(st.EPState_Send);
            }
            thread.rescheduleRequired();
        },
        else => @panic("invalid EP state"),
    }
}

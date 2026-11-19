// SPDX-License-Identifier: GPL-2.0-only
//
// Ported from seL4 src/object/notification.c and include/object/notification.h
// (non-MCS):
//   Copyright 2014, General Dynamics C4 Systems

const std = @import("std");
const config = @import("config");
const s = @import("structures");
const t = @import("../types.zig");
const st = @import("structures.zig");
const sd = @import("../arch/x86/model/statedata.zig");
const thread = @import("../kernel/thread.zig");
const tcbq = @import("tcb.zig");
const endpoint = @import("endpoint.zig");

comptime {
    if (config.kernel_mcs) @compileError("MCS notifications are not ported");
    if (config.vtx) @compileError("VT-x signal delivery is not ported");
}

const tcb_t = st.tcb_t;
const tcb_queue_t = st.tcb_queue_t;
const notification_t = s.notification_t;
const cap_t = st.cap_t;

inline fn NTFN_REF(p: *const notification_t) t.word_t {
    return @intFromPtr(p);
}

inline fn NTFN_PTR(r: t.word_t) *notification_t {
    return @ptrFromInt(r);
}

inline fn ntfn_ptr_get_queue(ntfnPtr: *const notification_t) tcb_queue_t {
    return .{
        .head = @ptrFromInt(ntfnPtr.ptr_get_ntfnQueue_head()),
        .end = @ptrFromInt(ntfnPtr.ptr_get_ntfnQueue_tail()),
    };
}

inline fn ntfn_ptr_set_queue(ntfnPtr: *notification_t, ntfn_queue: tcb_queue_t) void {
    ntfnPtr.ptr_set_ntfnQueue_head(@intFromPtr(ntfn_queue.head));
    ntfnPtr.ptr_set_ntfnQueue_tail(@intFromPtr(ntfn_queue.end));
}

/// include/object/notification.h
pub inline fn ntfn_set_active(ntfnPtr: *notification_t, badge: t.word_t) void {
    ntfnPtr.ptr_set_state(st.NtfnState_Active);
    ntfnPtr.ptr_set_ntfnMsgIdentifier(badge);
}

pub fn sendSignal(ntfnPtr: *notification_t, badge: t.word_t) void {
    switch (ntfnPtr.ptr_get_state()) {
        st.NtfnState_Idle => {
            const tcb: ?*tcb_t = @ptrFromInt(ntfnPtr.ptr_get_ntfnBoundTCB());
            // Check if we are bound and that thread is waiting for a message
            if (tcb) |tc| {
                if (tc.tcbState.ptr_get_tsType() == st.ThreadState_BlockedOnReceive) {
                    // Send and start thread running
                    endpoint.cancelIPC(tc);
                    thread.setThreadState(tc, st.ThreadState_Running);
                    sd.setRegister(tc, sd.badgeRegister, badge);
                    thread.possibleSwitchTo(tc);
                } else {
                    // In particular, this path is taken when a thread is
                    // waiting on a reply cap since BlockedOnReply would also
                    // trigger this path. I.e, a thread with a bound
                    // notification will not be awakened by signals on that
                    // bound notification if it is in the middle of an
                    // seL4_Call.
                    ntfn_set_active(ntfnPtr, badge);
                }
            } else {
                ntfn_set_active(ntfnPtr, badge);
            }
        },
        st.NtfnState_Waiting => {
            var ntfn_queue = ntfn_ptr_get_queue(ntfnPtr);
            // Haskell error "WaitingNtfn Notification must have non-empty queue"
            const dest = ntfn_queue.head.?;

            // Dequeue TCB
            ntfn_queue = tcbq.tcbEPDequeue(dest, ntfn_queue);
            ntfn_ptr_set_queue(ntfnPtr, ntfn_queue);

            // set the thread state to idle if the queue is empty
            if (ntfn_queue.head == null) {
                ntfnPtr.ptr_set_state(st.NtfnState_Idle);
            }

            thread.setThreadState(dest, st.ThreadState_Running);
            sd.setRegister(dest, sd.badgeRegister, badge);
            thread.possibleSwitchTo(dest);
        },
        st.NtfnState_Active => {
            var badge2 = ntfnPtr.ptr_get_ntfnMsgIdentifier();
            badge2 |= badge;

            ntfnPtr.ptr_set_ntfnMsgIdentifier(badge2);
        },
        else => {},
    }
}

pub fn receiveSignal(thread_: *tcb_t, cap: cap_t, isBlocking: bool) void {
    const ntfnPtr = NTFN_PTR(cap.notification_cap_get_capNtfnPtr());

    switch (ntfnPtr.ptr_get_state()) {
        st.NtfnState_Idle, st.NtfnState_Waiting => {
            if (isBlocking) {
                // Block thread on notification object
                thread_.tcbState.ptr_set_tsType(st.ThreadState_BlockedOnNotification);
                thread_.tcbState.ptr_set_blockingObject(NTFN_REF(ntfnPtr));
                thread.scheduleTCB(thread_);

                // Enqueue TCB
                var ntfn_queue = ntfn_ptr_get_queue(ntfnPtr);
                ntfn_queue = tcbq.tcbEPAppend(thread_, ntfn_queue);

                ntfnPtr.ptr_set_state(st.NtfnState_Waiting);
                ntfn_ptr_set_queue(ntfnPtr, ntfn_queue);
            } else {
                thread.doNBRecvFailedTransfer(thread_);
            }
        },
        st.NtfnState_Active => {
            sd.setRegister(thread_, sd.badgeRegister, ntfnPtr.ptr_get_ntfnMsgIdentifier());
            ntfnPtr.ptr_set_state(st.NtfnState_Idle);
        },
        else => {},
    }
}

pub fn cancelAllSignals(ntfnPtr: *notification_t) void {
    if (ntfnPtr.ptr_get_state() == st.NtfnState_Waiting) {
        // Clear the queue and set all blocked threads to Restart
        var thread_: ?*tcb_t = @ptrFromInt(ntfnPtr.ptr_get_ntfnQueue_head());

        ntfnPtr.ptr_set_state(st.NtfnState_Idle);
        ntfnPtr.ptr_set_ntfnQueue_head(0);
        ntfnPtr.ptr_set_ntfnQueue_tail(0);

        while (thread_) |th| : (thread_ = th.tcbEPNext) {
            thread.setThreadState(th, st.ThreadState_Restart);
            tcbq.tcbSchedEnqueue(th);
        }
        thread.rescheduleRequired();
    }
}

pub fn cancelSignal(threadPtr: *tcb_t, ntfnPtr: *notification_t) void {
    // Haskell error "cancelSignal: notification object must be in a waiting" state
    std.debug.assert(ntfnPtr.ptr_get_state() == st.NtfnState_Waiting);

    // Dequeue TCB
    var ntfn_queue = ntfn_ptr_get_queue(ntfnPtr);
    ntfn_queue = tcbq.tcbEPDequeue(threadPtr, ntfn_queue);
    ntfn_ptr_set_queue(ntfnPtr, ntfn_queue);

    // Make notification object idle
    if (ntfn_queue.head == null) {
        ntfnPtr.ptr_set_state(st.NtfnState_Idle);
    }

    // Make thread inactive
    thread.setThreadState(threadPtr, st.ThreadState_Inactive);
}

pub fn completeSignal(ntfnPtr: *notification_t, tcb: ?*tcb_t) void {
    if (tcb != null and ntfnPtr.ptr_get_state() == st.NtfnState_Active) {
        const badge = ntfnPtr.ptr_get_ntfnMsgIdentifier();
        sd.setRegister(tcb.?, sd.badgeRegister, badge);
        ntfnPtr.ptr_set_state(st.NtfnState_Idle);
    } else {
        @panic("tried to complete signal with inactive notification object");
    }
}

inline fn doUnbindNotification(ntfnPtr: *notification_t, tcbptr: *tcb_t) void {
    ntfnPtr.ptr_set_ntfnBoundTCB(0);
    tcbptr.tcbBoundNotification = null;
}

pub fn unbindMaybeNotification(ntfnPtr: *notification_t) void {
    const boundTCB: ?*tcb_t = @ptrFromInt(ntfnPtr.ptr_get_ntfnBoundTCB());

    if (boundTCB) |b| {
        doUnbindNotification(ntfnPtr, b);
    }
}

pub fn unbindNotification(tcb: *tcb_t) void {
    const ntfnPtr = tcb.tcbBoundNotification;

    if (ntfnPtr) |n| {
        doUnbindNotification(n, tcb);
    }
}

pub fn bindNotification(tcb: *tcb_t, ntfnPtr: *notification_t) void {
    ntfnPtr.ptr_set_ntfnBoundTCB(@intFromPtr(tcb));
    tcb.tcbBoundNotification = ntfnPtr;
}

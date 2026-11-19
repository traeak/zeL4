// SPDX-License-Identifier: GPL-2.0-only
//
// Ported from seL4 src/object/tcb.c (scheduler queues, debug list, thread
// names):
//   Copyright 2014, General Dynamics C4 Systems
//
// M3 scope: what the scheduler and the boot code use. TCB invocations come
// with M4.

const std = @import("std");
const config = @import("config");
const t = @import("../types.zig");
const st = @import("structures.zig");
const ks = @import("../model/statedata.zig");

const tcb_t = st.tcb_t;
const tcb_queue_t = st.tcb_queue_t;

pub inline fn ready_queues_index(dom: t.word_t, prio: t.word_t) t.word_t {
    if (ks.numDomains > 1) return dom * config.num_priorities + prio;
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

fn addToBitmap(dom: t.word_t, prio: t.word_t) void {
    const l1index = prio_to_l1index(prio);
    const l1index_inverted = invert_l1index(l1index);
    ks.ksReadyQueuesL1Bitmap[dom] |= t.BIT(l1index);
    // The L1 index is inverted for the L2 lookup so that high-priority
    // threads' L2 words share a cache line with the L1 word.
    ks.ksReadyQueuesL2Bitmap[dom][l1index_inverted] |= t.BIT(prio & t.MASK(ks.wordRadix));
}

fn removeFromBitmap(dom: t.word_t, prio: t.word_t) void {
    const l1index = prio_to_l1index(prio);
    const l1index_inverted = invert_l1index(l1index);
    ks.ksReadyQueuesL2Bitmap[dom][l1index_inverted] &= ~t.BIT(prio & t.MASK(ks.wordRadix));
    if (ks.ksReadyQueuesL2Bitmap[dom][l1index_inverted] == 0) {
        ks.ksReadyQueuesL1Bitmap[dom] &= ~t.BIT(l1index);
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
        const queue = ks.ksReadyQueues[idx];
        if (tcb_queue_empty(queue)) addToBitmap(dom, prio);
        ks.ksReadyQueues[idx] = tcb_queue_prepend(queue, tcb);
        tcb.tcbState.ptr_set_tcbQueued(1);
    }
}

/// Add a TCB to the end of its scheduler queue.
pub fn tcbSchedAppend(tcb: *tcb_t) void {
    if (tcb.tcbState.get_tcbQueued() == 0) {
        const dom = tcb.tcbDomain;
        const prio = tcb.tcbPriority;
        const idx = ready_queues_index(dom, prio);
        const queue = ks.ksReadyQueues[idx];
        if (tcb_queue_empty(queue)) addToBitmap(dom, prio);
        ks.ksReadyQueues[idx] = tcb_queue_append(queue, tcb);
        tcb.tcbState.ptr_set_tcbQueued(1);
    }
}

/// Remove a TCB from its scheduler queue.
pub fn tcbSchedDequeue(tcb: *tcb_t) void {
    if (tcb.tcbState.get_tcbQueued() != 0) {
        const dom = tcb.tcbDomain;
        const prio = tcb.tcbPriority;
        const idx = ready_queues_index(dom, prio);
        const new_queue = tcb_queue_remove(ks.ksReadyQueues[idx], tcb);
        ks.ksReadyQueues[idx] = new_queue;
        tcb.tcbState.ptr_set_tcbQueued(0);
        if (tcb_queue_empty(new_queue)) removeFromBitmap(dom, prio);
    }
}

/// Prepend a TCB to the debug list of all TCBs.
pub fn tcbDebugAppend(tcb: *tcb_t) void {
    const debug_tcb = st.TCB_PTR_DEBUG_PTR(tcb);
    debug_tcb.tcbDebugPrev = null;
    debug_tcb.tcbDebugNext = ks.ksDebugTCBs;
    if (ks.ksDebugTCBs) |head| st.TCB_PTR_DEBUG_PTR(head).tcbDebugPrev = tcb;
    ks.ksDebugTCBs = tcb;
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

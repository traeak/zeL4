// SPDX-License-Identifier: GPL-2.0-only
//
// The big kernel lock. Ported from seL4 include/smp/lock.h and src/smp/lock.c:
//   Copyright 2020, Data61, CSIRO (ABN 41 687 119 230)
//
// On one core the NODE_LOCK functions do nothing, as upstream's macros.
//
// Upstream reads the shared words plainly between __atomic_thread_fence
// calls; here each such access is an atomic load or store with the fence's
// ordering, since Zig may otherwise move a plain load out of a loop.

const std = @import("std");
const config = @import("config");
const t = @import("../types.zig");
const hw = @import("../plat/pc99/hardware.zig");
const m = @import("../arch/x86/machine.zig");
const smp = @import("../arch/x86/64/model/smp.zig");
const ipi = @import("ipi.zig");

// CLH lock is FIFO lock for machines with coherent caches (coherent-FIFO lock).
// See ftp://ftp.cs.washington.edu/tr/1993/02/UW-CSE-93-02-02.pdf

pub const clh_req_state_t = enum(u32) {
    CLHState_Granted = 0,
    CLHState_Pending,
};

/// Lock request
pub const clh_req_t = extern struct {
    state: clh_req_state_t align(config.cache_ln_sz),
};

/// Our node (called "Process" in the paper)
pub const clh_node_t = extern struct {
    /// Used by predecessor to grant the lock to us.
    watch: ?*clh_req_t align(config.cache_ln_sz),
    /// Used to grant the lock to our successor.
    myreq: ?*clh_req_t,
    /// This is the software blocking IPI flag
    ipi: t.word_t,
};

/// EXCL_RES_GRANULE_SIZE is the cache line size on x86.
pub const clh_lock_t = extern struct {
    request: [config.max_num_nodes + 1]clh_req_t align(config.cache_ln_sz),
    node: [config.max_num_nodes]clh_node_t,

    tail: ?*clh_req_t,

    /// Global IPI state
    ipi: ipi.ipi_state_t,
};

comptime {
    // BKL_not_padded; the reference kernel's debug info (gdb ptype /o
    // clh_lock_t) has the same layout.
    std.debug.assert(@sizeOf(clh_lock_t) % config.cache_ln_sz == 0);
    std.debug.assert(@sizeOf(clh_req_t) == config.cache_ln_sz);
    std.debug.assert(@sizeOf(clh_node_t) == config.cache_ln_sz);
    std.debug.assert(@offsetOf(clh_node_t, "ipi") == 16);
    std.debug.assert(@offsetOf(clh_lock_t, "tail") ==
        (2 * config.max_num_nodes + 1) * config.cache_ln_sz);
    std.debug.assert(@offsetOf(clh_lock_t, "ipi") == @offsetOf(clh_lock_t, "tail") + 8);
    std.debug.assert(@offsetOf(ipi.ipi_state_t, "args") == 32);
}

pub var big_kernel_lock: clh_lock_t = std.mem.zeroes(clh_lock_t);

pub fn clh_lock_init() void {
    // Check if linker honoured alignment
    std.debug.assert(@intFromPtr(&big_kernel_lock) % config.cache_ln_sz == 0);
    for (0..config.max_num_nodes) |i| {
        big_kernel_lock.node[i].myreq = &big_kernel_lock.request[i];
    }

    // Initialize the CLH tail
    big_kernel_lock.request[config.max_num_nodes].state = .CLHState_Granted;
    big_kernel_lock.tail = &big_kernel_lock.request[config.max_num_nodes];
}

pub inline fn clh_is_ipi_pending(cpu: t.word_t) bool {
    // Assure IPI data is accessed only when this flag is set
    return @atomicLoad(t.word_t, &big_kernel_lock.node[cpu].ipi, .acquire) != 0;
}

pub inline fn clh_lock_acquire(irqPath: bool) void {
    const cpu = smp.getCurrentCPUIndex();
    const node = &big_kernel_lock.node[cpu];

    // Tell successor to wait
    @atomicStore(clh_req_state_t, &node.myreq.?.state, .CLHState_Pending, .monotonic);
    // Enqueue our request
    node.watch = @atomicRmw(?*clh_req_t, &big_kernel_lock.tail, .Xchg, node.myreq, .acq_rel);

    // Wait until predecessor finishes
    while (@atomicLoad(clh_req_state_t, &node.watch.?.state, .acquire) != .CLHState_Granted) {
        if (clh_is_ipi_pending(cpu)) {
            // we only handle irq_remote_call_ipi here as other type of IPIs
            // are async and could be delayed. 'handleIPI' may not return
            // based on value of the 'irqPath'.
            ipi.handleIPI(hw.irq_remote_call_ipi, irqPath);
            // We do not need to perform a memory release here as we would have only modified
            // local state that we do not need to make visible
        }
        m.arch_pause();
    }

    // make sure no resource access passes from this point (the acquire load
    // that ended the loop)
}

pub inline fn clh_lock_release() void {
    const node = &big_kernel_lock.node[smp.getCurrentCPUIndex()];

    // make sure no resource access passes from this point (the release store)

    // Pass lock to successor
    @atomicStore(clh_req_state_t, &node.myreq.?.state, .CLHState_Granted, .release);
    // Take ownership of watched request, to use next time we take the lock
    node.myreq = node.watch;
}

pub inline fn clh_is_self_in_queue() bool {
    return @atomicLoad(clh_req_state_t, &big_kernel_lock.node[smp.getCurrentCPUIndex()].myreq.?.state, .monotonic) == .CLHState_Pending;
}

pub inline fn NODE_LOCK(irqPath: bool) void {
    if (config.enable_smp_support) clh_lock_acquire(irqPath);
}

pub inline fn NODE_UNLOCK() void {
    if (config.enable_smp_support) clh_lock_release();
}

pub inline fn NODE_LOCK_IF(cond: bool, irqPath: bool) void {
    if (config.enable_smp_support) {
        if (cond) NODE_LOCK(irqPath);
    }
}

pub inline fn NODE_UNLOCK_IF_HELD() void {
    if (config.enable_smp_support) {
        if (clh_is_self_in_queue()) NODE_UNLOCK();
    }
}

pub inline fn NODE_LOCK_SYS() void {
    NODE_LOCK(false);
}

pub inline fn NODE_LOCK_IRQ() void {
    NODE_LOCK(true);
}

/// zeL4 only: a kernel entry that must hold the lock does. Without this a
/// missing NODE_LOCK shows only as a race between cores, since
/// NODE_UNLOCK_IF_HELD accepts a lock that was never taken.
pub inline fn assertHeld() void {
    if (config.enable_smp_support) std.debug.assert(clh_is_self_in_queue());
}

// SPDX-License-Identifier: GPL-2.0-only
//
// Inter-processor interrupts, the architecture-independent part (SMP only).
// Ported from seL4 src/smp/ipi.c and include/smp/ipi.h:
//   Copyright 2020, Data61, CSIRO (ABN 41 687 119 230)
//
// Differences from upstream: handleIPI reads the remote call and its
// arguments only once this core's IPI flag is set, and ipiStallCoreCallback
// saves the thread's FS and GS bases (see there).

const std = @import("std");
const config = @import("config");
const t = @import("../types.zig");
const f = @import("../api/failures.zig");
const io = @import("../machine/io.zig");
const hw = @import("../plat/pc99/hardware.zig");
const irq = @import("../plat/pc99/interrupt.zig");
const m = @import("../arch/x86/machine.zig");
const apic = @import("../arch/x86/kernel/apic.zig");
const arch_smp = @import("../arch/x86/model/smp.zig");
const arch_ipi = @import("../arch/x86/smp/ipi.zig");
const c_traps = @import("../arch/x86/64/c_traps.zig");
const smp = @import("../arch/x86/64/model/smp.zig");
const syscall = @import("../api/syscall.zig");
const thread = @import("../kernel/thread.zig");
const tcbq = @import("../object/tcb.zig");
const st = @import("../object/structures.zig");
const ks = @import("../model/statedata.zig");
const lock = @import("lock.zig");

const word_t = t.word_t;
const irq_t = irq.irq_t;
const IpiRemoteCall_t = arch_ipi.IpiRemoteCall_t;

/// Maximum number of parameters to remote function
pub const MAX_IPI_ARGS = 3;

pub const ipi_state_t = extern struct {
    /// IPI barrier for remote call synchronization
    count: word_t,
    globalsense: word_t,
    /// number of cores involved in IPI 'in progress'
    totalCoreBarrier: word_t,
    /// the remote call being requested
    remoteCall: IpiRemoteCall_t,
    /// data to be passed to the remote call function
    args: [MAX_IPI_ARGS]word_t,
};

inline fn bit(core: word_t) word_t {
    return @as(word_t, 1) << @intCast(core);
}

/// This function switches the core it is called on to the idle thread,
/// in order to avoid IPI storms. If the core is waiting on the lock, the actual
/// switch will not occur until the core attempts to obtain the lock, at which
/// point the core will capture the pending IPI, which is discarded.
///
/// The core who triggered the store is responsible for triggering a reschedule,
/// or this call will idle forever
pub fn ipiStallCoreCallback(irqPath: bool) void {
    const cpu = smp.getCurrentCPUIndex();
    const node = &lock.big_kernel_lock.node[cpu];

    // zeL4: save the thread's FS and GS bases before switching away from it.
    // Upstream leaves that to c_entry_hook, which runs only once the kernel
    // entry has the lock; a thread stalled while its entry waits for the lock
    // would lose a base it had set since its last entry.
    c_traps.c_entry_hook();

    if (lock.clh_is_self_in_queue() and !irqPath) {
        // The current thread is running as we would replace this thread with an idle thread
        //
        // The instruction should be re-executed if we are in kernel to handle syscalls.
        // Also, thread in 'ThreadState_RunningVM' should remain in same state.
        // Note that, 'ThreadState_Restart' does not always result in regenerating exception
        // if we are in kernel to handle them, e.g. hardware single step exception.
        if (ks.NODE_STATE().ksCurThread.tcbState.get_tsType() == st.ThreadState_Running) {
            thread.setThreadState(ks.NODE_STATE().ksCurThread, st.ThreadState_Restart);
        }

        tcbq.tcbSchedEnqueue(ks.NODE_STATE().ksCurThread); // SCHED_ENQUEUE_CURRENT_TCB
        thread.switchToIdleThread();
        ks.NODE_STATE().ksSchedulerAction = ks.SchedulerAction_ResumeCurrentThread;

        // Let the cpu requesting this IPI continue while we wait on the lock
        @atomicStore(word_t, &node.ipi, 0, .release);
        ipi_wait();

        // Continue waiting on lock
        while (@atomicLoad(lock.clh_req_state_t, &node.watch.?.state, .acquire) != .CLHState_Granted) {
            if (lock.clh_is_ipi_pending(cpu)) {
                // Multiple calls for similar reason could result in stack overflow
                std.debug.assert(lock.big_kernel_lock.ipi.remoteCall != .IpiRemoteCall_Stall);
                handleIPI(hw.irq_remote_call_ipi, irqPath);
            }
            m.arch_pause();
        }

        // make sure no resource access passes from this point (the acquire
        // load that ended the loop)

        // Start idle thread to capture the pending IPI
        thread.activateThread();
        c_traps.restore_user_context();
    } else {
        // We get here either without grabbing the lock from normal interrupt path or from
        // inside the lock while waiting to grab the lock for handling pending interrupt.
        // In latter case, we return to the 'clh_lock_acquire' to grab the lock and
        // handle the pending interrupt. Its valid as interrupts are async events!
        tcbq.tcbSchedEnqueue(ks.NODE_STATE().ksCurThread); // SCHED_ENQUEUE_CURRENT_TCB
        thread.switchToIdleThread();
        ks.NODE_STATE().ksSchedulerAction = ks.SchedulerAction_ResumeCurrentThread;
    }
}

pub fn ipi_wait() void {
    const ipi = &lock.big_kernel_lock.ipi;
    const cores = ipi.totalCoreBarrier;
    const localsense = @atomicLoad(word_t, &ipi.globalsense, .acquire);

    if (@atomicRmw(word_t, &ipi.count, .Add, 1, .acq_rel) == cores) {
        @atomicStore(word_t, &ipi.count, 0, .monotonic);
        @atomicStore(word_t, &ipi.globalsense, localsense +% 1, .release);
    }
    // Check globalsense instead of count to protect against a race where
    // a new IPI started before this core saw that the old one finished.
    while (localsense == @atomicLoad(word_t, &ipi.globalsense, .acquire)) {
        m.arch_pause();
    }
}

inline fn init_ipi_args(func: IpiRemoteCall_t, data1: word_t, data2: word_t, data3: word_t, mask: word_t) void {
    const ipi = &lock.big_kernel_lock.ipi;

    ipi.remoteCall = func;
    ipi.args[0] = data1;
    ipi.args[1] = data2;
    ipi.args[2] = data3;

    // get number of cores involved in this IPI
    ipi.totalCoreBarrier = @popCount(mask);
}

/// IPIs could be handled, both using hardware interrupts and software flag
/// in CLH lock. 'irqPath' is used to differentiate the caller path, i.e.
/// if it is called while waiting on the lock to handle the IRQ or not. The
/// remote call handler, would decide if 'handleIPI' should return base
/// on this value, as IRQs could be re/triggered asynchronous
pub fn handleIPI(irq_v: irq_t, irqPath: bool) void {
    const ipi = &lock.big_kernel_lock.ipi;

    if (irq_v == hw.irq_remote_call_ipi) {
        // zeL4: upstream reads the call and its arguments here and tests the
        // flag afterwards, in handleRemoteCall. A spurious interrupt (its
        // call was already served in the lock) comes here without the lock,
        // so another core can start a new call between the two, and this core
        // would run the old call and acknowledge the new one. Once the flag
        // is set the call cannot change until this core acknowledges it.
        if (!lock.clh_is_ipi_pending(smp.getCurrentCPUIndex())) return;
        arch_ipi.handleRemoteCall(ipi.remoteCall, ipi.args[0], ipi.args[1], ipi.args[2], irqPath);
    } else if (irq_v == hw.irq_reschedule_ipi) {
        thread.rescheduleRequired();
    } else {
        @panic("Invalid IPI");
    }
}

/// Run a synchronous function on all cores specified by mask. Return when target cores
/// have all executed the function. Caller must hold the lock.
pub fn doRemoteMaskOp(func: IpiRemoteCall_t, data1: word_t, data2: word_t, data3: word_t, mask_in: word_t) void {
    // make sure the current core is not set in the mask
    const mask = mask_in & ~bit(smp.getCurrentCPUIndex());

    // this may happen, e.g. the caller tries to map a pagetable in
    // newly created PD which has not been run yet. Guard against them!
    if (mask != 0) {
        init_ipi_args(func, data1, data2, data3, mask);

        // make sure no resource access passes from this point
        asm volatile ("" ::: .{ .memory = true });
        arch_ipi.ipi_send_mask(hw.irq_remote_call_ipi, mask, true);
        ipi_wait();
    }
}

/// Run a synchronous function on a core specified by cpu.
pub inline fn doRemoteOp(func: IpiRemoteCall_t, data1: word_t, data2: word_t, data3: word_t, cpu: word_t) void {
    doRemoteMaskOp(func, data1, data2, data3, bit(cpu));
}

// List of wrapper functions
//
// doRemote[Mask]Op0Arg: do remote operation without any argument
// doRemote[Mask]Op1Arg: do remote operation with one argument
// doRemote[Mask]Op2Arg: do remote operation with two arguments
// These should be used in favour of directly calling 'doRemote[Mask]Op'
// in case arguments change in future.

pub inline fn doRemoteMaskOp0Arg(func: IpiRemoteCall_t, mask: word_t) void {
    doRemoteMaskOp(func, 0, 0, 0, mask);
}

pub inline fn doRemoteMaskOp1Arg(func: IpiRemoteCall_t, data1: word_t, mask: word_t) void {
    doRemoteMaskOp(func, data1, 0, 0, mask);
}

pub inline fn doRemoteMaskOp2Arg(func: IpiRemoteCall_t, data1: word_t, data2: word_t, mask: word_t) void {
    doRemoteMaskOp(func, data1, data2, 0, mask);
}

pub inline fn doRemoteMaskOp3Arg(func: IpiRemoteCall_t, data1: word_t, data2: word_t, data3: word_t, mask: word_t) void {
    doRemoteMaskOp(func, data1, data2, data3, mask);
}

pub inline fn doRemoteOp0Arg(func: IpiRemoteCall_t, cpu: word_t) void {
    doRemoteOp(func, 0, 0, 0, cpu);
}

pub inline fn doRemoteOp1Arg(func: IpiRemoteCall_t, data1: word_t, cpu: word_t) void {
    doRemoteOp(func, data1, 0, 0, cpu);
}

pub inline fn doRemoteOp2Arg(func: IpiRemoteCall_t, data1: word_t, data2: word_t, cpu: word_t) void {
    doRemoteOp(func, data1, data2, 0, cpu);
}

pub inline fn doRemoteOp3Arg(func: IpiRemoteCall_t, data1: word_t, data2: word_t, data3: word_t, cpu: word_t) void {
    doRemoteOp(func, data1, data2, data3, cpu);
}

/// This is asynchronous call and could be called outside the lock.
/// Returns immediately.
pub fn doMaskReschedule(mask_in: word_t) void {
    // make sure the current core is not set in the mask
    const mask = mask_in & ~bit(smp.getCurrentCPUIndex());
    if (mask != 0) {
        arch_ipi.ipi_send_mask(hw.irq_reschedule_ipi, mask, false);
    }
}

/// Architecture independent function for sending handling pre-hardware-send IPIs
pub fn generic_ipi_send_mask(ipi: irq_t, mask_in: word_t, isBlocking: bool) void {
    var mask = mask_in;
    var nr_target_cores: usize = 0;
    var target_cores: [config.max_num_nodes]u16 = undefined;

    while (mask != 0) {
        const index: word_t = t.seL4_WordBits - 1 - @clz(mask);
        if (isBlocking) {
            // All writes before setting ipi to 1 must be observed,
            // as other cores may check the ipi flag at any moment.
            // IPI_MEM_BARRIER is too late to prevent reordering
            // between IPI data and flag reads.
            @atomicStore(word_t, &lock.big_kernel_lock.node[index].ipi, 1, .release);
            target_cores[nr_target_cores] = @intCast(index);
            nr_target_cores += 1;
        } else {
            apic.IPI_MEM_BARRIER();
            apic.ipi_send_target(ipi, arch_smp.cpuIndexToID(index));
        }
        mask &= ~bit(index);
    }

    if (0 < nr_target_cores) {
        // sending IPIs...
        apic.IPI_MEM_BARRIER();
        for (target_cores[0..nr_target_cores]) |core| {
            apic.ipi_send_target(ipi, arch_smp.cpuIndexToID(core));
        }
    }
}

/// Upstream supports this only on ARM.
pub fn handle_SysDebugSendIPI() f.exception_t {
    io.userError(@src(), "SysDebugSendIPI: not supported on this architecture", .{});
    syscall.halt();
}

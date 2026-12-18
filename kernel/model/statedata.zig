// SPDX-License-Identifier: GPL-2.0-only
//
// Architecture-independent kernel global state. Ported from seL4
// src/model/statedata.c, include/model/statedata.h, src/object/domain.c and
// include/object/domain.h:
//   Copyright 2014, General Dynamics C4 Systems
//   Copyright 2025, Indan Zupancic (domain schedule)

const std = @import("std");
const config = @import("config");
const t = @import("../types.zig");
const sel4 = @import("../api/sel4.zig");
const st = @import("../object/structures.zig");
const hw = @import("../plat/pc99/hardware.zig");
const asd = @import("../arch/x86/model/statedata.zig");
const smp64 = @import("../arch/x86/64/model/smp.zig");

const tcb_t = st.tcb_t;


// ---- ready queues ----

pub const wordRadix = 6;
pub const L2_BITMAP_SIZE = (config.num_priorities + t.seL4_WordBits - 1) / t.seL4_WordBits;
pub const NUM_READY_QUEUES = config.num_domains * config.num_priorities;
pub const numDomains = config.num_domains;

comptime {
    std.debug.assert(L2_BITMAP_SIZE - 1 <= t.seL4_WordBits);
}

// ---- per-node state (NODE_STATE) ----
//
// Upstream declares the node state as plain globals on one core and, with
// SMP, as fields of ksSMP[core].system (and the architecture's as
// ksSMP[core].cpu), reached through the NODE_STATE() macros. zeL4 keeps
// ksSMP in both configurations: NODE_STATE() is this core's entry, and on
// one core the index is the constant 0, so the accesses are to fixed
// addresses as before.

pub const nodeState_t = extern struct {
    ksReadyQueues: [NUM_READY_QUEUES]st.tcb_queue_t,
    ksReadyQueuesL1Bitmap: [config.num_domains]t.word_t,
    ksReadyQueuesL2Bitmap: [config.num_domains][L2_BITMAP_SIZE]t.word_t,
    /// The thread whose context the trap stubs save into. The entry
    /// assembly reads it through ksSMP (traps.zig).
    ksCurThread: *tcb_t,
    ksIdleThread: *tcb_t,
    /// What the scheduler does at the end of this kernel entry: resume the
    /// current thread, choose a new one, or switch to the given TCB.
    ksSchedulerAction: t.word_t,
    /// The thread whose state is in the FPU, if any.
    ksCurFPUOwner: ?*tcb_t,
    /// All TCBs, for debugging (CONFIG_DEBUG_BUILD).
    ksDebugTCBs: ?*tcb_t,
};

pub const SchedulerAction_ResumeCurrentThread: t.word_t = 0;
pub const SchedulerAction_ChooseNewThread: t.word_t = 1;

const nodeState_init: nodeState_t = .{
    .ksReadyQueues = @splat(.{ .head = null, .end = null }),
    .ksReadyQueuesL1Bitmap = @splat(0),
    .ksReadyQueuesL2Bitmap = @splat(@splat(0)),
    .ksCurThread = undefined,
    .ksIdleThread = undefined,
    .ksSchedulerAction = SchedulerAction_ResumeCurrentThread,
    .ksCurFPUOwner = null,
    .ksDebugTCBs = null,
};

/// include/arch/x86/arch/model/smp.h's smpStatedata_t (the architecture's
/// node state, then the generic one), one per node, each on its own cache
/// lines.
pub const smpStatedata_t = extern struct {
    /// Aligning the first field pads the struct to whole cache lines
    /// (upstream's PAD_TO_NEXT_CACHE_LN).
    cpu: asd.archNodeState_t align(config.cache_ln_sz),
    system: nodeState_t,
};

pub export var ksSMP: [config.max_num_nodes]smpStatedata_t align(config.cache_ln_sz) = @splat(.{
    .cpu = asd.archNodeState_init,
    .system = nodeState_init,
});

/// This node's index (CURRENT_CPU_INDEX()): 0 on one core. Under SMP it is
/// read through the GS base, so only after mode_init_tls.
pub inline fn CURRENT_CPU_INDEX() usize {
    if (!config.enable_smp_support) return 0;
    return smp64.getCurrentCPUIndex();
}

pub inline fn NODE_STATE_ON_CORE(core: usize) *nodeState_t {
    return &ksSMP[core].system;
}

pub inline fn NODE_STATE() *nodeState_t {
    return NODE_STATE_ON_CORE(CURRENT_CPU_INDEX());
}

// ---- threads ----

pub var ksNumCPUs: t.word_t = 0;

pub var ksWorkUnitsCompleted: t.word_t = 0;

// ---- interrupts ----

pub const INT_STATE_ARRAY_SIZE = hw.maxIRQ + 1;
pub const IRQ_CNODE_SLOT_BITS = 8;

pub var intStateIRQTable: [INT_STATE_ARRAY_SIZE]st.irq_state_t = @splat(0);
pub var intStateIRQNode: [1 << IRQ_CNODE_SLOT_BITS]st.cte_t align(1 << (IRQ_CNODE_SLOT_BITS + sel4.seL4_SlotBits)) = std.mem.zeroes([1 << IRQ_CNODE_SLOT_BITS]st.cte_t);

comptime {
    std.debug.assert(INT_STATE_ARRAY_SIZE * @sizeOf(st.cte_t) <= @sizeOf(@TypeOf(intStateIRQNode)));
}

// ---- domains ----

pub var ksCurDomain: st.dom_t = 0;
pub var ksDomainTime: t.word_t = 0;
pub var ksDomScheduleIdx: t.word_t = 0;
pub var ksDomScheduleStart: t.word_t = 0;

/// Domain schedule entries: domain in the top 8 bits, duration (in kernel
/// ticks) below. A zero entry ends the schedule.
pub const dschedule_t = u64;
pub var ksDomSchedule: [config.num_domain_schedules]dschedule_t = @splat(0);

pub const DSCHED_DOMAIN_BITS = 8;
pub const DSCHED_DOMAIN_SHIFT = 64 - DSCHED_DOMAIN_BITS;
pub const DSCHED_MAX_DURATION: u64 = std.math.maxInt(u64) >> DSCHED_DOMAIN_BITS;
pub const DSCHED_DURATION_MASK = DSCHED_MAX_DURATION;

pub inline fn dschedule_make(domain: st.dom_t, duration: u64) dschedule_t {
    return (domain << DSCHED_DOMAIN_SHIFT) | duration;
}

pub inline fn dschedule_domain(sched: dschedule_t) st.dom_t {
    return sched >> DSCHED_DOMAIN_SHIFT;
}

pub inline fn dschedule_duration(sched: dschedule_t) u64 {
    return sched & DSCHED_DURATION_MASK;
}

pub inline fn dschedule_is_end_marker(index: t.word_t) bool {
    return ksDomSchedule[index] == 0;
}

// ---- the idle thread ----

/// Storage for the idle thread's TCB object, laid out like any other TCB
/// object (CNode half, then tcb_t at TCB_OFFSET).
pub var ksIdleThreadTCB: [config.max_num_nodes][1 << sel4.seL4_TCBBits]u8 align(1 << sel4.seL4_TCBBits) linksection("._idle_thread") = @splat(@splat(0));

// ---- kernel entry tracking (CONFIG_DEBUG_BUILD) ----

/// The reason for the current kernel entry, printed by halt() and fault
/// reports. Packed exactly as upstream's kernel_entry_t bitfield.
pub const entry_type_t = enum(u3) {
    Entry_Unknown = 0,
    Entry_Interrupt = 1,
    Entry_UnknownSyscall = 2,
    Entry_UserLevelFault = 3,
    Entry_DebugFault = 4,
    Entry_VMFault = 5,
    Entry_Syscall = 6,
    Entry_VMExit = 7,
};

pub const kernel_entry_t = packed struct(u64) {
    path: u3 = 0,
    /// The union: either { core:3, word:26 } or { syscall_no:4, cap_type:5,
    /// is_fastpath:1, invocation_tag:19 }, overlaid on the same 29 bits.
    rest: u29 = 0,
    _pad: u32 = 0,

    pub fn setPath(e: *kernel_entry_t, p: entry_type_t) void {
        e.path = @backingInt(p);
    }
    pub fn word(e: kernel_entry_t) u26 {
        return @truncate(e.rest >> 3);
    }
    pub fn setWord(e: *kernel_entry_t, w: u64) void {
        e.rest = (e.rest & 0b111) | (@as(u29, @as(u26, @truncate(w))) << 3);
    }
    pub fn syscallNo(e: kernel_entry_t) u4 {
        return @truncate(e.rest);
    }
    pub fn setSyscallNo(e: *kernel_entry_t, n: u64) void {
        e.rest = (e.rest & ~@as(u29, 0xf)) | @as(u4, @truncate(n));
    }
    pub fn capType(e: kernel_entry_t) u5 {
        return @truncate(e.rest >> 4);
    }
    pub fn setCapType(e: *kernel_entry_t, c: u64) void {
        e.rest = (e.rest & ~(@as(u29, 0x1f) << 4)) | (@as(u29, @as(u5, @truncate(c))) << 4);
    }
    pub fn setIsFastpath(e: *kernel_entry_t, f: bool) void {
        e.rest = (e.rest & ~(@as(u29, 1) << 9)) | (@as(u29, @intFromBool(f)) << 9);
    }
    pub fn invocationTag(e: kernel_entry_t) u19 {
        return @truncate(e.rest >> 10);
    }
    pub fn setInvocationTag(e: *kernel_entry_t, l: u64) void {
        e.rest = (e.rest & ~(@as(u29, 0x7ffff) << 10)) | (@as(u29, @as(u19, @truncate(l))) << 10);
    }
};

pub var ksKernelEntry: kernel_entry_t = .{};

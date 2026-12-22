// SPDX-License-Identifier: GPL-2.0-only
//
// The IPC fastpath: seL4_Call and seL4_ReplyRecv with a short message and no
// caps, straight to a thread that is waiting. Anything else goes to the
// slowpath, which must do the same work with the same result. Ported from
// seL4 src/fastpath/fastpath.c, include/fastpath/fastpath.h and
// include/arch/x86/arch/64/mode/fastpath/fastpath.h:
//   Copyright 2014, General Dynamics C4 Systems
//   Copyright 2020, Data61, CSIRO (ABN 41 687 119 230)
//
// Configuration: no MCS, no signal or exception fastpath (upstream has them
// for AArch64 only), syscall (not sysenter), the SKIM window on one core
// only, no IBRS.
//
// Differences from upstream:
// - Upstream forms the pointers `dest` and `cap_pd` before it checks that
//   they are valid. Here they stay words until the check has passed.
// - A thread whose registers were written while it was blocked takes the
//   slowpath (marked "zeL4:"; PLAN.md, "IPC fastpath").

const std = @import("std");
const config = @import("config");
const api = @import("api");
const s = @import("structures");
const shared = @import("shared_types");
const t = @import("../types.zig");
const hw = @import("../plat/pc99/hardware.zig");
const st = @import("../object/structures.zig");
const ks = @import("../model/statedata.zig");
const sd = @import("../arch/x86/model/statedata.zig");
const rs = @import("../arch/x86/64/machine/registerset.zig");
const m = @import("../arch/x86/machine.zig");
const vspace = @import("../arch/x86/kernel/vspace.zig");
const arch_thread = @import("../arch/x86/kernel/thread.zig");
const c_traps = @import("../arch/x86/64/c_traps.zig");
const thread = @import("../kernel/thread.zig");
const fpu = @import("../machine/fpu.zig");
const stack = @import("../machine/stack.zig");
const lock = @import("../smp/lock.zig");
const tlb_bitmap = @import("../arch/x86/kernel/tlb_bitmap.zig");

const word_t = t.word_t;
const cap_t = st.cap_t;
const cte_t = st.cte_t;
const tcb_t = st.tcb_t;
const endpoint_t = s.endpoint_t;
const wordBits = t.seL4_WordBits;

comptime {
    if (config.kernel_mcs) @compileError("the MCS fastpath is not ported");
    if (config.hardware_debug_api) @compileError("the fastpath does not restore debug registers");
    if (!config.syscall) @compileError("the fastpath with sysenter is not ported");
    if (!config.kernel_x86_ibrs_none) @compileError("only KERNEL_X86_IBRS=ibrs_none is ported");
}

/// zeL4 only: how often each half of the fastpath was taken, for the report
/// when the kernel halts (debug builds). Changed with the kernel lock held.
pub var zel4_calls: word_t = 0;
pub var zel4_reply_recvs: word_t = 0;

const SysCall = @backingInt(api.syscall_t.SysCall);
const SysReplyRecv = @backingInt(api.syscall_t.SysReplyRecv);

// ---- include/fastpath/fastpath.h ----

/// Fastpath cap lookup. Returns a null_cap on failure.
inline fn lookup_fp(cap_in: cap_t, cptr: word_t) cap_t {
    var cap = cap_in;
    var bits: word_t = 0;

    if (cap.get_capType() != .cnode_cap) {
        @branchHint(.unlikely);
        return cap_t.null_cap_new();
    }

    while (true) {
        const guardBits = cap.cnode_cap_get_capCNodeGuardSize();
        const radixBits = cap.cnode_cap_get_capCNodeRadix();
        // No shift here reaches wordBits: the loop ends at bits == wordBits,
        // guardBits is a 6-bit field, and a CNode has at least two slots.
        std.debug.assert(radixBits != 0);
        const cptr2 = cptr << @intCast(bits);

        const capGuard = cap.cnode_cap_get_capCNodeGuard();

        // Check the guard. Depth mismatch check is deferred.
        // The 32MinusGuardSize encoding contains an exception
        // when the guard is 0, when 32MinusGuardSize will be
        // reported as 0 also. In this case we skip the check
        if (guardBits != 0 and cptr2 >> @intCast(wordBits - guardBits) != capGuard) {
            @branchHint(.unlikely);
            return cap_t.null_cap_new();
        }

        const radix = cptr2 << @intCast(guardBits) >> @intCast(wordBits - radixBits);
        const slot = st.SLOT_PTR(cap.cnode_cap_get_capCNodePtr(), radix);

        cap = slot.cap;
        bits += guardBits + radixBits;

        if (!(bits < wordBits and cap.get_capType() == .cnode_cap)) break;
    }

    if (wordBits < bits) {
        @branchHint(.unlikely);
        // Depth mismatch. We've overshot wordBits bits. The lookup we've done is
        // safe, but wouldn't be allowed by the slowpath.
        return cap_t.null_cap_new();
    }

    return cap;
}

// make sure the fastpath functions conform with structure_*.bf (the comptime
// block at the end of this file)
inline fn thread_state_ptr_set_tsType_np(ts_ptr: *s.thread_state_t, tsType: word_t) void {
    ts_ptr.words[0] = tsType;
}

inline fn thread_state_ptr_mset_blockingObject_tsType(ts_ptr: *s.thread_state_t, ep_ref: word_t, tsType: word_t) void {
    ts_ptr.words[0] = ep_ref | tsType;
}

inline fn cap_reply_cap_ptr_new_np(cap_ptr: *cap_t, capReplyCanGrant: word_t, capReplyMaster: word_t, capTCBPtr: word_t) void {
    cap_ptr.words[1] = capTCBPtr;
    cap_ptr.words[0] = capReplyMaster | (capReplyCanGrant << 1) |
        (@as(word_t, @backingInt(s.cap_tag_t.reply_cap)) << 59);
}

inline fn endpoint_ptr_mset_epQueue_tail_state(ep_ptr: *endpoint_t, epQueue_tail: word_t, state: word_t) void {
    ep_ptr.words[0] = epQueue_tail | state;
}

inline fn endpoint_ptr_set_epQueue_head_np(ep_ptr: *endpoint_t, epQueue_head: word_t) void {
    ep_ptr.words[1] = epQueue_head;
}

// ---- include/arch/x86/arch/64/mode/fastpath/fastpath.h ----

// seL4 is always in the top of memory, so the high bits of pointers are always 1.
// The autogenerated unpacking code doesn't know that, however, so will try to
// conditionally sign extend (in 64-bit mode), which wastes cycles in the fast
// path. Instead, we can do the unpacking ourselves and explicitly set the high
// bits.

inline fn endpoint_ptr_get_epQueue_tail_fp(ep_ptr: *const endpoint_t) word_t {
    const ret = ep_ptr.words[0] & 0xfffffffffffc;
    return if (ret != 0) ret | hw.PPTR_BASE else 0;
}

inline fn cap_vtable_cap_get_vspace_root_fp(vtable_cap: cap_t) word_t {
    return vtable_cap.words[1];
}

inline fn vspace_root_getMappedASID_fp(vtable_cap: cap_t) word_t {
    return @as(u32, @truncate(vtable_cap.words[0]));
}

inline fn switchToThread_fp(thread_: *tcb_t, vroot: *vspace.vspace_root_t, stored_hw_asid: word_t) void {
    const new_vroot = hw.pptr_to_paddr(@intFromPtr(vroot));
    // the asid is the 12-bit PCID
    const asid = stored_hw_asid & 0xfff;
    const next_cr3 = vspace.makeCR3(new_vroot, asid);
    if (vspace.getCurrentUserCR3().words[0] != next_cr3.words[0]) {
        if (config.enable_smp_support) tlb_bitmap.tlb_bitmap_set(vroot, ks.CURRENT_CPU_INDEX());
        vspace.setCurrentUserCR3(next_cr3);
    }

    if (config.enable_smp_support) arch_thread.setCurrentThreadUserContext(thread_);

    fpu.lazyFPURestore(thread_);

    // IBPB and RSB flushing on context switch are not configured.

    ks.NODE_STATE().ksCurThread = thread_;
}

inline fn mdb_node_ptr_mset_mdbNext_mdbRevocable_mdbFirstBadged(node_ptr: *st.mdb_node_t, mdbNext: word_t, mdbRevocable: word_t, mdbFirstBadged: word_t) void {
    node_ptr.words[1] = mdbNext | (mdbRevocable << 1) | mdbFirstBadged;
}

inline fn mdb_node_ptr_set_mdbPrev_np(node_ptr: *st.mdb_node_t, mdbPrev: word_t) void {
    node_ptr.words[0] = mdbPrev;
}

inline fn isValidVTableRoot_fp(vspace_root_cap: cap_t) bool {
    // Check the cap is a pml4_cap, and that it is mapped. The fields are next
    // to each other, so they can be read and checked in parallel
    return vspace_root_cap.words[0] >> (64 - 6) == (@as(word_t, @backingInt(s.cap_tag_t.pml4_cap)) << 1) | 0x1;
}

inline fn fastpath_copy_mrs(length: word_t, src: *tcb_t, dest: *tcb_t) void {
    // assuming that length <= n_msgRegisters
    // (the message registers simply increment; see the end of this file)
    for (0..length) |i| {
        const reg = rs.msgRegisters[0] + i;
        sd.setRegister(dest, reg, sd.getRegister(src, reg));
    }
}

/// This is an accelerated check that msgLength, which appears
/// in the bottom of the msgInfo word, is <= 4 and that msgExtraCaps
/// which appears above it is zero. We are assuming that n_msgRegisters == 4
/// for this check to be useful. By masking out the bottom 3 bits, we are
/// really checking that n + 3 <= MASK(3), i.e. n + 3 <= 7 or n <= 4.
inline fn fastpath_mi_check(msgInfo: word_t) bool {
    return ((msgInfo & t.MASK(msgLengthBits + msgExtraCapBits)) + 3) & ~t.MASK(3) != 0;
}

const msgLengthBits = 7; // seL4_MsgLengthBits
const msgExtraCapBits = 2; // seL4_MsgExtraCapBits

inline fn fastpath_reply_cap_check(cap: cap_t) bool {
    return cap.get_capType() == .reply_cap;
}

inline fn fastpath_restore(badge: word_t, msgInfo: word_t, cur_thread: *tcb_t) noreturn {
    stack.checkCanary(ks.CURRENT_CPU_INDEX());
    // Interrupts are off all the way through, so none can be pending
    // (restore_user_context handles those the slowpath let in).
    std.debug.assert(sd.ARCH_NODE_STATE().x86KSPendingInterrupt == hw.int_invalid);
    c_traps.c_exit_hook();

    lock.NODE_UNLOCK();

    if (config.kernel_skim_window) {
        // see restore_user_context for a full explanation of why we do this
        const irqstack = &sd.x64KSIRQStack[ks.CURRENT_CPU_INDEX()];
        irqstack[0] = 0;
        irqstack[1] = 0;
        irqstack[2] = 0;
        irqstack[3] = 0;
        irqstack[4] = 0;
        irqstack[5] = 0;
    }

    const next_cr3 = c_traps.userCR3BeforeSwapgs();
    if (config.enable_smp_support) m.swapgs();

    const sysret_asm =
        \\# Set our stack pointer to the top of the tcb so we can efficiently pop
        \\movq %[regs], %%rsp
        \\popq %%rax
        \\popq %%rbx
        \\popq %%rbp
        \\popq %%r12
        \\popq %%r13
        \\popq %%r14
        \\popq %%rdx
        \\popq %%r10
        \\popq %%r8
        \\popq %%r9
        \\popq %%r15
        \\# restore RFLAGS
        \\popq %%r11
        \\# Restore NextIP
        \\
    ++ c_traps.pop_rcx_load_user_cr3 ++
        \\# clear RSP to not leak information to the user
        \\xor %%rsp, %%rsp
        \\sysretq
    ;
    if (c_traps.skim_smp) asm volatile (sysret_asm
        :
        : [regs] "r" (&cur_thread.tcbArch.tcbContext.registers[sd.RAX]),
          [badge] "{rdi}" (badge),
          [info] "{rsi}" (msgInfo),
          [cr3] "{rcx}" (next_cr3),
        : .{ .memory = true }) else asm volatile (sysret_asm
        :
        : [regs] "r" (&cur_thread.tcbArch.tcbContext.registers[sd.RAX]),
          [badge] "{rdi}" (badge),
          [info] "{rsi}" (msgInfo),
        : .{ .memory = true });
    unreachable;
}

/// zeL4: whether the thread's last kernel entry was its syscall, so that
/// sysret can resume it. TCB_WriteRegisters and TCB_CopyRegisters on a
/// blocked thread clear this to ask for a full restore (by iretq), since
/// sysret leaves out rsp, rcx and r11. Upstream's fastpath doesn't look and
/// loses the written values.
inline fn resumesBySysret(tcb: *const tcb_t) bool {
    return tcb.tcbArch.tcbContext.registers[sd.Error] == ~@as(word_t, 0);
}

// ---- src/fastpath/fastpath.c ----

pub fn fastpath_call(cptr: word_t, msgInfo: word_t) noreturn {
    const cur = ks.NODE_STATE().ksCurThread;

    // Get message info, length, and fault type.
    const info: shared.seL4_MessageInfo_t = .{ .words = .{msgInfo} };
    const length = info.get_length();

    // Check there's no extra caps, the length is ok and there's no
    // saved fault.
    if (fastpath_mi_check(msgInfo) or cur.tcbFault.get_seL4_FaultType() != .NullFault) {
        @branchHint(.unlikely);
        c_traps.slowpath(SysCall);
    }

    // Lookup the cap
    const ep_cap = lookup_fp(st.TCB_PTR_CTE_PTR(cur, st.tcbCTable).cap, cptr);

    // Check it's an endpoint
    if (ep_cap.get_capType() != .endpoint_cap or ep_cap.endpoint_cap_get_capCanSend() == 0) {
        @branchHint(.unlikely);
        c_traps.slowpath(SysCall);
    }

    // Get the endpoint address
    const ep_ptr: *endpoint_t = @ptrFromInt(ep_cap.endpoint_cap_get_capEPPtr());

    // Get the destination thread, which is only going to be valid
    // if the endpoint is valid.
    const dest_ref = ep_ptr.ptr_get_epQueue_head();

    // Check that there's a thread waiting to receive
    if (ep_ptr.ptr_get_state() != st.EPState_Recv) {
        @branchHint(.unlikely);
        c_traps.slowpath(SysCall);
    }
    const dest = st.TCB_PTR(dest_ref);

    // Get destination thread.
    const newVTable = st.TCB_PTR_CTE_PTR(dest, st.tcbVTable).cap;

    // Get vspace root.
    const cap_pd_ref = cap_vtable_cap_get_vspace_root_fp(newVTable);

    // Ensure that the destination has a valid VTable.
    if (!isValidVTableRoot_fp(newVTable)) {
        @branchHint(.unlikely);
        c_traps.slowpath(SysCall);
    }

    // Need to test that the ASID is still valid
    const asid = vspace_root_getMappedASID_fp(newVTable);
    const asid_map = vspace.findMapForASID(asid);
    if (asid_map.get_type() != .asid_map_vspace or
        asid_map.asid_map_vspace_get_vspace_root() != cap_pd_ref)
    {
        @branchHint(.unlikely);
        c_traps.slowpath(SysCall);
    }
    const cap_pd: *vspace.vspace_root_t = @ptrFromInt(cap_pd_ref);

    // let the compiler optimise this out for 1 domain
    const dom = if (ks.numDomains != 1) ks.ksCurDomain else 0;
    // ensure only the idle thread or lower prio threads are present in the scheduler
    if (dest.tcbPriority < cur.tcbPriority and !thread.isHighestPrio(dom, dest.tcbPriority)) {
        @branchHint(.unlikely);
        c_traps.slowpath(SysCall);
    }

    // Ensure that the endpoint has has grant or grant-reply rights so that we can
    // create the reply cap
    if (ep_cap.endpoint_cap_get_capCanGrant() == 0 and ep_cap.endpoint_cap_get_capCanGrantReply() == 0) {
        @branchHint(.unlikely);
        c_traps.slowpath(SysCall);
    }

    // Ensure the original caller is in the current domain and can be scheduled directly.
    if (ks.numDomains != 1 and dest.tcbDomain != ks.ksCurDomain) {
        @branchHint(.unlikely);
        c_traps.slowpath(SysCall);
    }

    // Ensure both threads have the same affinity
    if (config.enable_smp_support and cur.tcbAffinity != dest.tcbAffinity) {
        @branchHint(.unlikely);
        c_traps.slowpath(SysCall);
    }

    // zeL4: see resumesBySysret.
    if (!resumesBySysret(dest)) {
        @branchHint(.unlikely);
        c_traps.slowpath(SysCall);
    }

    // --- POINT OF NO RETURN ---
    //
    // At this stage, we have committed to performing the IPC.
    if (config.debug_build) zel4_calls += 1;

    // Dequeue the destination.
    endpoint_ptr_set_epQueue_head_np(ep_ptr, @intFromPtr(dest.tcbEPNext));
    if (dest.tcbEPNext) |next| {
        @branchHint(.unlikely);
        next.tcbEPPrev = null;
    } else {
        endpoint_ptr_mset_epQueue_tail_state(ep_ptr, 0, st.EPState_Idle);
    }

    const badge = ep_cap.endpoint_cap_get_capEPBadge();

    // Unlink dest <-> reply, link src (cur thread) <-> reply
    thread_state_ptr_set_tsType_np(&cur.tcbState, st.ThreadState_BlockedOnReply);
    // Get sender reply slot
    const replySlot = st.TCB_PTR_CTE_PTR(cur, st.tcbReply);

    // Get dest caller slot
    const callerSlot = st.TCB_PTR_CTE_PTR(dest, st.tcbCaller);

    // Insert reply cap
    const replyCanGrant = dest.tcbState.get_blockingIPCCanGrant();
    cap_reply_cap_ptr_new_np(&callerSlot.cap, replyCanGrant, 0, st.TCB_REF(cur));
    mdb_node_ptr_set_mdbPrev_np(&callerSlot.cteMDBNode, st.CTE_REF(replySlot));
    mdb_node_ptr_mset_mdbNext_mdbRevocable_mdbFirstBadged(&replySlot.cteMDBNode, st.CTE_REF(callerSlot), 1, 1);

    fastpath_copy_mrs(length, cur, dest);

    // Dest thread is set Running, but not queued.
    thread_state_ptr_set_tsType_np(&dest.tcbState, st.ThreadState_Running);
    switchToThread_fp(dest, cap_pd, asid);

    fastpath_restore(badge, info.set_capsUnwrapped(0).words[0], ks.NODE_STATE().ksCurThread);
}

pub fn fastpath_reply_recv(cptr: word_t, msgInfo: word_t) noreturn {
    const cur = ks.NODE_STATE().ksCurThread;

    // Get message info and length
    const info: shared.seL4_MessageInfo_t = .{ .words = .{msgInfo} };
    const length = info.get_length();

    // Check there's no extra caps, the length is ok and there's no
    // saved fault.
    if (fastpath_mi_check(msgInfo) or cur.tcbFault.get_seL4_FaultType() != .NullFault) {
        @branchHint(.unlikely);
        c_traps.slowpath(SysReplyRecv);
    }

    // Lookup the cap
    const ep_cap = lookup_fp(st.TCB_PTR_CTE_PTR(cur, st.tcbCTable).cap, cptr);

    // Check it's an endpoint
    if (ep_cap.get_capType() != .endpoint_cap or ep_cap.endpoint_cap_get_capCanReceive() == 0) {
        @branchHint(.unlikely);
        c_traps.slowpath(SysReplyRecv);
    }

    // Check there is nothing waiting on the notification
    if (cur.tcbBoundNotification) |ntfn| {
        if (ntfn.ptr_get_state() == st.NtfnState_Active) {
            @branchHint(.unlikely);
            c_traps.slowpath(SysReplyRecv);
        }
    }

    // Get the endpoint address
    const ep_ptr: *endpoint_t = @ptrFromInt(ep_cap.endpoint_cap_get_capEPPtr());

    // Check that there's not a thread waiting to send
    if (ep_ptr.ptr_get_state() == st.EPState_Send) {
        @branchHint(.unlikely);
        c_traps.slowpath(SysReplyRecv);
    }

    // Only reply if the reply cap is valid.
    const callerSlot = st.TCB_PTR_CTE_PTR(cur, st.tcbCaller);
    const callerCap = callerSlot.cap;
    if (!fastpath_reply_cap_check(callerCap)) {
        @branchHint(.unlikely);
        c_traps.slowpath(SysReplyRecv);
    }

    // Determine who the caller is.
    const caller = st.TCB_PTR(callerCap.reply_cap_get_capTCBPtr());

    // Check that the caller has not faulted, in which case a fault
    // reply is generated instead.
    if (caller.tcbFault.get_seL4_FaultType() != .NullFault) {
        @branchHint(.unlikely);
        c_traps.slowpath(SysReplyRecv);
    }

    // Get destination thread.
    const newVTable = st.TCB_PTR_CTE_PTR(caller, st.tcbVTable).cap;

    // Get vspace root.
    const cap_pd_ref = cap_vtable_cap_get_vspace_root_fp(newVTable);

    // Ensure that the destination has a valid MMU.
    if (!isValidVTableRoot_fp(newVTable)) {
        @branchHint(.unlikely);
        c_traps.slowpath(SysReplyRecv);
    }

    // Need to test that the ASID is still valid
    const asid = vspace_root_getMappedASID_fp(newVTable);
    const asid_map = vspace.findMapForASID(asid);
    if (asid_map.get_type() != .asid_map_vspace or
        asid_map.asid_map_vspace_get_vspace_root() != cap_pd_ref)
    {
        @branchHint(.unlikely);
        c_traps.slowpath(SysReplyRecv);
    }
    const cap_pd: *vspace.vspace_root_t = @ptrFromInt(cap_pd_ref);

    // Ensure the original caller can be scheduled directly.
    const dom = if (ks.numDomains != 1) ks.ksCurDomain else 0;
    if (!thread.isHighestPrio(dom, caller.tcbPriority)) {
        @branchHint(.unlikely);
        c_traps.slowpath(SysReplyRecv);
    }

    // Ensure the original caller is in the current domain and can be scheduled directly.
    if (ks.numDomains != 1 and caller.tcbDomain != ks.ksCurDomain) {
        @branchHint(.unlikely);
        c_traps.slowpath(SysReplyRecv);
    }

    // Ensure both threads have the same affinity
    if (config.enable_smp_support and cur.tcbAffinity != caller.tcbAffinity) {
        @branchHint(.unlikely);
        c_traps.slowpath(SysReplyRecv);
    }

    // zeL4: see resumesBySysret.
    if (!resumesBySysret(caller)) {
        @branchHint(.unlikely);
        c_traps.slowpath(SysReplyRecv);
    }

    // --- POINT OF NO RETURN ---
    //
    // At this stage, we have committed to performing the IPC.
    if (config.debug_build) zel4_reply_recvs += 1;

    // Set thread state to BlockedOnReceive
    thread_state_ptr_mset_blockingObject_tsType(&cur.tcbState, @intFromPtr(ep_ptr), st.ThreadState_BlockedOnReceive);
    cur.tcbState.ptr_set_blockingIPCCanGrant(ep_cap.endpoint_cap_get_capCanGrant());

    // Place the thread in the endpoint queue
    const endpointTail = endpoint_ptr_get_epQueue_tail_fp(ep_ptr);
    if (endpointTail == 0) {
        cur.tcbEPPrev = null;
        cur.tcbEPNext = null;

        // Set head/tail of queue and endpoint state.
        endpoint_ptr_set_epQueue_head_np(ep_ptr, st.TCB_REF(cur));
        endpoint_ptr_mset_epQueue_tail_state(ep_ptr, st.TCB_REF(cur), st.EPState_Recv);
    } else {
        @branchHint(.unlikely);
        // Append current thread onto the queue.
        const tail = st.TCB_PTR(endpointTail);
        tail.tcbEPNext = cur;
        cur.tcbEPPrev = tail;
        cur.tcbEPNext = null;

        // Update tail of queue.
        endpoint_ptr_mset_epQueue_tail_state(ep_ptr, st.TCB_REF(cur), st.EPState_Recv);
    }

    // Delete the reply cap.
    mdb_node_ptr_mset_mdbNext_mdbRevocable_mdbFirstBadged(
        &st.CTE_PTR(callerSlot.cteMDBNode.get_mdbPrev()).cteMDBNode,
        0,
        1,
        1,
    );
    callerSlot.cap = cap_t.null_cap_new();
    callerSlot.cteMDBNode = st.nullMDBNode;

    // There's no fault, so straight to the transfer.

    // Replies don't have a badge.
    const badge = 0;

    fastpath_copy_mrs(length, cur, caller);

    // Dest thread is set Running, but not queued.
    thread_state_ptr_set_tsType_np(&caller.tcbState, st.ThreadState_Running);
    switchToThread_fp(caller, cap_pd, asid);

    fastpath_restore(badge, info.set_capsUnwrapped(0).words[0], ks.NODE_STATE().ksCurThread);
}

// ---- the hand-packed words against the generated accessors ----

comptime {
    @setEvalBranchQuota(10000);
    const assert = std.debug.assert;
    const ref: word_t = hw.PPTR_BASE + 0x123400;
    const ref2: word_t = hw.PPTR_BASE + 0x567800;

    // thread_state_t: word 0 holds the state and the object, nothing else.
    var ts = s.thread_state_t.new(5, 1, 1, 1, 1, ref, st.ThreadState_BlockedOnReceive);
    const ts1 = ts.words[1];
    thread_state_ptr_set_tsType_np(&ts, st.ThreadState_BlockedOnReply);
    assert(ts.get_tsType() == st.ThreadState_BlockedOnReply);
    thread_state_ptr_mset_blockingObject_tsType(&ts, ref2, st.ThreadState_BlockedOnReceive);
    assert(ts.get_tsType() == st.ThreadState_BlockedOnReceive);
    assert(ts.get_blockingObject() == ref2);
    assert(ts.words[1] == ts1 and ts.words[2] == 5);

    // Reply caps.
    for (0..2) |grant| {
        var cap = cap_t.null_cap_new();
        cap_reply_cap_ptr_new_np(&cap, grant, 0, ref);
        const want = cap_t.reply_cap_new(grant, 0, ref);
        assert(cap.words[0] == want.words[0] and cap.words[1] == want.words[1]);
        assert(fastpath_reply_cap_check(cap));
    }

    // Endpoints.
    var ep: endpoint_t = .{ .words = .{ 0, 0 } };
    assert(endpoint_ptr_get_epQueue_tail_fp(&ep) == 0);
    endpoint_ptr_set_epQueue_head_np(&ep, ref);
    endpoint_ptr_mset_epQueue_tail_state(&ep, ref2, st.EPState_Recv);
    assert(ep.ptr_get_epQueue_head() == ref);
    assert(ep.ptr_get_epQueue_tail() == ref2);
    assert(endpoint_ptr_get_epQueue_tail_fp(&ep) == ref2);
    assert(ep.ptr_get_state() == st.EPState_Recv);

    // MDB nodes.
    var node = st.nullMDBNode;
    mdb_node_ptr_set_mdbPrev_np(&node, ref);
    mdb_node_ptr_mset_mdbNext_mdbRevocable_mdbFirstBadged(&node, ref2, 1, 1);
    assert(node.get_mdbPrev() == ref and node.get_mdbNext() == ref2);
    assert(node.get_mdbRevocable() == 1 and node.get_mdbFirstBadged() == 1);

    // VTable caps.
    const pml4 = cap_t.pml4_cap_new(0xabc, ref, 1);
    assert(isValidVTableRoot_fp(pml4));
    assert(vspace_root_getMappedASID_fp(pml4) == 0xabc);
    assert(cap_vtable_cap_get_vspace_root_fp(pml4) == pml4.pml4_cap_get_capPML4BasePtr());
    assert(!isValidVTableRoot_fp(cap_t.pml4_cap_new(0, ref, 0)));
    assert(!isValidVTableRoot_fp(cap_t.null_cap_new()));

    // Message info, and the registers fastpath_copy_mrs takes in order.
    assert(rs.n_msgRegisters == 4);
    for (rs.msgRegisters, 0..) |reg, i| assert(reg == rs.msgRegisters[0] + i);
    const infoNew = shared.seL4_MessageInfo_t.new;
    assert(!fastpath_mi_check(infoNew(~@as(word_t, 0) >> 12, 7, 0, 4).words[0]));
    assert(fastpath_mi_check(infoNew(0, 0, 0, 5).words[0]));
    assert(fastpath_mi_check(infoNew(0, 0, 0, 120).words[0]));
    assert(fastpath_mi_check(infoNew(0, 0, 1, 0).words[0]));
    assert(fastpath_mi_check(infoNew(0, 0, 3, 4).words[0]));
}

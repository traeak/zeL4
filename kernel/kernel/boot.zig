// SPDX-License-Identifier: GPL-2.0-only
//
// Architecture-independent boot: free memory, the root server's objects,
// untyped caps and the bootinfo frame. Ported from seL4 src/kernel/boot.c and
// include/kernel/boot.h:
//   Copyright 2014, General Dynamics C4 Systems

const std = @import("std");
const config = @import("config");
const t = @import("../types.zig");
const io = @import("../machine/io.zig");
const hw = @import("../plat/pc99/hardware.zig");
const sel4 = @import("../api/sel4.zig");
const st = @import("../object/structures.zig");
const ks = @import("../model/statedata.zig");
const cnode = @import("../object/cnode.zig");
const objecttype = @import("../object/objecttype.zig");
const tcbq = @import("../object/tcb.zig");
const thread = @import("thread.zig");
const vspace = @import("../arch/x86/kernel/vspace.zig");
const athread = @import("../arch/x86/kernel/thread.zig");

const cap_t = st.cap_t;
const tcb_t = st.tcb_t;

comptime {
    if (config.kernel_mcs) @compileError("MCS is not ported");
}

pub const MAX_NUM_FREEMEM_REG = 16;
/// Upstream: MAX_NUM_FREEMEM_REG + CONFIG_MAX_NUM_IOAPIC + MAX_NUM_DRHU + 2.
/// MAX_NUM_DRHU is 0 here (no IOMMU support yet).
pub const MAX_NUM_RESV_REG = MAX_NUM_FREEMEM_REG + config.max_num_ioapic + 0 + 2;

const REG_EMPTY: t.region_t = .{ .start = 0, .end = 0 };

pub const ndks_boot_t = struct {
    reserved: [MAX_NUM_RESV_REG]t.p_region_t = undefined,
    resv_count: t.word_t = 0,
    freemem: [MAX_NUM_FREEMEM_REG]t.region_t = @splat(REG_EMPTY),
    bi_frame: *sel4.seL4_BootInfo = undefined,
    slot_pos_cur: sel4.seL4_SlotPos = 0,
};

pub var ndks_boot: ndks_boot_t = .{};

pub const rootserver_mem_t = struct {
    cnode: t.pptr_t = 0,
    vspace: t.pptr_t = 0,
    asid_pool: t.pptr_t = 0,
    ipc_buf: t.pptr_t = 0,
    boot_info: t.pptr_t = 0,
    extra_bi: t.pptr_t = 0,
    tcb: t.pptr_t = 0,
    paging: t.region_t = REG_EMPTY,
};

pub var rootserver: rootserver_mem_t = .{};
var rootserver_mem: t.region_t = REG_EMPTY;

pub inline fn is_reg_empty(reg: t.region_t) bool {
    return reg.start == reg.end;
}

pub inline fn paddr_to_pptr_reg(p_reg: t.p_region_t) t.region_t {
    return .{ .start = hw.paddr_to_pptr(p_reg.start), .end = hw.paddr_to_pptr(p_reg.end) };
}

pub inline fn pptr_to_paddr_reg(reg: t.region_t) t.p_region_t {
    return .{ .start = hw.pptr_to_paddr(reg.start), .end = hw.pptr_to_paddr(reg.end) };
}

/// The number of paging structures covering `bits` of address range needed
/// for `v_reg`.
pub fn get_n_paging(v_reg: t.v_region_t, bits: t.word_t) t.word_t {
    const start = t.ROUND_DOWN(v_reg.start, bits);
    const end = t.ROUND_UP(v_reg.end, bits);
    return (end - start) / t.BIT(bits);
}

/// Allocate a page-table-sized structure from rootserver.paging.
pub fn it_alloc_paging() t.pptr_t {
    const allocated = rootserver.paging.start;
    rootserver.paging.start += t.BIT(sel4.seL4_PageTableBits);
    std.debug.assert(rootserver.paging.start <= rootserver.paging.end);
    return allocated;
}

extern const ki_boot_end: u8;

/// The physical region of the boot-only part of the kernel image, which can
/// be reused once booting has finished.
pub fn get_p_reg_kernel_img_boot() t.p_region_t {
    return .{
        .start = hw.kpptr_to_paddr(hw.KERNEL_ELF_BASE),
        .end = hw.kpptr_to_paddr(&ki_boot_end),
    };
}

// ---- reserved and free memory ----

fn merge_regions() void {
    // Walk through reserved regions and see if any can be merged.
    var top: t.word_t = 0;
    var i: t.word_t = 1;
    while (i < ndks_boot.resv_count) : (i += 1) {
        if (ndks_boot.reserved[top].end == ndks_boot.reserved[i].start) {
            ndks_boot.reserved[top].end = ndks_boot.reserved[i].end;
        } else {
            top += 1;
            ndks_boot.reserved[top] = ndks_boot.reserved[i];
        }
    }
    ndks_boot.resv_count = if (0 < ndks_boot.resv_count) top + 1 else 0;
}

pub fn reserve_region(reg: t.p_region_t) bool {
    std.debug.assert(reg.start <= reg.end);
    if (reg.start == reg.end) return true;

    // Keep the regions in order.
    var i: t.word_t = 0;
    while (i < ndks_boot.resv_count) : (i += 1) {
        // Try to merge the region into an existing one.
        if (ndks_boot.reserved[i].start == reg.end) {
            ndks_boot.reserved[i].start = reg.start;
            merge_regions();
            return true;
        }
        if (ndks_boot.reserved[i].end == reg.start) {
            ndks_boot.reserved[i].end = reg.end;
            merge_regions();
            return true;
        }
        // Otherwise find where it goes.
        if (reg.end < ndks_boot.reserved[i].start) {
            if (MAX_NUM_RESV_REG <= ndks_boot.resv_count + 1) {
                io.printf("Can't mark region 0x{x}-0x{x} as reserved, try increasing MAX_NUM_RESV_REG (currently {d})\n", .{ reg.start, reg.end, MAX_NUM_RESV_REG });
                return false;
            }
            var j = ndks_boot.resv_count;
            while (i < j) : (j -= 1) ndks_boot.reserved[j] = ndks_boot.reserved[j - 1];
            ndks_boot.reserved[i] = reg;
            ndks_boot.resv_count += 1;
            return true;
        }
    }
    if (i + 1 == MAX_NUM_RESV_REG) {
        io.printf("Can't mark region 0x{x}-0x{x} as reserved, try increasing MAX_NUM_RESV_REG (currently {d})\n", .{ reg.start, reg.end, MAX_NUM_RESV_REG });
        return false;
    }
    ndks_boot.reserved[i] = reg;
    ndks_boot.resv_count += 1;
    return true;
}

fn insert_region(reg: t.region_t) bool {
    std.debug.assert(reg.start <= reg.end);
    if (is_reg_empty(reg)) return true;
    for (&ndks_boot.freemem) |*fm| {
        if (is_reg_empty(fm.*)) {
            _ = reserve_region(pptr_to_paddr_reg(reg));
            fm.* = reg;
            return true;
        }
    }
    // Running out of slots is not fatal (allocation may fail later), but
    // debug builds treat it as an error, as upstream does.
    io.printf("no free memory slot left for [{x}..{x}), consider increasing MAX_NUM_FREEMEM_REG ({d})\n", .{ reg.start, reg.end, MAX_NUM_FREEMEM_REG });
    std.debug.assert(false);
    return false;
}

fn alloc_rootserver_obj(size_bits: t.word_t, n: t.word_t) t.pptr_t {
    const allocated = rootserver_mem.start;
    // allocated memory must be aligned
    std.debug.assert(allocated % t.BIT(size_bits) == 0);
    rootserver_mem.start += n * t.BIT(size_bits);
    // we must not have run out of memory
    std.debug.assert(rootserver_mem.start <= rootserver_mem.end);
    const p: [*]u8 = @ptrFromInt(allocated);
    @memset(p[0 .. n * t.BIT(size_bits)], 0);
    return allocated;
}

fn rootserver_max_size_bits(extra_bi_size_bits: t.word_t) t.word_t {
    const cnode_size_bits = config.root_cnode_size_bits + sel4.seL4_SlotBits;
    const max = @max(cnode_size_bits, sel4.seL4_VSpaceBits);
    return @max(max, extra_bi_size_bits);
}

fn calculate_rootserver_size(it_v_reg: t.v_region_t, extra_bi_size_bits: t.word_t) t.word_t {
    // work out how much memory we need for root server objects
    var size = t.BIT(config.root_cnode_size_bits + sel4.seL4_SlotBits);
    size += t.BIT(sel4.seL4_TCBBits); // root thread tcb
    size += t.BIT(sel4.seL4_PageBits); // ipc buf
    size += t.BIT(sel4.seL4_BootInfoFrameBits); // boot info
    size += t.BIT(sel4.seL4_ASIDPoolBits);
    size += if (0 < extra_bi_size_bits) t.BIT(extra_bi_size_bits) else 0;
    size += t.BIT(sel4.seL4_VSpaceBits); // root vspace
    // seL4_PageTableBits is the size of all non-top-level paging structures
    return size + vspace.arch_get_n_paging(it_v_reg) * t.BIT(sel4.seL4_PageTableBits);
}

fn maybe_alloc_extra_bi(cmp_size_bits: t.word_t, extra_bi_size_bits: t.word_t) void {
    if (cmp_size_bits <= extra_bi_size_bits and rootserver.extra_bi == 0) {
        rootserver.extra_bi = alloc_rootserver_obj(extra_bi_size_bits, 1);
    }
}

/// Allocate all root server objects from `start`, largest first so each is
/// aligned to its size.
fn create_rootserver_objects(start: t.pptr_t, it_v_reg: t.v_region_t, extra_bi_size_bits: t.word_t) void {
    // the largest object: the PD, the root cnode, or the extra boot info
    const cnode_size_bits = config.root_cnode_size_bits + sel4.seL4_SlotBits;
    const max = rootserver_max_size_bits(extra_bi_size_bits);
    const size = calculate_rootserver_size(it_v_reg, extra_bi_size_bits);
    rootserver_mem.start = start;
    rootserver_mem.end = start + size;

    maybe_alloc_extra_bi(max, extra_bi_size_bits);

    // The root cnode is at least 4k, so it could be larger or smaller than a pd.
    if (sel4.seL4_VSpaceBits < cnode_size_bits) {
        rootserver.cnode = alloc_rootserver_obj(cnode_size_bits, 1);
        maybe_alloc_extra_bi(sel4.seL4_VSpaceBits, extra_bi_size_bits);
        rootserver.vspace = alloc_rootserver_obj(sel4.seL4_VSpaceBits, 1);
    } else {
        rootserver.vspace = alloc_rootserver_obj(sel4.seL4_VSpaceBits, 1);
        maybe_alloc_extra_bi(cnode_size_bits, extra_bi_size_bits);
        rootserver.cnode = alloc_rootserver_obj(cnode_size_bits, 1);
    }

    // At this point we are up to creating 4k objects, the minimum size of
    // extra_bi, so this is the last chance to allocate it.
    maybe_alloc_extra_bi(sel4.seL4_PageBits, extra_bi_size_bits);
    comptime std.debug.assert(sel4.seL4_ASIDPoolBits == sel4.seL4_PageBits);
    rootserver.asid_pool = alloc_rootserver_obj(sel4.seL4_ASIDPoolBits, 1);
    rootserver.ipc_buf = alloc_rootserver_obj(sel4.seL4_PageBits, 1);
    // The boot info size must be one page; the allocation order relies on it.
    comptime std.debug.assert(sel4.seL4_BootInfoFrameBits == sel4.seL4_PageBits);
    rootserver.boot_info = alloc_rootserver_obj(sel4.seL4_BootInfoFrameBits, 1);

    if (sel4.seL4_PageTableBits <= sel4.seL4_TCBBits) {
        rootserver.tcb = alloc_rootserver_obj(sel4.seL4_TCBBits, 1);
    }

    // paging structures are 4k on every arch except aarch32 (1k)
    const n = vspace.arch_get_n_paging(it_v_reg);
    rootserver.paging.start = alloc_rootserver_obj(sel4.seL4_PageTableBits, n);
    rootserver.paging.end = rootserver.paging.start + n * t.BIT(sel4.seL4_PageTableBits);

    if (sel4.seL4_TCBBits < sel4.seL4_PageTableBits) {
        rootserver.tcb = alloc_rootserver_obj(sel4.seL4_TCBBits, 1);
    }

    // we should have allocated all our memory
    std.debug.assert(rootserver_mem.start == rootserver_mem.end);
}

// ---- the root CNode and its caps ----

pub fn write_slot(slot_ptr: *st.cte_t, cap: cap_t) void {
    slot_ptr.cap = cap;
    slot_ptr.cteMDBNode = st.nullMDBNode;
    slot_ptr.cteMDBNode.ptr_set_mdbRevocable(1);
    slot_ptr.cteMDBNode.ptr_set_mdbFirstBadged(1);
}

comptime {
    // The root CNode must fit all the initial caps and not cover all of memory.
    std.debug.assert(config.root_cnode_size_bits < 32 - sel4.seL4_SlotBits and
        sel4.seL4_NumInitialCaps <= (1 << config.root_cnode_size_bits) and
        sel4.seL4_PageBits - sel4.seL4_SlotBits <= config.root_cnode_size_bits);
    // Domain scheduler assumptions.
    std.debug.assert(1 <= config.num_domains and config.num_domains <= 256);
    std.debug.assert(1 <= config.num_priorities and config.num_priorities <= 256);
}

pub fn create_root_cnode() cap_t {
    const cap = cap_t.cnode_cap_new(
        config.root_cnode_size_bits, // radix
        t.seL4_WordBits - config.root_cnode_size_bits, // guard size
        0, // guard
        rootserver.cnode, // pptr
    );
    // write the root CNode cap into the root CNode
    write_slot(st.SLOT_PTR(rootserver.cnode, sel4.seL4_CapInitThreadCNode), cap);
    return cap;
}

pub fn create_domain_cap(root_cnode_cap: cap_t) void {
    write_slot(st.SLOT_PTR(st.pptr_of_cap(root_cnode_cap), sel4.seL4_CapDomain), cap_t.domain_cap_new());
}

pub fn create_ipcbuf_frame_cap(root_cnode_cap: cap_t, pd_cap: cap_t, vptr: t.vptr_t) cap_t {
    clearMemory(rootserver.ipc_buf, t.PAGE_BITS);
    // create a cap of it and write it into the root CNode
    const cap = vspace.create_mapped_it_frame_cap(pd_cap, rootserver.ipc_buf, vptr, vspace.IT_ASID, false, false);
    write_slot(st.SLOT_PTR(st.pptr_of_cap(root_cnode_cap), sel4.seL4_CapInitThreadIPCBuffer), cap);
    return cap;
}

pub fn create_bi_frame_cap(root_cnode_cap: cap_t, pd_cap: cap_t, vptr: t.vptr_t) void {
    // create a cap of it and write it into the root CNode
    const cap = vspace.create_mapped_it_frame_cap(pd_cap, rootserver.boot_info, vptr, vspace.IT_ASID, false, false);
    write_slot(st.SLOT_PTR(st.pptr_of_cap(root_cnode_cap), sel4.seL4_CapBootInfoFrame), cap);
}

/// 0 for no extra bootinfo; otherwise at least seL4_PageBits, rounded up.
pub fn calculate_extra_bi_size_bits(extra_size: t.word_t) t.word_t {
    if (extra_size == 0) return 0;
    const clzl_ret = @clz(t.ROUND_UP(extra_size, sel4.seL4_PageBits));
    var msb = sel4.seL4_WordBits - 1 - clzl_ret;
    // If the region is bigger than a page, overallocate rather than under.
    if (t.BIT(msb) < extra_size) msb += 1;
    return msb;
}

pub fn clearMemory(ptr: t.pptr_t, bits: t.word_t) void {
    const p: [*]u8 = @ptrFromInt(ptr);
    @memset(p[0..t.BIT(bits)], 0);
}

pub fn populate_bi_frame(node_id: t.word_t, num_nodes: t.word_t, ipcbuf_vptr: t.vptr_t, extra_bi_size: t.word_t) void {
    // clear boot info memory
    clearMemory(rootserver.boot_info, sel4.seL4_BootInfoFrameBits);
    if (extra_bi_size != 0) {
        clearMemory(rootserver.extra_bi, calculate_extra_bi_size_bits(extra_bi_size));
    }
    // initialise bootinfo-related global state
    const bi: *sel4.seL4_BootInfo = @ptrFromInt(rootserver.boot_info);
    bi.nodeID = node_id;
    bi.numNodes = num_nodes;
    bi.numIOPTLevels = 0;
    bi.ipcBuffer = ipcbuf_vptr;
    bi.initThreadCNodeSizeBits = config.root_cnode_size_bits;
    bi.initThreadDomain = 0;
    bi.extraLen = extra_bi_size;

    ndks_boot.bi_frame = bi;
    ndks_boot.slot_pos_cur = sel4.seL4_NumInitialCaps;
}

pub fn provide_cap(root_cnode_cap: cap_t, cap: cap_t) bool {
    if (t.BIT(config.root_cnode_size_bits) <= ndks_boot.slot_pos_cur) {
        io.printf("ERROR: can't add another cap, all {d} (=2^CONFIG_ROOT_CNODE_SIZE_BITS) slots used\n", .{t.BIT(config.root_cnode_size_bits)});
        return false;
    }
    write_slot(st.SLOT_PTR(st.pptr_of_cap(root_cnode_cap), ndks_boot.slot_pos_cur), cap);
    ndks_boot.slot_pos_cur += 1;
    return true;
}

pub const create_frames_of_region_ret_t = struct {
    region: sel4.seL4_SlotRegion,
    success: bool,
};

pub fn create_frames_of_region(root_cnode_cap: cap_t, pd_cap: cap_t, reg: t.region_t, do_map: bool, pv_offset: t.sword_t) create_frames_of_region_ret_t {
    const slot_pos_before = ndks_boot.slot_pos_cur;
    var f = reg.start;
    while (f < reg.end) : (f += t.BIT(t.PAGE_BITS)) {
        const frame_cap = if (do_map)
            vspace.create_mapped_it_frame_cap(pd_cap, f, hw.pptr_to_paddr(f -% @as(t.word_t, @bitCast(pv_offset))), vspace.IT_ASID, false, true)
        else
            vspace.create_unmapped_it_frame_cap(f, false);
        if (!provide_cap(root_cnode_cap, frame_cap)) {
            return .{ .region = .{ .start = 0, .end = 0 }, .success = false };
        }
    }
    return .{ .region = .{ .start = slot_pos_before, .end = ndks_boot.slot_pos_cur }, .success = true };
}

pub fn create_it_asid_pool(root_cnode_cap: cap_t) cap_t {
    const ap_cap = cap_t.asid_pool_cap_new(st.ASID_HIGH(vspace.IT_ASID) << st.asidLowBits, rootserver.asid_pool);
    write_slot(st.SLOT_PTR(st.pptr_of_cap(root_cnode_cap), sel4.seL4_CapInitThreadASIDPool), ap_cap);
    // create ASID control cap
    write_slot(st.SLOT_PTR(st.pptr_of_cap(root_cnode_cap), sel4.seL4_CapASIDControl), cap_t.asid_control_cap_new());
    return ap_cap;
}

// ---- threads ----

pub fn create_idle_thread() void {
    for (0..config.max_num_nodes) |i| {
        // The idle TCB object must start zeroed, like any object from
        // untyped (upstream: zero-filled BSS).
        @memset(&ks.ksIdleThreadTCB[i], 0);
        const pptr: t.pptr_t = @intFromPtr(&ks.ksIdleThreadTCB[i]);
        ks.NODE_STATE_ON_CORE(i).ksIdleThread = st.TCB_PTR(pptr + st.TCB_OFFSET);
        thread.configureIdleThread(ks.NODE_STATE_ON_CORE(i).ksIdleThread);
        if (config.debug_build) tcbq.setThreadName(ks.NODE_STATE_ON_CORE(i).ksIdleThread, "idle_thread");
        if (config.enable_smp_support) ks.NODE_STATE_ON_CORE(i).ksIdleThread.tcbAffinity = i;
    }
}

pub fn create_initial_thread(root_cnode_cap: cap_t, it_pd_cap: cap_t, ui_v_entry: t.vptr_t, bi_frame_vptr: t.vptr_t, ipcbuf_vptr: t.vptr_t, ipcbuf_cap: cap_t) ?*tcb_t {
    const tcb = st.TCB_PTR(rootserver.tcb + st.TCB_OFFSET);
    tcb.tcbTimeSlice = config.time_slice;

    athread.Arch_initContext(&tcb.tcbArch.tcbContext);

    // derive a copy of the IPC buffer cap for inserting
    const dc_ret = objecttype.deriveCap(st.SLOT_PTR(st.pptr_of_cap(root_cnode_cap), sel4.seL4_CapInitThreadIPCBuffer), ipcbuf_cap);
    if (dc_ret.status != .EXCEPTION_NONE) {
        io.printf("Failed to derive copy of IPC Buffer\n", .{});
        return null;
    }

    // initialise TCB (corresponds directly to abstract specification)
    cnode.cteInsert(root_cnode_cap, st.SLOT_PTR(st.pptr_of_cap(root_cnode_cap), sel4.seL4_CapInitThreadCNode), st.SLOT_PTR(rootserver.tcb, st.tcbCTable));
    cnode.cteInsert(it_pd_cap, st.SLOT_PTR(st.pptr_of_cap(root_cnode_cap), sel4.seL4_CapInitThreadVSpace), st.SLOT_PTR(rootserver.tcb, st.tcbVTable));
    cnode.cteInsert(dc_ret.cap, st.SLOT_PTR(st.pptr_of_cap(root_cnode_cap), sel4.seL4_CapInitThreadIPCBuffer), st.SLOT_PTR(rootserver.tcb, st.tcbBuffer));
    tcb.tcbIPCBuffer = ipcbuf_vptr;

    athread_setRegister(tcb, bi_frame_vptr);
    athread.setNextPC(tcb, ui_v_entry);

    // initialise TCB
    tcb.tcbPriority = sel4.seL4_MaxPrio;
    tcb.tcbMCP = sel4.seL4_MaxPrio;
    tcb.tcbDomain = 0;
    cnode.setupReplyMaster(tcb);
    thread.setThreadState(tcb, st.ThreadState_Running);

    if (config.enable_smp_support) tcb.tcbAffinity = 0;

    // create initial thread's TCB cap
    const cap = cap_t.thread_cap_new(st.TCB_REF(tcb));
    write_slot(st.SLOT_PTR(st.pptr_of_cap(root_cnode_cap), sel4.seL4_CapInitThreadTCB), cap);

    if (config.debug_build) tcbq.setThreadName(tcb, "rootserver");
    return tcb;
}

/// setRegister(tcb, capRegister, v): the bootinfo address goes in the first
/// argument register.
fn athread_setRegister(tcb: *tcb_t, v: t.word_t) void {
    const sd = @import("../arch/x86/model/statedata.zig");
    sd.setRegister(tcb, sd.capRegister, v);
}

/// `scheduler_action` as ksSchedulerAction: an action or a TCB reference.
pub fn init_core_state(scheduler_action: t.word_t) void {
    if (config.have_fpu) ks.NODE_STATE().ksCurFPUOwner = null;
    if (config.debug_build) {
        // add initial threads to the debug queue
        ks.NODE_STATE().ksDebugTCBs = null;
        if (scheduler_action != ks.SchedulerAction_ResumeCurrentThread and
            scheduler_action != ks.SchedulerAction_ChooseNewThread)
        {
            tcbq.tcbDebugAppend(@ptrFromInt(scheduler_action));
        }
        tcbq.tcbDebugAppend(ks.NODE_STATE().ksIdleThread);
    }
    ks.NODE_STATE().ksSchedulerAction = scheduler_action;
    ks.NODE_STATE().ksCurThread = ks.NODE_STATE().ksIdleThread;
    // No SMP support for domains.
    ks.ksCurDomain = 0;
    ks.ksDomainTime = ks.DSCHED_MAX_DURATION;
    ks.ksDomSchedule[0] = ks.dschedule_make(0, ks.DSCHED_MAX_DURATION);
}

// ---- untyped caps ----

/// Necessary but not sufficient: it checks the interval, not for holes.
fn pptr_in_kernel_window(pptr: t.pptr_t) bool {
    return hw.PPTR_BASE <= pptr and pptr < hw.PPTR_TOP;
}

/// Create an untyped cap, store it in the root CNode and record it in the
/// bootinfo frame.
fn provide_untyped_cap(root_cnode_cap: cap_t, device_memory: bool, pptr: t.pptr_t, size_bits: t.word_t, first_untyped_slot: sel4.seL4_SlotPos) bool {
    // Bounds check for size parameter
    if (sel4.seL4_MaxUntypedBits < size_bits or size_bits < sel4.seL4_MinUntypedBits) {
        io.printf("Kernel init: Invalid untyped size {d}\n", .{size_bits});
        return false;
    }
    // All cap ptrs must be aligned to object size
    if (!t.IS_ALIGNED(pptr, size_bits)) {
        io.printf("Kernel init: Unaligned untyped pptr 0x{x} (alignment {d})\n", .{ pptr, size_bits });
        return false;
    }
    // All cap ptrs apart from device untypeds must be in the kernel window.
    if (!device_memory and !pptr_in_kernel_window(pptr)) {
        io.printf("Kernel init: Non-device untyped pptr 0x{x} outside kernel window\n", .{pptr});
        return false;
    }
    // Check the end of the region is in the kernel window too.
    if (!device_memory and !pptr_in_kernel_window(pptr + t.MASK(size_bits))) {
        io.printf("Kernel init: End of non-device untyped at 0x{x} outside kernel window (size {d})\n", .{ pptr, size_bits });
        return false;
    }

    const i = ndks_boot.slot_pos_cur - first_untyped_slot;
    if (i < config.max_num_bootinfo_untyped_caps) {
        ndks_boot.bi_frame.untypedList[i] = .{
            .paddr = hw.pptr_to_paddr(pptr),
            .sizeBits = @intCast(size_bits),
            .isDevice = @intFromBool(device_memory),
            .padding = @splat(0),
        };
        const ut_cap = cap_t.untyped_cap_new(st.MAX_FREE_INDEX(size_bits), @intFromBool(device_memory), size_bits, pptr);
        return provide_cap(root_cnode_cap, ut_cap);
    } else {
        io.printf("Kernel init: Too many untyped regions for boot info\n", .{});
        return true;
    }
}

/// Create untyped caps for a region of kernel-virtual memory, cut into
/// size-aligned chunks. The region may wrap (end < start) for device memory.
fn create_untypeds_for_region(root_cnode_cap: cap_t, device_memory: bool, reg_in: t.region_t, first_untyped_slot: sel4.seL4_SlotPos) bool {
    var reg = reg_in;
    while (!is_reg_empty(reg)) {
        // The bit size of the region; for end < start it is too large for
        // the alignment, which the code below reduces.
        var size_bits: t.word_t = sel4.seL4_WordBits - 1 - @clz(reg.end -% reg.start);
        // The size can't exceed the largest possible untyped size.
        if (sel4.seL4_MaxUntypedBits < size_bits) size_bits = sel4.seL4_MaxUntypedBits;
        // Start 0 satisfies any alignment; otherwise don't exceed the
        // region's alignment.
        if (reg.start != 0) {
            const align_bits: t.word_t = @ctz(reg.start);
            if (align_bits < size_bits) size_bits = align_bits;
        }
        // Only provide caps for regions large enough to retype later.
        if (sel4.seL4_MinUntypedBits <= size_bits) {
            if (!provide_untyped_cap(root_cnode_cap, device_memory, reg.start, size_bits, first_untyped_slot)) return false;
        }
        reg.start +%= t.BIT(size_bits);
    }
    return true;
}

pub fn create_untypeds(root_cnode_cap: cap_t) bool {
    const first_untyped_slot = ndks_boot.slot_pos_cur;

    var start: t.paddr_t = 0;
    for (0..ndks_boot.resv_count) |i| {
        if (start < ndks_boot.reserved[i].start) {
            const reg = paddr_to_pptr_reg(.{ .start = start, .end = ndks_boot.reserved[i].start });
            if (!create_untypeds_for_region(root_cnode_cap, true, reg, first_untyped_slot)) {
                io.printf("ERROR: creation of untypeds for device region #{d} at [{x}..{x}) failed\n", .{ i, reg.start, reg.end });
                return false;
            }
        }
        start = ndks_boot.reserved[i].end;
    }

    if (start <= config.paddr_user_device_top - 1) {
        // CONFIG_PADDR_USER_DEVICE_TOP as paddr_t can be 0, which
        // create_untypeds_for_region() handles.
        const reg = paddr_to_pptr_reg(.{ .start = start, .end = config.paddr_user_device_top });
        if (!create_untypeds_for_region(root_cnode_cap, true, reg, first_untyped_slot)) {
            io.printf("ERROR: creation of untypeds for top device region [{x}..{x}) failed\n", .{ reg.start, reg.end });
            return false;
        }
    }

    // The boot-only part of the kernel image can be reused.
    const boot_mem_reuse_reg = paddr_to_pptr_reg(get_p_reg_kernel_img_boot());
    if (!create_untypeds_for_region(root_cnode_cap, false, boot_mem_reuse_reg, first_untyped_slot)) {
        io.printf("ERROR: creation of untypeds for recycled boot memory [{x}..{x}] failed\n", .{ boot_mem_reuse_reg.start, boot_mem_reuse_reg.end });
        return false;
    }

    // convert remaining freemem into UT objects and provide the caps
    for (&ndks_boot.freemem, 0..) |*fm, i| {
        const reg = fm.*;
        fm.* = REG_EMPTY;
        if (!create_untypeds_for_region(root_cnode_cap, false, reg, first_untyped_slot)) {
            io.printf("ERROR: creation of untypeds for free memory region #{d} at [{x}..{x}) failed\n", .{ i, reg.start, reg.end });
            return false;
        }
    }

    ndks_boot.bi_frame.untyped = .{ .start = first_untyped_slot, .end = ndks_boot.slot_pos_cur };
    return true;
}

pub fn bi_finalise() void {
    if (rootserver.paging.start != rootserver.paging.end) {
        io.printf("WARNING: internal book keeping error. Less pagetables allocated than predicted: {d} page tables allocated but not used.\n", .{(rootserver.paging.end - rootserver.paging.start) >> sel4.seL4_PageTableBits});
    }
    ndks_boot.bi_frame.empty = .{ .start = ndks_boot.slot_pos_cur, .end = t.BIT(config.root_cnode_size_bits) };
}

// ---- free memory ----

fn check_available_memory(available: []const t.p_region_t) bool {
    // The system configuration is broken if no region is available.
    if (available.len == 0) {
        io.printf("ERROR: no memory regions available\n", .{});
        return false;
    }
    io.printf("Available phys memory regions: {d}\n", .{available.len});
    // Force ordering and exclusivity of available regions.
    for (available, 0..) |*r, i| {
        io.printf("  [{x}..{x})\n", .{ r.start, r.end });
        // Available regions must not wrap
        if (r.end < r.start) {
            io.printf("ERROR: memory region {d} has start > end\n", .{i});
            return false;
        }
        // Available regions must be non-empty.
        if (r.start == r.end) {
            io.printf("ERROR: memory region {d} empty\n", .{i});
            return false;
        }
        // Regions must be ordered and must not overlap.
        if (0 < i and r.start < available[i - 1].end) {
            io.printf("ERROR: memory region {d} in wrong order\n", .{i});
            return false;
        }
    }
    return true;
}

/// Space for init_avail_reg() to populate and init_freemem() to consume.
var avail_reg: [MAX_NUM_FREEMEM_REG]t.region_t = @splat(REG_EMPTY);

/// Fill avail_reg with the parts of the available regions inside the kernel
/// window, as kernel pointers. Returns the number of entries.
fn init_avail_reg(available: []const t.p_region_t) t.word_t {
    var cnt: t.word_t = 0;
    for (available) |*r| {
        if (hw.PADDR_TOP <= r.start or r.end <= hw.PADDR_BASE) {
            io.printf("  region [{x}..{x}) is outside the kernel window, only potentially available as device untypeds\n", .{ r.start, r.end });
        } else {
            const usable_reg: t.p_region_t = .{
                .start = @max(r.start, hw.PADDR_BASE),
                .end = @min(r.end, hw.PADDR_TOP),
            };
            if (avail_reg.len <= cnt) {
                io.printf("  WARNING: cannot use region [{x}..{x}), avail_reg[] is full\n", .{ r.start, r.end });
                std.debug.assert(false);
            } else {
                avail_reg[cnt] = paddr_to_pptr_reg(usable_reg);
                cnt += 1;
            }
        }
    }
    return cnt;
}

fn check_reserved_memory(reserved: []const t.region_t) bool {
    io.printf("Reserved virt address space regions: {d}\n", .{reserved.len});
    // Force ordering and exclusivity of reserved regions.
    for (reserved, 0..) |*r, i| {
        io.printf("  [{x}..{x})\n", .{ r.start, r.end });
        // Reserved regions must be sane, the size is allowed to be zero.
        if (r.end < r.start) {
            io.printf("ERROR: reserved region {d} has start > end\n", .{i});
            return false;
        }
        // Regions must be ordered and must not overlap.
        if (0 < i and r.start < reserved[i - 1].end) {
            io.printf("ERROR: reserved region {d} in wrong order\n", .{i});
            return false;
        }
    }
    return true;
}

/// Set up free memory from the available regions minus the reserved ones,
/// and place the root server objects at the top of the highest region that
/// fits them.
pub fn init_freemem(available: []const t.p_region_t, reserved: []const t.region_t, it_v_reg: t.v_region_t, extra_bi_size_bits: t.word_t) bool {
    if (!check_available_memory(available)) return false;

    // After here, avail_reg[0..n_available) are all within the kernel window.
    const n_available = init_avail_reg(available);
    if (n_available == 0) {
        io.printf("ERROR: no available memory within the kernel window\n", .{});
        return false;
    }

    if (!check_reserved_memory(reserved)) return false;

    for (&ndks_boot.freemem) |*fm| fm.* = REG_EMPTY;

    var a: t.word_t = 0;
    var r: t.word_t = 0;
    // Iterate through the available regions, removing reserved regions.
    while (a < n_available and r < reserved.len) {
        if (reserved[r].start == reserved[r].end) {
            // reserved region is empty - skip it
            r += 1;
        } else if (avail_reg[a].end <= avail_reg[a].start) {
            // skip the entire region - it's empty now after trimming
            a += 1;
        } else if (reserved[r].end <= avail_reg[a].start) {
            // the reserved region is below the available region - skip it
            _ = reserve_region(pptr_to_paddr_reg(reserved[r]));
            r += 1;
        } else if (avail_reg[a].end <= reserved[r].start) {
            // the reserved region is above the available region - take the whole thing
            _ = insert_region(avail_reg[a]);
            a += 1;
        } else {
            // the reserved region overlaps with the available region
            if (reserved[r].start <= avail_reg[a].start) {
                // Overlaps the start: trim the start of the available
                // region. Do not increment r: more reserved regions may
                // overlap.
                avail_reg[a].start = @min(avail_reg[a].end, reserved[r].end);
            } else {
                std.debug.assert(reserved[r].start < avail_reg[a].end);
                // Take the first chunk of the available region and move the
                // start to the end of the reserved region.
                var m = avail_reg[a];
                m.end = reserved[r].start;
                _ = insert_region(m);
                if (reserved[r].end < avail_reg[a].end) {
                    avail_reg[a].start = reserved[r].end;
                } else {
                    a += 1;
                }
            }
        }
    }

    while (r < reserved.len) : (r += 1) {
        if (reserved[r].start < reserved[r].end) {
            _ = reserve_region(pptr_to_paddr_reg(reserved[r]));
        }
    }

    // no more reserved regions - add the rest
    while (a < n_available) : (a += 1) {
        if (avail_reg[a].start < avail_reg[a].end) {
            _ = insert_region(avail_reg[a]);
        }
    }

    // now try to fit the root server objects into a region
    var i: isize = ndks_boot.freemem.len - 1;
    if (!is_reg_empty(ndks_boot.freemem[@intCast(i)])) {
        io.printf("ERROR: insufficient MAX_NUM_FREEMEM_REG ({d})\n", .{MAX_NUM_FREEMEM_REG});
        return false;
    }
    // skip any empty regions
    while (0 <= i and is_reg_empty(ndks_boot.freemem[@intCast(i)])) : (i -= 1) {}

    // Try to grab the last available region for the root server objects,
    // keeping any leftover memory as an extra region.
    const size = calculate_rootserver_size(it_v_reg, extra_bi_size_bits);
    const max = rootserver_max_size_bits(extra_bi_size_bits);
    while (0 <= i) : (i -= 1) {
        const ui: usize = @intCast(i);
        // Invariants: region i is the current candidate, region i + 1 is
        // empty, regions above are empty or too small, and all non-empty
        // regions are ordered, disjoint and unallocated.
        std.debug.assert(ui < ndks_boot.freemem.len - 1);
        std.debug.assert(is_reg_empty(ndks_boot.freemem[ui + 1]));
        const empty_index = ui + 1;

        // Try to take the top-most suitably sized and aligned chunk.
        const unaligned_start = ndks_boot.freemem[ui].end -% size;
        const start = t.ROUND_DOWN(unaligned_start, max);
        // if unaligned_start didn't underflow, and start fits in the
        // region, then the root server objects fit here.
        if (unaligned_start <= ndks_boot.freemem[ui].end and ndks_boot.freemem[ui].start <= start) {
            create_rootserver_objects(start, it_v_reg, extra_bi_size_bits);
            // Shuffle the leftover after the objects up to the empty slot.
            ndks_boot.freemem[empty_index] = .{ .start = start + size, .end = ndks_boot.freemem[ui].end };
            // Leave the leftover before them in slot i.
            ndks_boot.freemem[ui].end = start;
            return true;
        }
        // Region i isn't big enough: shuffle it up to slot i + 1, which is
        // unused, and empty slot i for the next iteration.
        ndks_boot.freemem[empty_index] = ndks_boot.freemem[ui];
        ndks_boot.freemem[ui] = REG_EMPTY;
    }

    // We didn't find a big enough region.
    io.printf("ERROR: no free memory region is big enough for root server objects, need size/alignment of 2^{d}\n", .{max});
    return false;
}

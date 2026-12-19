// SPDX-License-Identifier: GPL-2.0-only
//
// IOSpace and I/O page table caps (CONFIG_IOMMU). Ported from seL4
// src/arch/x86/object/iospace.c and include/arch/x86/arch/object/iospace.h:
//   Copyright 2014, General Dynamics C4 Systems
//
// In progress (PLAN.md, M9 step 3): the boot-time part and
// decodeX86IOSpaceInvocation. Every other function panics, so that a root
// task that maps, unmaps or deletes one of these caps stops the kernel
// instead of getting a wrong answer. Their callers are complete.

const config = @import("config");
const t = @import("../../../types.zig");
const io = @import("../../../machine/io.zig");
const st = @import("../../../object/structures.zig");
const f = @import("../../../api/failures.zig");
const pci = @import("../../../plat/pc99/pci.zig");
const sd = @import("../model/statedata.zig");

const cap_t = st.cap_t;
const cte_t = st.cte_t;
const exception_t = f.exception_t;

comptime {
    if (!config.iommu) @compileError("iospace.zig is for CONFIG_IOMMU only");
}

const not_ported = "IOSpace and I/O page table operations are not ported yet (PLAN.md, M9 step 3)";

// ---- include/arch/x86/arch/object/iospace.h ----

pub inline fn vtd_get_root_index(dev: pci.dev_id_t) u32 {
    return pci.get_pci_bus(dev);
}

pub inline fn vtd_get_context_index(dev: pci.dev_id_t) u32 {
    return dev & 0xff;
}

// ---- src/arch/x86/object/iospace.c ----

pub fn master_iospace_cap() cap_t {
    if (sd.x86KSnumDrhu == 0) return cap_t.null_cap_new();

    return cap_t.io_space_cap_new(
        0, // capDomainID
        0, // capPCIDevice
    );
}

pub fn unmapVTDContextEntry(cap: cap_t) void {
    _ = cap;
    @panic(not_ported);
}

pub fn decodeX86IOPTInvocation(invLabel: t.word_t, length: t.word_t, slot: *cte_t, cap: cap_t, buffer: ?[*]t.word_t) exception_t {
    _ = .{ invLabel, length, slot, cap, buffer };
    @panic(not_ported);
}

pub fn decodeX86IOMapInvocation(length: t.word_t, slot: *cte_t, cap: cap_t, buffer: ?[*]t.word_t) exception_t {
    _ = .{ length, slot, cap, buffer };
    @panic(not_ported);
}

pub fn deleteIOPageTable(io_pt_cap: cap_t) void {
    _ = io_pt_cap;
    @panic(not_ported);
}

pub fn unmapIOPage(cap: cap_t) void {
    _ = cap;
    @panic(not_ported);
}

pub fn performX86IOUnMapInvocation(cap: cap_t, ctSlot: *cte_t) exception_t {
    _ = .{ cap, ctSlot };
    @panic(not_ported);
}

pub fn decodeX86IOSpaceInvocation(invLabel: t.word_t, cap: cap_t) exception_t {
    _ = .{ invLabel, cap };
    io.userError(@src(), "IOSpace capability has no invocations", .{});
    f.current_syscall_error.type = f.seL4_IllegalOperation;
    return .EXCEPTION_SYSCALL_ERROR;
}

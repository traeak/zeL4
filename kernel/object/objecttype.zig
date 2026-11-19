// SPDX-License-Identifier: GPL-2.0-only
//
// Cap derivation and revocability. Ported from seL4 src/object/objecttype.c,
// src/arch/x86/object/objecttype.c, src/arch/x86/64/object/objecttype.c and
// include/arch/x86/arch/object/structures.h (Arch_isCapRevocable):
//   Copyright 2014, General Dynamics C4 Systems
//
// M3 scope: what the boot code needs. Retyping, finalisation and the
// remaining cap operations come with M4.

const std = @import("std");
const config = @import("config");
const t = @import("../types.zig");
const st = @import("structures.zig");
const f = @import("../api/failures.zig");
const io = @import("../machine/io.zig");

const cap_t = st.cap_t;
const cte_t = st.cte_t;

pub const deriveCap_ret_t = struct {
    status: f.exception_t,
    cap: cap_t,
};

fn ok(cap: cap_t) deriveCap_ret_t {
    return .{ .status = .EXCEPTION_NONE, .cap = cap };
}

fn illegal(comptime src: std.builtin.SourceLocation, comptime msg: []const u8) deriveCap_ret_t {
    io.userError(src, msg, .{});
    f.current_syscall_error.type = f.seL4_IllegalOperation;
    return .{ .status = .EXCEPTION_SYSCALL_ERROR, .cap = cap_t.null_cap_new() };
}

pub fn deriveCap(slot: *cte_t, cap: cap_t) deriveCap_ret_t {
    if (st.isArchCap(cap)) return Arch_deriveCap(slot, cap);
    return switch (cap.get_capType()) {
        .zombie_cap, .irq_control_cap, .reply_cap => ok(cap_t.null_cap_new()),
        .untyped_cap => @panic("deriveCap of an untyped cap needs ensureNoChildren (M4)"),
        else => ok(cap),
    };
}

fn Arch_deriveCap(slot: *cte_t, cap: cap_t) deriveCap_ret_t {
    return switch (cap.get_capType()) {
        .page_table_cap => if (cap.page_table_cap_get_capPTIsMapped() != 0) ok(cap) else illegal(@src(), "Deriving an unmapped PT cap"),
        .page_directory_cap => if (cap.page_directory_cap_get_capPDIsMapped() != 0) ok(cap) else illegal(@src(), "Deriving a PD cap without an assigned ASID"),
        .asid_control_cap, .asid_pool_cap => ok(cap),
        .io_port_control_cap => ok(cap_t.null_cap_new()),
        .io_port_cap => ok(cap),
        else => Mode_deriveCap(slot, cap),
    };
}

fn Mode_deriveCap(slot: *cte_t, cap_in: cap_t) deriveCap_ret_t {
    _ = slot;
    var cap = cap_in;
    switch (cap.get_capType()) {
        .pml4_cap => return if (cap.pml4_cap_get_capPML4IsMapped() != 0) ok(cap) else illegal(@src(), "Deriving a PML4 cap without an assigned ASID"),
        .pdpt_cap => return if (cap.pdpt_cap_get_capPDPTIsMapped() != 0) ok(cap) else illegal(@src(), "Deriving an unmapped PTPD cap"),
        .frame_cap => {
            cap = cap.frame_cap_set_capFMapType(st.X86_MappingNone);
            return ok(cap.frame_cap_set_capFMappedASID(st.asidInvalid));
        },
        else => @panic("Invalid arch cap type"),
    }
}

fn Arch_isCapRevocable(derivedCap: cap_t, srcCap: cap_t) bool {
    return switch (derivedCap.get_capType()) {
        .io_port_cap => srcCap.get_capType() == .io_port_control_cap,
        else => false,
    };
}

pub fn isCapRevocable(derivedCap: cap_t, srcCap: cap_t) bool {
    if (st.isArchCap(derivedCap)) return Arch_isCapRevocable(derivedCap, srcCap);
    return switch (derivedCap.get_capType()) {
        .endpoint_cap => derivedCap.endpoint_cap_get_capEPBadge() != srcCap.endpoint_cap_get_capEPBadge(),
        .notification_cap => derivedCap.notification_cap_get_capNtfnBadge() != srcCap.notification_cap_get_capNtfnBadge(),
        .irq_handler_cap => srcCap.get_capType() == .irq_control_cap,
        .untyped_cap => true,
        else => false,
    };
}

comptime {
    if (config.vtx or config.iommu) @compileError("VT-x and IOMMU caps are not ported");
}

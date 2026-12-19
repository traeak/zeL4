// SPDX-License-Identifier: GPL-2.0-only
//
// x86 cap and object operations. Ported from seL4
// src/arch/x86/object/objecttype.c and the inlines of
// include/arch/x86/arch/object/objecttype.h (no VT-x caps). The cap
// tags of CONFIG_IOMMU exist only with it, so its cases come before each
// switch instead of in it:
//   Copyright 2014, General Dynamics C4 Systems

const std = @import("std");
const config = @import("config");
const shared = @import("shared_types");
const t = @import("../../../types.zig");
const io = @import("../../../machine/io.zig");
const st = @import("../../../object/structures.zig");
const sel4 = @import("../../../api/sel4.zig");
const f = @import("../../../api/failures.zig");
const fpu = @import("../../../machine/fpu.zig");
const objecttype = @import("../../../object/objecttype.zig");
const vspace = @import("../kernel/vspace.zig");
const ioport = @import("ioport.zig");
const iospace = @import("iospace.zig");
const pci = @import("../../../plat/pc99/pci.zig");
const sd = @import("../model/statedata.zig");
const mode = @import("../64/object/objecttype.zig");

const cap_t = st.cap_t;
const cte_t = st.cte_t;
const tcb_t = st.tcb_t;
const exception_t = f.exception_t;
const deriveCap_ret_t = objecttype.deriveCap_ret_t;
const finaliseCap_ret_t = objecttype.finaliseCap_ret_t;

comptime {
    if (config.vtx) @compileError("VT-x caps are not ported");
}

/// Defined in include/arch/x86/arch/object/structures.h.
pub const Arch_isCapRevocable = st.Arch_isCapRevocable;
/// Defined in src/arch/x86/64/object/objecttype.c.
pub const Arch_isFrameType = mode.Arch_isFrameType;

pub fn Arch_deriveCap(slot: *cte_t, cap: cap_t) deriveCap_ret_t {
    if (config.iommu) {
        switch (cap.get_capType()) {
            .io_space_cap => return .{ .status = .EXCEPTION_NONE, .cap = cap },
            .io_page_table_cap => {
                if (cap.io_page_table_cap_get_capIOPTIsMapped() != 0) {
                    return .{ .status = .EXCEPTION_NONE, .cap = cap };
                } else {
                    f.current_syscall_error.type = f.seL4_IllegalOperation;
                    return .{ .status = .EXCEPTION_SYSCALL_ERROR, .cap = cap_t.null_cap_new() };
                }
            },
            else => {},
        }
    }
    switch (cap.get_capType()) {
        .page_table_cap => {
            if (cap.page_table_cap_get_capPTIsMapped() != 0) {
                return .{ .status = .EXCEPTION_NONE, .cap = cap };
            } else {
                io.userError(@src(), "Deriving an unmapped PT cap", .{});
                f.current_syscall_error.type = f.seL4_IllegalOperation;
                return .{ .status = .EXCEPTION_SYSCALL_ERROR, .cap = cap_t.null_cap_new() };
            }
        },

        .page_directory_cap => {
            if (cap.page_directory_cap_get_capPDIsMapped() != 0) {
                return .{ .status = .EXCEPTION_NONE, .cap = cap };
            } else {
                io.userError(@src(), "Deriving a PD cap without an assigned ASID", .{});
                f.current_syscall_error.type = f.seL4_IllegalOperation;
                return .{ .status = .EXCEPTION_SYSCALL_ERROR, .cap = cap_t.null_cap_new() };
            }
        },

        .asid_control_cap, .asid_pool_cap => return .{ .status = .EXCEPTION_NONE, .cap = cap },
        .io_port_control_cap => return .{ .status = .EXCEPTION_NONE, .cap = cap_t.null_cap_new() },
        .io_port_cap => return .{ .status = .EXCEPTION_NONE, .cap = cap },

        else => return mode.Mode_deriveCap(slot, cap),
    }
}

pub fn Arch_updateCapData(preserve: bool, data: t.word_t, cap: cap_t) cap_t {
    if (config.iommu) {
        if (cap.get_capType() == .io_space_cap) {
            const w: @import("sel4_arch_types").seL4_X86_IOSpace_CapData_t = .{ .words = .{data} };
            const PCIDevice = pci.get_dev_id(@intCast(w.get_pciBus()), @intCast(w.get_pciDev()), @intCast(w.get_pciFun()));
            const domainID = w.get_domainID();
            if (!preserve and cap.io_space_cap_get_capPCIDevice() == 0 and
                sd.x86KSFirstValidIODomain <= domainID and
                domainID != 0 and
                domainID <= t.MASK(sd.x86KSnumIODomainIDBits))
            {
                return cap_t.io_space_cap_new(domainID, PCIDevice);
            } else {
                return cap_t.null_cap_new();
            }
        }
    }
    return cap;
}

pub fn Arch_maskCapRights(cap_rights_mask: shared.seL4_CapRights_t, cap: cap_t) cap_t {
    if (cap.get_capType() == .frame_cap) {
        var vm_rights = st.vmRightsFromWord(cap.frame_cap_get_capFVMRights());
        vm_rights = vspace.maskVMRights(vm_rights, cap_rights_mask);
        return cap.frame_cap_set_capFVMRights(st.wordFromVMRights(vm_rights));
    } else {
        return cap;
    }
}

pub fn Arch_finaliseCap(cap: cap_t, final: bool) finaliseCap_ret_t {
    if (config.iommu) {
        const none: finaliseCap_ret_t = .{ .remainder = cap_t.null_cap_new(), .cleanupInfo = cap_t.null_cap_new() };
        switch (cap.get_capType()) {
            .io_space_cap => {
                if (final) iospace.unmapVTDContextEntry(cap);
                return none;
            },
            .io_page_table_cap => {
                if (final and cap.io_page_table_cap_get_capIOPTIsMapped() != 0) iospace.deleteIOPageTable(cap);
                return none;
            },
            else => {},
        }
    }
    switch (cap.get_capType()) {
        .page_directory_cap => {
            if (final and cap.page_directory_cap_get_capPDIsMapped() != 0) {
                vspace.unmapPageDirectory(
                    cap.page_directory_cap_get_capPDMappedASID(),
                    cap.page_directory_cap_get_capPDMappedAddress(),
                    @ptrFromInt(cap.page_directory_cap_get_capPDBasePtr()),
                );
            }
        },

        .page_table_cap => {
            if (final and cap.page_table_cap_get_capPTIsMapped() != 0) {
                vspace.unmapPageTable(
                    cap.page_table_cap_get_capPTMappedASID(),
                    cap.page_table_cap_get_capPTMappedAddress(),
                    @ptrFromInt(cap.page_table_cap_get_capPTBasePtr()),
                );
            }
        },

        .asid_pool_cap => {
            if (final) {
                vspace.deleteASIDPool(
                    cap.asid_pool_cap_get_capASIDBase(),
                    @ptrFromInt(cap.asid_pool_cap_get_capASIDPool()),
                );
            }
        },

        .asid_control_cap, .io_port_control_cap => {},

        .io_port_cap => {
            if (final) {
                return .{ .remainder = cap_t.null_cap_new(), .cleanupInfo = cap };
            }
        },

        else => return mode.Mode_finaliseCap(cap, final),
    }

    return .{ .remainder = cap_t.null_cap_new(), .cleanupInfo = cap_t.null_cap_new() };
}

pub fn Arch_sameRegionAs(cap_a: cap_t, cap_b: cap_t) bool {
    if (config.iommu) {
        switch (cap_a.get_capType()) {
            .io_space_cap => {
                if (cap_b.get_capType() == .io_space_cap) {
                    return cap_a.io_space_cap_get_capPCIDevice() == cap_b.io_space_cap_get_capPCIDevice();
                }
            },
            .io_page_table_cap => {
                if (cap_b.get_capType() == .io_page_table_cap) {
                    return cap_a.io_page_table_cap_get_capIOPTBasePtr() == cap_b.io_page_table_cap_get_capIOPTBasePtr();
                }
            },
            else => {},
        }
    }
    switch (cap_a.get_capType()) {
        .frame_cap => {
            if (cap_b.get_capType() == .frame_cap) {
                const botA = cap_a.frame_cap_get_capFBasePtr();
                const botB = cap_b.frame_cap_get_capFBasePtr();
                const topA = botA +% t.MASK(st.pageBitsForSize(cap_a.frame_cap_get_capFSize()));
                const topB = botB +% t.MASK(st.pageBitsForSize(cap_b.frame_cap_get_capFSize()));
                return botA <= botB and topB <= topA and botB <= topB;
            }
        },

        .page_table_cap => {
            if (cap_b.get_capType() == .page_table_cap) {
                return cap_a.page_table_cap_get_capPTBasePtr() == cap_b.page_table_cap_get_capPTBasePtr();
            }
        },

        .page_directory_cap => {
            if (cap_b.get_capType() == .page_directory_cap) {
                return cap_a.page_directory_cap_get_capPDBasePtr() == cap_b.page_directory_cap_get_capPDBasePtr();
            }
        },

        .asid_control_cap => {
            if (cap_b.get_capType() == .asid_control_cap) {
                return true;
            }
        },

        .asid_pool_cap => {
            if (cap_b.get_capType() == .asid_pool_cap) {
                return cap_a.asid_pool_cap_get_capASIDPool() == cap_b.asid_pool_cap_get_capASIDPool();
            }
        },

        .io_port_control_cap => {
            if (cap_b.get_capType() == .io_port_control_cap or
                cap_b.get_capType() == .io_port_cap)
            {
                return true;
            }
        },

        .io_port_cap => {
            if (cap_b.get_capType() == .io_port_cap) {
                return cap_a.io_port_cap_get_capIOPortFirstPort() == cap_b.io_port_cap_get_capIOPortFirstPort() and
                    cap_a.io_port_cap_get_capIOPortLastPort() == cap_b.io_port_cap_get_capIOPortLastPort();
            }
        },

        else => {},
    }

    return mode.Mode_sameRegionAs(cap_a, cap_b);
}

pub fn Arch_sameObjectAs(cap_a: cap_t, cap_b: cap_t) bool {
    if (cap_a.get_capType() == .io_port_control_cap and
        cap_b.get_capType() == .io_port_cap)
    {
        return false;
    }
    if (cap_a.get_capType() == .frame_cap) {
        if (cap_b.get_capType() == .frame_cap) {
            return cap_a.frame_cap_get_capFBasePtr() == cap_b.frame_cap_get_capFBasePtr() and
                cap_a.frame_cap_get_capFSize() == cap_b.frame_cap_get_capFSize() and
                ((cap_a.frame_cap_get_capFIsDevice() == 0) == (cap_b.frame_cap_get_capFIsDevice() == 0));
        }
    }
    return Arch_sameRegionAs(cap_a, cap_b);
}

pub fn Arch_getObjectSize(t_: t.word_t) t.word_t {
    return switch (t_) {
        sel4.seL4_X86_4K => st.pageBitsForSize(st.X86_SmallPage),
        sel4.seL4_X86_LargePageObject => st.pageBitsForSize(st.X86_LargePage),
        sel4.seL4_X86_PageTableObject => sel4.seL4_PageTableBits,
        sel4.seL4_X86_PageDirectoryObject => sel4.seL4_PageDirBits,
        sel4.seL4_X86_PDPTObject => sel4.seL4_PDPTBits, // seL4_IA32_PDPTObject
        sel4.seL4_X86_IOPageTableObject => sel4.seL4_IOPageTableBits,
        else => mode.Mode_getObjectSize(t_),
    };
}

pub fn Arch_createObject(t_: t.word_t, regionBase: t.pptr_t, userSize: t.word_t, deviceMemory: bool) cap_t {
    return mode.Mode_createObject(t_, regionBase, userSize, deviceMemory);
}

pub fn Arch_decodeInvocation(invLabel: t.word_t, length: t.word_t, cptr: t.word_t, slot: *cte_t, cap: cap_t, call: bool, buffer: ?[*]t.word_t) exception_t {
    if (config.iommu) {
        switch (cap.get_capType()) {
            .io_space_cap => return iospace.decodeX86IOSpaceInvocation(invLabel, cap),
            .io_page_table_cap => return iospace.decodeX86IOPTInvocation(invLabel, length, slot, cap, buffer),
            else => {},
        }
    }
    return switch (cap.get_capType()) {
        .asid_control_cap, .asid_pool_cap => vspace.decodeX86MMUInvocation(invLabel, length, cptr, slot, cap, call, buffer),
        .io_port_control_cap => ioport.decodeX86PortControlInvocation(invLabel, length, cptr, slot, cap, buffer),
        .io_port_cap => ioport.decodeX86PortInvocation(invLabel, length, cptr, slot, cap, call, buffer),
        else => mode.Mode_decodeInvocation(invLabel, length, cptr, slot, cap, call, buffer),
    };
}

pub fn Arch_prepareThreadDelete(thread: *tcb_t) void {
    // Notify the lazy FPU module about this thread's deletion.
    fpu.fpuRelease(thread);
}

pub fn Arch_postCapDeletion(cap: cap_t) void {
    if (cap.get_capType() == .io_port_cap) {
        const first_port: u16 = @truncate(cap.io_port_cap_get_capIOPortFirstPort());
        const last_port: u16 = @truncate(cap.io_port_cap_get_capIOPortLastPort());

        ioport.freeIOPortRange(first_port, last_port);
    }
}

// ---- include/arch/x86/arch/object/objecttype.h ----

pub inline fn Arch_postResetUntyped(deviceMemory: bool, sizeBits: t.word_t) void {
    _ = deviceMemory;
    _ = sizeBits;
}

pub inline fn Arch_isIRQControlDescendant(cap: cap_t) bool {
    _ = cap;
    return false;
}

pub inline fn Arch_isMDBParentOf(cap_a: cap_t, cap_b: cap_t, firstBadged: bool) bool {
    _ = cap_a;
    _ = cap_b;
    _ = firstBadged;
    return true;
}

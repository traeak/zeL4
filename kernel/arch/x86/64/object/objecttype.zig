// SPDX-License-Identifier: GPL-2.0-only
//
// x86_64 cap and object operations. Ported from seL4
// src/arch/x86/64/object/objecttype.c (no VT-x caps):
//   Copyright 2020, Data61, CSIRO (ABN 41 687 119 230)

const std = @import("std");
const config = @import("config");
const t = @import("../../../../types.zig");
const io = @import("../../../../machine/io.zig");
const st = @import("../../../../object/structures.zig");
const sel4 = @import("../../../../api/sel4.zig");
const f = @import("../../../../api/failures.zig");
const objecttype = @import("../../../../object/objecttype.zig");
const vspace = @import("../../kernel/vspace.zig");
const iospace = @import("../../object/iospace.zig");

const cap_t = st.cap_t;
const cte_t = st.cte_t;
const exception_t = f.exception_t;
const deriveCap_ret_t = objecttype.deriveCap_ret_t;
const finaliseCap_ret_t = objecttype.finaliseCap_ret_t;

comptime {
    if (config.vtx) @compileError("VT-x caps are not ported");
}

pub fn Arch_isFrameType(type_: t.word_t) bool {
    return switch (type_) {
        sel4.seL4_X86_4K => true,
        sel4.seL4_X86_LargePageObject => true,
        sel4.seL4_X64_HugePageObject => true,
        else => false,
    };
}

pub fn Mode_deriveCap(slot: *cte_t, cap_in: cap_t) deriveCap_ret_t {
    _ = slot;
    var cap = cap_in;
    switch (cap.get_capType()) {
        .pml4_cap => {
            if (cap.pml4_cap_get_capPML4IsMapped() != 0) {
                return .{ .status = .EXCEPTION_NONE, .cap = cap };
            } else {
                io.userError(@src(), "Deriving a PML4 cap without an assigned ASID", .{});
                f.current_syscall_error.type = f.seL4_IllegalOperation;
                return .{ .status = .EXCEPTION_SYSCALL_ERROR, .cap = cap_t.null_cap_new() };
            }
        },

        .pdpt_cap => {
            if (cap.pdpt_cap_get_capPDPTIsMapped() != 0) {
                return .{ .status = .EXCEPTION_NONE, .cap = cap };
            } else {
                io.userError(@src(), "Deriving an unmapped PTPD cap", .{});
                f.current_syscall_error.type = f.seL4_IllegalOperation;
                return .{ .status = .EXCEPTION_SYSCALL_ERROR, .cap = cap_t.null_cap_new() };
            }
        },

        .frame_cap => {
            cap = cap.frame_cap_set_capFMapType(st.X86_MappingNone);
            return .{ .status = .EXCEPTION_NONE, .cap = cap.frame_cap_set_capFMappedASID(st.asidInvalid) };
        },

        else => @panic("Invalid arch cap type"),
    }
}

pub fn Mode_finaliseCap(cap: cap_t, final: bool) finaliseCap_ret_t {
    switch (cap.get_capType()) {
        .pml4_cap => {
            if (final and cap.pml4_cap_get_capPML4IsMapped() != 0) {
                vspace.deleteASID(
                    cap.pml4_cap_get_capPML4MappedASID(),
                    @ptrFromInt(cap.pml4_cap_get_capPML4BasePtr()),
                );
            }
        },

        .pdpt_cap => {
            if (final and cap.pdpt_cap_get_capPDPTIsMapped() != 0) {
                vspace.unmapPDPT(
                    cap.pdpt_cap_get_capPDPTMappedASID(),
                    cap.pdpt_cap_get_capPDPTMappedAddress(),
                    @ptrFromInt(cap.pdpt_cap_get_capPDPTBasePtr()),
                );
            }
        },

        .frame_cap => {
            if (cap.frame_cap_get_capFMappedASID() != 0) {
                switch (cap.frame_cap_get_capFMapType()) {
                    // X86_MappingEPT needs CONFIG_VTX.
                    st.X86_MappingIOSpace => if (config.iommu) iospace.unmapIOPage(cap) else @panic("Invalid map type"),
                    st.X86_MappingVSpace => vspace.unmapPage(
                        cap.frame_cap_get_capFSize(),
                        cap.frame_cap_get_capFMappedASID(),
                        cap.frame_cap_get_capFMappedAddress(),
                        cap.frame_cap_get_capFBasePtr(),
                    ),
                    else => @panic("Invalid map type"),
                }
            }
        },

        else => @panic("Invalid arch cap type"),
    }

    return .{ .remainder = cap_t.null_cap_new(), .cleanupInfo = cap_t.null_cap_new() };
}

pub fn Mode_sameRegionAs(cap_a: cap_t, cap_b: cap_t) bool {
    switch (cap_a.get_capType()) {
        .pdpt_cap => {
            if (cap_b.get_capType() == .pdpt_cap) {
                return cap_a.pdpt_cap_get_capPDPTBasePtr() == cap_b.pdpt_cap_get_capPDPTBasePtr();
            }
            return false;
        },
        .pml4_cap => {
            if (cap_b.get_capType() == .pml4_cap) {
                return cap_a.pml4_cap_get_capPML4BasePtr() == cap_b.pml4_cap_get_capPML4BasePtr();
            }
            return false;
        },
        else => return false,
    }
}

pub fn Mode_getObjectSize(t_: t.word_t) t.word_t {
    return switch (t_) {
        sel4.seL4_X64_PML4Object => sel4.seL4_PML4Bits,
        sel4.seL4_X64_HugePageObject => st.pageBitsForSize(st.X64_HugePage),
        else => @panic("Invalid object type"),
    };
}

pub fn Mode_createObject(t_: t.word_t, regionBase: t.pptr_t, userSize: t.word_t, deviceMemory: bool) cap_t {
    _ = userSize;
    if (config.iommu) {
        if (t_ == sel4.seL4_X86_IOPageTableObject) return cap_t.io_page_table_cap_new(
            0, // capIOPTIsMapped
            0, // capIOPTLevel
            0, // capIOPTMappedAddress
            st.asidInvalid, // capIOPTIOASID
            regionBase, // capIOPTBasePtr
        );
    }
    switch (t_) {
        sel4.seL4_X86_4K => return cap_t.frame_cap_new(
            st.asidInvalid, // capFMappedASID
            regionBase, // capFBasePtr
            st.X86_SmallPage, // capFSize
            st.X86_MappingNone, // capFMapType
            0, // capFMappedAddress
            st.VMReadWrite, // capFVMRights
            @intFromBool(deviceMemory), // capFIsDevice
        ),

        sel4.seL4_X86_LargePageObject => return cap_t.frame_cap_new(
            st.asidInvalid,
            regionBase,
            st.X86_LargePage,
            st.X86_MappingNone,
            0,
            st.VMReadWrite,
            @intFromBool(deviceMemory),
        ),

        sel4.seL4_X64_HugePageObject => return cap_t.frame_cap_new(
            st.asidInvalid,
            regionBase,
            st.X64_HugePage,
            st.X86_MappingNone,
            0,
            st.VMReadWrite,
            @intFromBool(deviceMemory),
        ),

        sel4.seL4_X86_PageTableObject => return cap_t.page_table_cap_new(
            st.asidInvalid, // capPTMappedASID
            regionBase, // capPTBasePtr
            0, // capPTIsMapped
            0, // capPTMappedAddress
        ),

        sel4.seL4_X86_PageDirectoryObject => return cap_t.page_directory_cap_new(
            st.asidInvalid, // capPDMappedASID
            regionBase, // capPDBasePtr
            0, // capPDIsMapped
            0, // capPDMappedAddress
        ),

        sel4.seL4_X86_PDPTObject => return cap_t.pdpt_cap_new(
            st.asidInvalid, // capPDPTMappedASID
            regionBase, // capPDPTBasePtr
            0, // capPDPTIsMapped
            0, // capPDPTMappedAddress
        ),

        sel4.seL4_X64_PML4Object => {
            vspace.copyGlobalMappings(@ptrFromInt(regionBase));
            return cap_t.pml4_cap_new(
                st.asidInvalid, // capPML4MappedASID
                regionBase, // capPML4BasePtr
                0, // capPML4IsMapped
            );
        },

        // A conflation of the Haskell error "Arch.createNewCaps got an API
        // type" and the case where an invalid object type is passed.
        else => @panic("Arch_createObject got an API type or invalid object type"),
    }
}

pub fn Mode_decodeInvocation(invLabel: t.word_t, length: t.word_t, cptr: t.word_t, slot: *cte_t, cap: cap_t, call: bool, buffer: ?[*]t.word_t) exception_t {
    switch (cap.get_capType()) {
        .pml4_cap, .pdpt_cap, .page_directory_cap, .page_table_cap, .frame_cap => return vspace.decodeX86MMUInvocation(invLabel, length, cptr, slot, cap, call, buffer),
        else => {
            f.current_syscall_error.type = f.seL4_InvalidCapability;
            f.current_syscall_error.invalidCapNumber = 0;
            return .EXCEPTION_SYSCALL_ERROR;
        },
    }
}

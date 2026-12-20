// SPDX-License-Identifier: GPL-2.0-only
//
// IOSpace and I/O page table caps (CONFIG_IOMMU). Ported from seL4
// src/arch/x86/object/iospace.c and include/arch/x86/arch/object/iospace.h:
//   Copyright 2014, General Dynamics C4 Systems
//
// Differences from upstream, marked "zeL4:":
// - Unmapping an I/O page table clears it. Upstream leaves its entries in
//   place, and a table mapped again has them back, whatever has become of the
//   memory they point to (PLAN.md, M9 step 4).
// - An I/O address with any of bits 47 to 63 set that is not sign-extended
//   fails an assertion in upstream's cap setters; here the cap gets the
//   address a release build stores.
// - AMD IOMMUs: what depends on the kind of IOMMU goes through the functions
//   under "the two kinds of IOMMU". With an AMD one a device has no context
//   entry but a device table entry (plat/pc99/amd-vi.zig).

const config = @import("config");
const api = @import("api");
const t = @import("../../../types.zig");
const io = @import("../../../machine/io.zig");
const st = @import("../../../object/structures.zig");
const f = @import("../../../api/failures.zig");
const hw = @import("../../../plat/pc99/hardware.zig");
const hwgen = @import("hardware");
const pci = @import("../../../plat/pc99/pci.zig");
const vtd = @import("../../../plat/pc99/intel-vtd.zig");
const amdvi = @import("../../../plat/pc99/amd-vi.zig");
const ks = @import("../../../model/statedata.zig");
const thread = @import("../../../kernel/thread.zig");
const kboot = @import("../../../kernel/boot.zig");
const cnode = @import("../../../object/cnode.zig");
const tcbo = @import("../../../object/tcb.zig");
const syscall = @import("../../../api/syscall.zig");
const m = @import("../machine.zig");
const sd = @import("../model/statedata.zig");
const sel4 = @import("../../../api/sel4.zig");

const cap_t = st.cap_t;
const cte_t = st.cte_t;
const exception_t = f.exception_t;
const invocation_label_t = api.invocation_label_t;
const vtd_cte_t = hwgen.vtd_cte_t;
const vtd_pte_t = hwgen.vtd_pte_t;
const VTD_CTE_SIZE_BITS = vtd.VTD_CTE_SIZE_BITS;
const VTD_PTE_SIZE_BITS = vtd.VTD_PTE_SIZE_BITS;
const VTD_PT_INDEX_BITS = vtd.VTD_PT_INDEX_BITS;

comptime {
    if (!config.iommu) @compileError("iospace.zig is for CONFIG_IOMMU only");
}

// ---- include/arch/x86/arch/object/iospace.h ----

pub inline fn vtd_get_root_index(dev: pci.dev_id_t) u32 {
    return pci.get_pci_bus(dev);
}

pub inline fn vtd_get_context_index(dev: pci.dev_id_t) u32 {
    return dev & 0xff;
}

const lookupIOPTSlot_ret_t = struct {
    status: exception_t,
    ioptSlot: ?*vtd_pte_t,
    level: t.word_t,
};

// ---- src/arch/x86/object/iospace.c ----

/// zeL4: an I/O address as the 48-bit address fields of the caps hold it,
/// sign-extended, so that their setters' assertion holds for any address
/// user space gives (see the file header).
inline fn capIOAddress(io_address: t.word_t) t.word_t {
    return @bitCast(@as(i64, @bitCast(io_address << 16)) >> 16);
}

pub fn master_iospace_cap() cap_t {
    if (sd.x86KSnumDrhu == 0) return cap_t.null_cap_new();

    return cap_t.io_space_cap_new(
        0, // capDomainID
        0, // capPCIDevice
    );
}

fn pci_request_id_of(cap: cap_t) pci.dev_id_t {
    return @intCast(switch (cap.get_capType()) {
        .io_space_cap => cap.io_space_cap_get_capPCIDevice(),
        .io_page_table_cap => cap.io_page_table_cap_get_capIOPTIOASID(),
        .frame_cap => cap.frame_cap_get_capFMappedASID(),
        else => @panic("Invalid cap type"),
    });
}

fn lookup_vtd_context_slot(cap: cap_t) *vtd_cte_t {
    const pci_request_id = pci_request_id_of(cap);

    const vtd_root_index = pci.get_pci_bus(pci_request_id);
    const vtd_root_slot = &sd.x86KSvtdRootTable[vtd_root_index];

    const vtd_context: [*]vtd_cte_t = @ptrFromInt(hw.paddr_to_pptr(vtd_root_slot.ptr_get_ctp()));
    const vtd_context_index = (@as(u32, pci.get_pci_dev(pci_request_id)) << 3) | pci.get_pci_fun(pci_request_id);
    return &vtd_context[vtd_context_index];
}

// ---- zeL4: the two kinds of IOMMU ----

/// The first I/O page table of the device a cap is for, or null if it has
/// none. (`context_slot.present` and `context_slot.asr` upstream.)
fn lookup_first_table(cap: cap_t) ?[*]vtd_pte_t {
    if (sd.x86KSamdVi) {
        const dev = pci_request_id_of(cap);
        if (!amdvi.device_mapped(dev)) return null;
        return @ptrFromInt(hw.paddr_to_pptr(amdvi.device_root(dev)));
    }
    const vtd_context_slot = lookup_vtd_context_slot(cap);
    if (vtd_context_slot.ptr_get_present() == 0) return null;
    return @ptrFromInt(hw.paddr_to_pptr(vtd_context_slot.ptr_get_asr()));
}

/// Take a device's first table out. The IOTLB is left to the caller.
fn clear_context(cap: cap_t) void {
    if (sd.x86KSamdVi) return amdvi.unmap_device(pci_request_id_of(cap));
    const vtd_context_slot = lookup_vtd_context_slot(cap);
    vtd_context_slot.* = vtd_cte_t.new(
        0, // Domain ID
        0, // RMRR
        0, // Address Width
        0, // Address Space Root
        0, // Translation Type
        0, // Present
    );
    // Removal of a context-table entry
    m.flushCacheRange(@intFromPtr(vtd_context_slot), VTD_CTE_SIZE_BITS);
    vtd.invalidate_context_cache();
}

fn invalidate_iotlb(cap: cap_t) void {
    if (sd.x86KSamdVi) amdvi.invalidate_iotlb(pci_request_id_of(cap)) else vtd.invalidate_iotlb();
}

inline fn iopte_word(slot: *const vtd_pte_t) u64 {
    return @as(*const u64, @ptrCast(slot)).*;
}

/// Whether an entry above the last level leads to a table.
inline fn iopte_is_table(slot: *const vtd_pte_t) bool {
    return if (sd.x86KSamdVi) amdvi.pte_present(iopte_word(slot)) else slot.ptr_get_write() != 0;
}

inline fn iopte_get_addr(slot: *const vtd_pte_t) t.paddr_t {
    return if (sd.x86KSamdVi) amdvi.pte_addr(iopte_word(slot)) else slot.ptr_get_addr();
}

/// `levels_below`: how many levels of tables follow, counting the one at
/// `paddr`; 0 for a page.
fn iopte_new(paddr: t.paddr_t, write: u1, read: u1, levels_below: t.word_t) vtd_pte_t {
    if (sd.x86KSamdVi) {
        const word = amdvi.pte_new(paddr, write, read, levels_below);
        return @as(*const vtd_pte_t, @ptrCast(&word)).*;
    }
    return vtd_pte_t.new(paddr, write, read);
}

/// An AMD IOMMU may keep entries that were not present.
inline fn iopte_mapped(cap: cap_t) void {
    if (sd.x86KSamdVi) amdvi.invalidate_iotlb(pci_request_id_of(cap));
}

fn lookupIOPTSlot_resolve_levels(iopt: ?[*]vtd_pte_t, translation: t.word_t, levels_to_resolve: t.word_t, levels_remaining: t.word_t) lookupIOPTSlot_ret_t {
    const table = iopt orelse return .{
        .ioptSlot = null,
        .level = levels_remaining,
        .status = .EXCEPTION_LOOKUP_FAULT,
    };

    const iopt_index = (translation >> @intCast(VTD_PT_INDEX_BITS * (sd.x86KSnumIOPTLevels - 1 - (levels_to_resolve - levels_remaining)))) &
        t.MASK(VTD_PT_INDEX_BITS);
    const iopt_slot = &table[iopt_index];

    if (!iopte_is_table(iopt_slot) or levels_remaining == 0) return .{
        .ioptSlot = iopt_slot,
        .level = levels_remaining,
        .status = .EXCEPTION_NONE,
    };
    const next_iopt_slot: [*]vtd_pte_t = @ptrFromInt(hw.paddr_to_pptr(iopte_get_addr(iopt_slot)));
    return lookupIOPTSlot_resolve_levels(next_iopt_slot, translation, levels_to_resolve, levels_remaining - 1);
}

inline fn lookupIOPTSlot(iopt: ?[*]vtd_pte_t, io_address: t.word_t) lookupIOPTSlot_ret_t {
    if (iopt == null) {
        return .{
            .ioptSlot = null,
            .level = 0,
            .status = .EXCEPTION_LOOKUP_FAULT,
        };
    } else {
        return lookupIOPTSlot_resolve_levels(iopt, io_address >> t.PAGE_BITS, sd.x86KSnumIOPTLevels - 1, sd.x86KSnumIOPTLevels - 1);
    }
}

pub fn unmapVTDContextEntry(cap: cap_t) void {
    clear_context(cap);
    invalidate_iotlb(cap);
    thread.setThreadState(ks.NODE_STATE().ksCurThread, st.ThreadState_Restart);
}

fn performX86IOPTInvocationUnmap(cap_in: cap_t, ctSlot: *cte_t) exception_t {
    var cap = cap_in;
    if (cap.io_page_table_cap_get_capIOPTIsMapped() != 0) {
        deleteIOPageTable(cap);
        // zeL4: clear the table, as unmapping a CPU page table does, so that
        // no entry outlives the caps that made it. This comes after the
        // IOTLB invalidation, since a device can write a table that was
        // mapped in the place of a page. It is also needed when
        // deleteIOPageTable finds the table out of reach already, because
        // the IOSpace cap or a table above it went first.
        const table = cap.io_page_table_cap_get_capIOPTBasePtr();
        kboot.clearMemory(table, sel4.seL4_IOPageTableBits);
        m.flushCacheRange(table, sel4.seL4_IOPageTableBits);
    }
    cap = cap.io_page_table_cap_set_capIOPTIsMapped(0);
    ctSlot.cap = cap;

    return .EXCEPTION_NONE;
}

fn performX86IOPTInvocationMapContextRoot(cap: cap_t, ctSlot: *cte_t, vtd_cte: vtd_cte_t) exception_t {
    if (sd.x86KSamdVi) {
        amdvi.map_device(pci_request_id_of(cap), hw.pptr_to_paddr(cap.io_page_table_cap_get_capIOPTBasePtr()));
    } else {
        const vtd_context_slot = lookup_vtd_context_slot(cap);
        vtd_context_slot.* = vtd_cte;
        m.flushCacheRange(@intFromPtr(vtd_context_slot), VTD_CTE_SIZE_BITS);
    }
    ctSlot.cap = cap;

    return .EXCEPTION_NONE;
}

fn performX86IOPTInvocationMapPT(cap: cap_t, ctSlot: *cte_t, iopte: vtd_pte_t, ioptSlot: *vtd_pte_t) exception_t {
    ioptSlot.* = iopte;
    m.flushCacheRange(@intFromPtr(ioptSlot), VTD_PTE_SIZE_BITS);
    iopte_mapped(cap);
    ctSlot.cap = cap;

    return .EXCEPTION_NONE;
}

pub fn decodeX86IOPTInvocation(invLabel: t.word_t, length: t.word_t, slot: *cte_t, cap_in: cap_t, buffer: ?[*]t.word_t) exception_t {
    var cap = cap_in;

    if (invLabel == @backingInt(invocation_label_t.X86IOPageTableUnmap)) {
        if (!cnode.isFinalCapability(slot)) {
            io.userError(@src(), "X86IOPageTableUnmap: Cannot unmap if more than one cap exists.", .{});
            f.current_syscall_error.type = f.seL4_RevokeFirst;
            return .EXCEPTION_SYSCALL_ERROR;
        }
        thread.setThreadState(ks.NODE_STATE().ksCurThread, st.ThreadState_Restart);
        return performX86IOPTInvocationUnmap(cap, slot);
    }

    if (invLabel != @backingInt(invocation_label_t.X86IOPageTableMap)) {
        io.userError(@src(), "X86IOPageTable: Illegal operation.", .{});
        f.current_syscall_error.type = f.seL4_IllegalOperation;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    if (tcbo.current_extra_caps.excaprefs[0] == null or length < 1) {
        io.userError(@src(), "X86IOPageTableMap: Truncated message.", .{});
        f.current_syscall_error.type = f.seL4_TruncatedMessage;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    const io_space = tcbo.current_extra_caps.excaprefs[0].?.cap;
    const io_address = syscall.getSyscallArg(0, buffer) & ~t.MASK(VTD_PT_INDEX_BITS + sel4.seL4_PageBits);

    if (cap.io_page_table_cap_get_capIOPTIsMapped() != 0) {
        io.userError(@src(), "X86IOPageTableMap: IO page table is already mapped.", .{});
        f.current_syscall_error.type = f.seL4_InvalidCapability;
        f.current_syscall_error.invalidCapNumber = 0;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    if (io_space.get_capType() != .io_space_cap) {
        io.userError(@src(), "X86IOPageTableMap: Invalid IO space capability.", .{});
        f.current_syscall_error.type = f.seL4_InvalidCapability;
        f.current_syscall_error.invalidCapNumber = 0;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    const pci_request_id = io_space.io_space_cap_get_capPCIDevice();
    const domain_id = io_space.io_space_cap_get_capDomainID();
    if (pci_request_id == st.asidInvalid) {
        f.current_syscall_error.type = f.seL4_InvalidCapability;
        f.current_syscall_error.invalidCapNumber = 0;

        return .EXCEPTION_SYSCALL_ERROR;
    }

    const paddr = hw.pptr_to_paddr(cap.io_page_table_cap_get_capIOPTBasePtr());
    const vtd_pte = lookup_first_table(io_space);

    if (vtd_pte == null) {

        // 1st Level Page Table
        const vtd_cte = vtd_cte_t.new(
            domain_id, // domain ID
            0, // RMRR
            sd.x86KSnumIOPTLevels - 2, // addr width (x = levels - 2)
            paddr, // address space root
            0, // translation type
            1, // present
        );

        cap = cap.io_page_table_cap_set_capIOPTIsMapped(1);
        cap = cap.io_page_table_cap_set_capIOPTLevel(0);
        cap = cap.io_page_table_cap_set_capIOPTIOASID(pci_request_id);

        thread.setThreadState(ks.NODE_STATE().ksCurThread, st.ThreadState_Restart);
        return performX86IOPTInvocationMapContextRoot(cap, slot, vtd_cte);
    } else {
        var lu_ret = lookupIOPTSlot(vtd_pte, io_address);

        if (lu_ret.status != .EXCEPTION_NONE) {
            f.current_syscall_error.type = f.seL4_FailedLookup;
            f.current_syscall_error.failedLookupWasSource = false;
            return .EXCEPTION_SYSCALL_ERROR;
        }

        lu_ret.level = sd.x86KSnumIOPTLevels - lu_ret.level;
        if (iopte_get_addr(lu_ret.ioptSlot.?) != 0) {
            f.current_syscall_error.type = f.seL4_DeleteFirst;

            return .EXCEPTION_SYSCALL_ERROR;
        }

        const iopte = iopte_new(
            paddr, // physical addr
            1, // write permission flag
            1, // read  permission flag
            sd.x86KSnumIOPTLevels - lu_ret.level,
        );

        cap = cap.io_page_table_cap_set_capIOPTIsMapped(1);
        cap = cap.io_page_table_cap_set_capIOPTLevel(lu_ret.level);
        cap = cap.io_page_table_cap_set_capIOPTIOASID(pci_request_id);
        cap = cap.io_page_table_cap_set_capIOPTMappedAddress(capIOAddress(io_address));

        thread.setThreadState(ks.NODE_STATE().ksCurThread, st.ThreadState_Restart);
        return performX86IOPTInvocationMapPT(cap, slot, iopte, lu_ret.ioptSlot.?);
    }
}

fn performX86IOInvocationMap(cap: cap_t, ctSlot: *cte_t, iopte: vtd_pte_t, ioptSlot: *vtd_pte_t) exception_t {
    ctSlot.cap = cap;
    ioptSlot.* = iopte;
    m.flushCacheRange(@intFromPtr(ioptSlot), VTD_PTE_SIZE_BITS);
    iopte_mapped(cap);

    return .EXCEPTION_NONE;
}

pub fn decodeX86IOMapInvocation(length: t.word_t, slot: *cte_t, cap_in: cap_t, buffer: ?[*]t.word_t) exception_t {
    var cap = cap_in;

    if (tcbo.current_extra_caps.excaprefs[0] == null or length < 2) {
        io.userError(@src(), "X86PageMapIO: Truncated message.", .{});
        f.current_syscall_error.type = f.seL4_TruncatedMessage;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    if (cap.frame_cap_get_capFSize() != st.X86_SmallPage) {
        io.userError(@src(), "X86PageMapIO: Invalid page size.", .{});
        f.current_syscall_error.type = f.seL4_InvalidCapability;
        f.current_syscall_error.invalidCapNumber = 0;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    if (cap.frame_cap_get_capFMappedASID() != st.asidInvalid) {
        io.userError(@src(), "X86PageMapIO: Page already mapped.", .{});
        f.current_syscall_error.type = f.seL4_InvalidCapability;
        f.current_syscall_error.invalidCapNumber = 0;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    const io_space = tcbo.current_extra_caps.excaprefs[0].?.cap;
    const io_address = syscall.getSyscallArg(1, buffer) & ~t.MASK(t.PAGE_BITS);
    const paddr = hw.pptr_to_paddr(cap.frame_cap_get_capFBasePtr());

    if (io_space.get_capType() != .io_space_cap) {
        io.userError(@src(), "X86PageMapIO: Invalid IO space capability.", .{});
        f.current_syscall_error.type = f.seL4_InvalidCapability;
        f.current_syscall_error.invalidCapNumber = 0;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    const pci_request_id = io_space.io_space_cap_get_capPCIDevice();

    if (pci_request_id == st.asidInvalid) {
        io.userError(@src(), "X86PageMapIO: Invalid PCI device.", .{});
        f.current_syscall_error.type = f.seL4_InvalidCapability;
        f.current_syscall_error.invalidCapNumber = 0;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    const vtd_pte = lookup_first_table(io_space);

    if (vtd_pte == null) {
        // 1st Level Page Table is not installed
        f.current_syscall_error.type = f.seL4_FailedLookup;
        f.current_syscall_error.failedLookupWasSource = false;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    const lu_ret = lookupIOPTSlot(vtd_pte, io_address);
    if (lu_ret.status != .EXCEPTION_NONE or lu_ret.level != 0) {
        f.current_syscall_error.type = f.seL4_FailedLookup;
        f.current_syscall_error.failedLookupWasSource = false;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    if (iopte_get_addr(lu_ret.ioptSlot.?) != 0) {
        f.current_syscall_error.type = f.seL4_DeleteFirst;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    const dma_cap_rights_mask = st.rightsFromWord(syscall.getSyscallArg(0, buffer));
    const frame_cap_rights = cap.frame_cap_get_capFVMRights();

    const write = dma_cap_rights_mask.get_capAllowWrite() != 0 and (frame_cap_rights == st.VMReadWrite);
    const read = dma_cap_rights_mask.get_capAllowRead() != 0 and (frame_cap_rights != st.VMKernelOnly);
    if (!(write or read)) {
        f.current_syscall_error.type = f.seL4_InvalidArgument;
        f.current_syscall_error.invalidArgumentNumber = 0;
        return .EXCEPTION_SYSCALL_ERROR;
    }
    const iopte = iopte_new(paddr, @intFromBool(write), @intFromBool(read), 0);

    cap = cap.frame_cap_set_capFMapType(st.X86_MappingIOSpace);
    cap = cap.frame_cap_set_capFMappedASID(pci_request_id);
    cap = cap.frame_cap_set_capFMappedAddress(capIOAddress(io_address));

    thread.setThreadState(ks.NODE_STATE().ksCurThread, st.ThreadState_Restart);
    return performX86IOInvocationMap(cap, slot, iopte, lu_ret.ioptSlot.?);
}

pub fn deleteIOPageTable(io_pt_cap_in: cap_t) void {
    var io_pt_cap = io_pt_cap_in;

    if (io_pt_cap.io_page_table_cap_get_capIOPTIsMapped() != 0) {
        io_pt_cap = io_pt_cap.io_page_table_cap_set_capIOPTIsMapped(0);
        const level = io_pt_cap.io_page_table_cap_get_capIOPTLevel();
        const vtd_pte = lookup_first_table(io_pt_cap);

        if (vtd_pte == null) return;

        if (level == 0) {
            // if we have been overmapped or something
            if (hw.pptr_to_paddr(@intFromPtr(vtd_pte)) != hw.pptr_to_paddr(io_pt_cap.io_page_table_cap_get_capIOPTBasePtr())) return;
            clear_context(io_pt_cap);
            // IOTLB is invalidated later
        } else {
            const io_address = io_pt_cap.io_page_table_cap_get_capIOPTMappedAddress();
            const lu_ret = lookupIOPTSlot_resolve_levels(vtd_pte, io_address >> t.PAGE_BITS, level - 1, level - 1);

            // if we have been overmapped or something
            if (lu_ret.status != .EXCEPTION_NONE or lu_ret.level != 0) return;
            const ioptSlot = lu_ret.ioptSlot.?;
            if (iopte_get_addr(ioptSlot) != hw.pptr_to_paddr(io_pt_cap.io_page_table_cap_get_capIOPTBasePtr())) return;
            ioptSlot.* = vtd_pte_t.new(
                0, // Physical Address
                0, // Read Permission
                0, // Write Permission
            );
            // Removal of a Second-stage page-table entry
            m.flushCacheRange(@intFromPtr(ioptSlot), VTD_PTE_SIZE_BITS);
            // IOTLB is invalidated later
        }
        invalidate_iotlb(io_pt_cap);
    }
}

pub fn unmapIOPage(cap: cap_t) void {
    const io_address = cap.frame_cap_get_capFMappedAddress();
    const vtd_pte = lookup_first_table(cap);

    if (vtd_pte == null) return;

    const lu_ret = lookupIOPTSlot(vtd_pte, io_address);
    if (lu_ret.status != .EXCEPTION_NONE or lu_ret.level != 0) return;

    const ioptSlot = lu_ret.ioptSlot.?;
    if (iopte_get_addr(ioptSlot) != hw.pptr_to_paddr(cap.frame_cap_get_capFBasePtr())) return;

    ioptSlot.* = vtd_pte_t.new(
        0, // Physical Address
        0, // Read Permission
        0, // Write Permission
    );

    // Removal of a Second-stage page-table entry
    m.flushCacheRange(@intFromPtr(ioptSlot), VTD_PTE_SIZE_BITS);
    invalidate_iotlb(cap);
}

pub fn performX86IOUnMapInvocation(cap: cap_t, ctSlot: *cte_t) exception_t {
    _ = cap;
    unmapIOPage(ctSlot.cap);

    ctSlot.cap = ctSlot.cap.frame_cap_set_capFMappedAddress(0);
    ctSlot.cap = ctSlot.cap.frame_cap_set_capFMapType(st.X86_MappingNone);
    ctSlot.cap = ctSlot.cap.frame_cap_set_capFMappedASID(st.asidInvalid);

    return .EXCEPTION_NONE;
}

pub fn decodeX86IOSpaceInvocation(invLabel: t.word_t, cap: cap_t) exception_t {
    _ = .{ invLabel, cap };
    io.userError(@src(), "IOSpace capability has no invocations", .{});
    f.current_syscall_error.type = f.seL4_IllegalOperation;
    return .EXCEPTION_SYSCALL_ERROR;
}

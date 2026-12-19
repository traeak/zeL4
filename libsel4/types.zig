// SPDX-License-Identifier: BSD-2-Clause
//
// libsel4 types and constants for x86_64, following libsel4's
// include/sel4/simple_types.h, include/sel4/types.h, include/sel4/errors.h,
// include/sel4/constants.h, include/sel4/macros.h, include/sel4/objecttype.h,
// include/sel4/shared_types.h, include/sel4/bootinfo_types.h,
// include/sel4/faults.h, mode_include/64/sel4/mode/types.h,
// arch_include/x86/sel4/arch/{types,constants,objecttype,bootinfo_types,mapping}.h,
// sel4_arch_include/x86_64/sel4/sel4_arch/{types,constants,objecttype,mapping}.h
// and sel4_plat_include/pc99/sel4/plat/api/constants.h:
//   Copyright 2020, Data61, CSIRO (ABN 41 687 119 230)
//
// These are the C names and representations (the raw layer under a later
// typed API), so the generated stubs read like sel4_client.h and can be
// compared with it. No system calls here; this file compiles for the host.
// `zig build test-libsel4` (libsel4/check.zig) checks every constant, type
// and layout against the reference build's headers.
//
// C macros are untyped Zig constants (comptime_int), like a macro's
// integer literal. Enumerators of a typedef'd C enum have the typedef's
// type; those of an untypedef'd enum are untyped.

const shared = @import("shared_types");
const arch = @import("sel4_arch_types");
/// The build's configuration (build/config.zig), one per configuration.
const config = @import("sel4_config");

// ---- configuration (build/config.zig; checked against autoconf.h) --------

/// Non-MCS, x86_64 pc99, CONFIG_SYSCALL (the `syscall` instruction),
/// CONFIG_HUGE_PAGE, CONFIG_HAVE_FPU, CONFIG_DEBUG_BUILD and CONFIG_PRINTING
/// on; no VT-x, benchmarks, hardware debug API or
/// CONFIG_KERNEL_INVOCATION_REPORT_ERROR_IPC; one core or, in the SMP
/// configuration (M8), several; CONFIG_IOMMU in the IOMMU configuration
/// (M9). These are the values the headers below depend on.
pub const CONFIG_NUM_PRIORITIES = config.num_priorities;
pub const CONFIG_MAX_NUM_BOOTINFO_UNTYPED_CAPS = config.max_num_bootinfo_untyped_caps;
pub const CONFIG_RETYPE_FAN_OUT_LIMIT = config.retype_fan_out_limit;
/// x87 + SSE + AVX state (feature set 7).
pub const CONFIG_XSAVE_SIZE = config.xsave_size;
pub const CONFIG_MAX_NUM_NODES = config.max_num_nodes;
pub const CONFIG_NUM_DOMAINS = config.num_domains;
pub const CONFIG_NUM_DOMAIN_SCHEDULES = config.num_domain_schedules;
pub const CONFIG_ENABLE_SMP_SUPPORT = config.enable_smp_support;
pub const CONFIG_IOMMU = config.iommu;

// ---- simple_types.h ------------------------------------------------------

pub const seL4_Int8 = i8;
pub const seL4_Uint8 = u8;
pub const seL4_Int16 = i16;
pub const seL4_Uint16 = u16;
pub const seL4_Int32 = i32;
pub const seL4_Uint32 = u32;
pub const seL4_Int64 = i64;
pub const seL4_Uint64 = u64;

/// C's seL4_Bool is a signed char.
pub const seL4_Bool = seL4_Int8;
pub const seL4_True = 1;
pub const seL4_False = 0;
pub const int = c_int;
pub const long = c_long;

pub const seL4_Word = seL4_Uint64;
pub const seL4_CPtr = seL4_Word;

// ---- types.h, mode/types.h -----------------------------------------------

pub const seL4_NodeId = seL4_Word;
pub const seL4_PAddr = seL4_Word;
pub const seL4_Domain = seL4_Word;
pub const seL4_Time = seL4_Uint64;

pub const seL4_CNode = seL4_CPtr;
pub const seL4_IRQHandler = seL4_CPtr;
pub const seL4_IRQControl = seL4_CPtr;
pub const seL4_TCB = seL4_CPtr;
pub const seL4_Untyped = seL4_CPtr;
pub const seL4_DomainSet = seL4_CPtr;
pub const seL4_SchedContext = seL4_CPtr;
pub const seL4_SchedControl = seL4_CPtr;

pub const seL4_UntypedRetypeMaxObjects = CONFIG_RETYPE_FAN_OUT_LIMIT;
pub const seL4_NilData = 0;

pub const seL4_GuardSizeBits = 6;
pub const seL4_GuardBits = 58;
pub const seL4_BadgeBits = 64;

// ---- arch/types.h, sel4_arch/types.h -------------------------------------

pub const seL4_X64_PML4 = seL4_CPtr;
pub const seL4_X86_ASIDControl = seL4_CPtr;
pub const seL4_X86_ASIDPool = seL4_CPtr;
pub const seL4_X86_IOSpace = seL4_CPtr;
pub const seL4_X86_IOPort = seL4_CPtr;
pub const seL4_X86_IOPortControl = seL4_CPtr;
pub const seL4_X86_Page = seL4_CPtr;
pub const seL4_X86_PDPT = seL4_CPtr;
pub const seL4_X86_PageDirectory = seL4_CPtr;
pub const seL4_X86_PageTable = seL4_CPtr;
pub const seL4_X86_IOPageTable = seL4_CPtr;
pub const seL4_X86_EPTPML4 = seL4_CPtr;
pub const seL4_X86_EPTPDPT = seL4_CPtr;
pub const seL4_X86_EPTPD = seL4_CPtr;
pub const seL4_X86_EPTPT = seL4_CPtr;
pub const seL4_X86_VCPU = seL4_CPtr;

/// A C enum forced to word size (SEL4_FORCE_LONG_ENUM).
pub const seL4_X86_VMAttributes = c_ulong;
pub const seL4_X86_Default_VMAttributes: seL4_X86_VMAttributes = 0;
pub const seL4_X86_WriteBack: seL4_X86_VMAttributes = 0;
pub const seL4_X86_WriteThrough: seL4_X86_VMAttributes = 1;
pub const seL4_X86_CacheDisabled: seL4_X86_VMAttributes = 2;
pub const seL4_X86_Uncacheable: seL4_X86_VMAttributes = 3;
pub const seL4_X86_WriteCombining: seL4_X86_VMAttributes = 4;

pub const seL4_X86_EPT_VMAttributes = c_ulong;
pub const seL4_X86_EPT_Uncached_VMAttributes: seL4_X86_EPT_VMAttributes = 6;
pub const seL4_X86_EPT_Uncacheable: seL4_X86_EPT_VMAttributes = 0;
pub const seL4_X86_EPT_WriteCombining: seL4_X86_EPT_VMAttributes = 1;
pub const seL4_X86_EPT_WriteThrough: seL4_X86_EPT_VMAttributes = 4;
pub const seL4_X86_EPT_WriteProtected: seL4_X86_EPT_VMAttributes = 5;
pub const seL4_X86_EPT_WriteBack: seL4_X86_EPT_VMAttributes = 6;
pub const seL4_X86_EPT_Default_VMAttributes: seL4_X86_EPT_VMAttributes = 6;

pub const seL4_UserContext = extern struct {
    rip: seL4_Word,
    rsp: seL4_Word,
    rflags: seL4_Word,
    rax: seL4_Word,
    rbx: seL4_Word,
    rcx: seL4_Word,
    rdx: seL4_Word,
    rsi: seL4_Word,
    rdi: seL4_Word,
    rbp: seL4_Word,
    r8: seL4_Word,
    r9: seL4_Word,
    r10: seL4_Word,
    r11: seL4_Word,
    r12: seL4_Word,
    r13: seL4_Word,
    r14: seL4_Word,
    r15: seL4_Word,
    fs_base: seL4_Word,
    gs_base: seL4_Word,
};

/// Without CONFIG_X86_64_VTX_64BIT_GUESTS.
pub const seL4_VCPUContext = extern struct {
    eax: seL4_Word,
    ebx: seL4_Word,
    ecx: seL4_Word,
    edx: seL4_Word,
    esi: seL4_Word,
    edi: seL4_Word,
    ebp: seL4_Word,
};

// ---- errors.h ------------------------------------------------------------

/// The C enum; non-exhaustive because a reply label can hold any value.
pub const seL4_Error = enum(c_uint) {
    seL4_NoError = 0,
    seL4_InvalidArgument,
    seL4_InvalidCapability,
    seL4_IllegalOperation,
    seL4_RangeError,
    seL4_AlignmentError,
    seL4_FailedLookup,
    seL4_TruncatedMessage,
    seL4_DeleteFirst,
    seL4_RevokeFirst,
    seL4_NotEnoughMemory,
    seL4_NumErrors,
    _,
};

// The members under their C names.
pub const seL4_NoError = seL4_Error.seL4_NoError;
pub const seL4_InvalidArgument = seL4_Error.seL4_InvalidArgument;
pub const seL4_InvalidCapability = seL4_Error.seL4_InvalidCapability;
pub const seL4_IllegalOperation = seL4_Error.seL4_IllegalOperation;
pub const seL4_RangeError = seL4_Error.seL4_RangeError;
pub const seL4_AlignmentError = seL4_Error.seL4_AlignmentError;
pub const seL4_FailedLookup = seL4_Error.seL4_FailedLookup;
pub const seL4_TruncatedMessage = seL4_Error.seL4_TruncatedMessage;
pub const seL4_DeleteFirst = seL4_Error.seL4_DeleteFirst;
pub const seL4_RevokeFirst = seL4_Error.seL4_RevokeFirst;
pub const seL4_NotEnoughMemory = seL4_Error.seL4_NotEnoughMemory;
pub const seL4_NumErrors = seL4_Error.seL4_NumErrors;

// ---- objecttype.h, sel4_arch/objecttype.h, arch/objecttype.h -------------

/// enum api_object.
pub const seL4_ObjectType = c_uint;
pub const seL4_UntypedObject: seL4_ObjectType = 0;
pub const seL4_TCBObject: seL4_ObjectType = 1;
pub const seL4_EndpointObject: seL4_ObjectType = 2;
pub const seL4_NotificationObject: seL4_ObjectType = 3;
pub const seL4_CapTableObject: seL4_ObjectType = 4;
pub const seL4_NonArchObjectTypeCount: seL4_ObjectType = 5;
/// Deprecated upstream: use seL4_NotificationObject.
pub const seL4_AsyncEndpointObject: seL4_ObjectType = seL4_NotificationObject;
pub const api_object_t = seL4_Word;

/// enum _mode_object (CONFIG_HUGE_PAGE).
pub const seL4_seL4ArchObjectType = c_uint;
pub const seL4_X86_PDPTObject: seL4_seL4ArchObjectType = seL4_NonArchObjectTypeCount;
pub const seL4_X64_PML4Object: seL4_seL4ArchObjectType = seL4_NonArchObjectTypeCount + 1;
pub const seL4_X64_HugePageObject: seL4_seL4ArchObjectType = seL4_NonArchObjectTypeCount + 2;
pub const seL4_ModeObjectTypeCount: seL4_seL4ArchObjectType = seL4_NonArchObjectTypeCount + 3;
pub const seL4_IA32_PDPTObject = seL4_X86_PDPTObject;

/// enum _object (no CONFIG_VTX).
pub const seL4_ArchObjectType = c_uint;
pub const seL4_X86_4K: seL4_ArchObjectType = seL4_ModeObjectTypeCount;
pub const seL4_X86_LargePageObject: seL4_ArchObjectType = seL4_ModeObjectTypeCount + 1;
pub const seL4_X86_PageTableObject: seL4_ArchObjectType = seL4_ModeObjectTypeCount + 2;
pub const seL4_X86_PageDirectoryObject: seL4_ArchObjectType = seL4_ModeObjectTypeCount + 3;
/// Only with CONFIG_IOMMU; without it C has a macro out of the enum's range.
pub const seL4_X86_IOPageTableObject = if (CONFIG_IOMMU) @as(seL4_ArchObjectType, seL4_ModeObjectTypeCount + 4) else 0xffffff;
pub const seL4_ObjectTypeCount: seL4_ArchObjectType = seL4_ModeObjectTypeCount + if (CONFIG_IOMMU) 5 else 4;
pub const object_t = seL4_Word;

/// Object types absent from every configuration.
pub const seL4_X86_VCPUObject = 0xfffffe;
pub const seL4_X86_EPTPML4Object = 0xfffffd;
pub const seL4_X86_EPTPDPTObject = 0xfffffc;
pub const seL4_X86_EPTPDObject = 0xfffffb;
pub const seL4_X86_EPTPTObject = 0xfffffa;

// ---- constants.h ---------------------------------------------------------

// enum priorityConstants
pub const seL4_InvalidPrio = -1;
pub const seL4_MinPrio = 0;
pub const seL4_MaxPrio = CONFIG_NUM_PRIORITIES - 1;

// enum seL4_MsgLimits
pub const seL4_MsgLengthBits = 7;
pub const seL4_MsgExtraCapBits = 2;
pub const seL4_MsgMaxLength = 120;

pub const seL4_MsgMaxExtraCaps = (1 << seL4_MsgExtraCapBits) - 1;

pub const seL4_CapRightsBits = 4;

pub const seL4_LookupFailureType = c_ulong;
pub const seL4_NoFailure: seL4_LookupFailureType = 0;
pub const seL4_InvalidRoot: seL4_LookupFailureType = 1;
pub const seL4_MissingCapability: seL4_LookupFailureType = 2;
pub const seL4_DepthMismatch: seL4_LookupFailureType = 3;
pub const seL4_GuardMismatch: seL4_LookupFailureType = 4;

/// Flags for seL4_TCB_Set_Flags.
pub const seL4_TCBFlag = c_ulong;
pub const seL4_TCBFlag_NoFlag: seL4_TCBFlag = 0x0;
pub const seL4_TCBFlag_fpuDisabled: seL4_TCBFlag = 0x1;
/// With CONFIG_HAVE_FPU.
pub const seL4_TCBFlag_MASK: seL4_TCBFlag = seL4_TCBFlag_NoFlag | seL4_TCBFlag_fpuDisabled;

// ---- sel4_arch/constants.h -----------------------------------------------

pub const TLS_GDT_ENTRY = 7;
pub const TLS_GDT_SELECTOR = (TLS_GDT_ENTRY << 3) | 3;

pub const IPCBUF_GDT_ENTRY = 8;
pub const IPCBUF_GDT_SELECTOR = (IPCBUF_GDT_ENTRY << 3) | 3;

pub const seL4_DataFault = 0;
pub const seL4_InstructionFault = 1;

// For x86-64, the large page size is 2 MiB and huge page size is 1 GiB.
pub const seL4_WordBits = 64;
pub const seL4_WordSizeBits = 3;
pub const seL4_PageBits = 12;
pub const seL4_SlotBits = 5;
/// CONFIG_XSAVE_SIZE is at least 832.
pub const seL4_TCBBits = if (832 <= CONFIG_XSAVE_SIZE) 12 else 11;
pub const seL4_EndpointBits = 4;
/// Without CONFIG_KERNEL_MCS.
pub const seL4_NotificationBits = 5;

pub const seL4_PageTableBits = 12;
pub const seL4_PageTableEntryBits = 3;
pub const seL4_PageTableIndexBits = 9;

pub const seL4_PageDirBits = 12;
pub const seL4_PageDirEntryBits = 3;
pub const seL4_PageDirIndexBits = 9;

pub const seL4_PDPTBits = 12;
pub const seL4_PDPTEntryBits = 3;
pub const seL4_PDPTIndexBits = 9;

pub const seL4_PML4Bits = 12;
pub const seL4_PML4EntryBits = 3;
pub const seL4_PML4IndexBits = 9;
pub const seL4_VSpaceBits = seL4_PML4Bits;

pub const seL4_IOPageTableBits = 12;
pub const seL4_IOPageTableIndexBits = 9;
pub const seL4_IOPageTableEntryBits = 3;

pub const seL4_LargePageBits = 21;
pub const seL4_HugePageBits = 30;
pub const seL4_NumASIDPoolsBits = 3;
pub const seL4_ASIDPoolBits = 12;
pub const seL4_ASIDPoolIndexBits = 9;

// Untyped size limits.
pub const seL4_MinUntypedBits = 4;
pub const seL4_MaxUntypedBits = 47;

comptime {
    // SEL4_SIZE_SANITY
    if (seL4_PageTableEntryBits + seL4_PageTableIndexBits != seL4_PageTableBits) @compileError("PageTable size");
    if (seL4_PageDirEntryBits + seL4_PageDirIndexBits != seL4_PageDirBits) @compileError("PageDir size");
    if (seL4_PDPTEntryBits + seL4_PDPTIndexBits != seL4_PDPTBits) @compileError("PDPT size");
    if (seL4_PML4EntryBits + seL4_PML4IndexBits != seL4_PML4Bits) @compileError("PML4 size");
    if (seL4_WordSizeBits + seL4_ASIDPoolIndexBits != seL4_ASIDPoolBits) @compileError("ASIDPool size");
    if (seL4_IOPageTableEntryBits + seL4_IOPageTableIndexBits != seL4_IOPageTableBits) @compileError("IOPageTable size");
    if (@sizeOf(seL4_Word) != 1 << seL4_WordSizeBits) @compileError("seL4_WordSizeBits");
    if (8 * @sizeOf(seL4_Word) != seL4_WordBits) @compileError("seL4_WordBits");
}

/// Message register indices of a VM fault message.
pub const seL4_VMFault_Msg = c_ulong;
pub const seL4_VMFault_IP: seL4_VMFault_Msg = 0;
pub const seL4_VMFault_Addr: seL4_VMFault_Msg = 1;
pub const seL4_VMFault_PrefetchFault: seL4_VMFault_Msg = 2;
pub const seL4_VMFault_FSR: seL4_VMFault_Msg = 3;
pub const seL4_VMFault_Length: seL4_VMFault_Msg = 4;

/// Message register indices of an unknown-syscall fault message.
pub const seL4_UnknownSyscall_Msg = c_ulong;
pub const seL4_UnknownSyscall_RAX: seL4_UnknownSyscall_Msg = 0;
pub const seL4_UnknownSyscall_RBX: seL4_UnknownSyscall_Msg = 1;
pub const seL4_UnknownSyscall_RCX: seL4_UnknownSyscall_Msg = 2;
pub const seL4_UnknownSyscall_RDX: seL4_UnknownSyscall_Msg = 3;
pub const seL4_UnknownSyscall_RSI: seL4_UnknownSyscall_Msg = 4;
pub const seL4_UnknownSyscall_RDI: seL4_UnknownSyscall_Msg = 5;
pub const seL4_UnknownSyscall_RBP: seL4_UnknownSyscall_Msg = 6;
pub const seL4_UnknownSyscall_R8: seL4_UnknownSyscall_Msg = 7;
pub const seL4_UnknownSyscall_R9: seL4_UnknownSyscall_Msg = 8;
pub const seL4_UnknownSyscall_R10: seL4_UnknownSyscall_Msg = 9;
pub const seL4_UnknownSyscall_R11: seL4_UnknownSyscall_Msg = 10;
pub const seL4_UnknownSyscall_R12: seL4_UnknownSyscall_Msg = 11;
pub const seL4_UnknownSyscall_R13: seL4_UnknownSyscall_Msg = 12;
pub const seL4_UnknownSyscall_R14: seL4_UnknownSyscall_Msg = 13;
pub const seL4_UnknownSyscall_R15: seL4_UnknownSyscall_Msg = 14;
pub const seL4_UnknownSyscall_FaultIP: seL4_UnknownSyscall_Msg = 15;
pub const seL4_UnknownSyscall_SP: seL4_UnknownSyscall_Msg = 16;
pub const seL4_UnknownSyscall_FLAGS: seL4_UnknownSyscall_Msg = 17;
pub const seL4_UnknownSyscall_Syscall: seL4_UnknownSyscall_Msg = 18;
pub const seL4_UnknownSyscall_Length: seL4_UnknownSyscall_Msg = 19;

/// Message register indices of a user exception message.
pub const seL4_UserException_Msg = c_ulong;
pub const seL4_UserException_FaultIP: seL4_UserException_Msg = 0;
pub const seL4_UserException_SP: seL4_UserException_Msg = 1;
pub const seL4_UserException_FLAGS: seL4_UserException_Msg = 2;
pub const seL4_UserException_Number: seL4_UserException_Msg = 3;
pub const seL4_UserException_Code: seL4_UserException_Msg = 4;
pub const seL4_UserException_Length: seL4_UserException_Msg = 5;

pub const seL4_FastMessageRegisters = 4;

/// The IPC buffer is 1024 bytes.
pub const seL4_IPCBufferSizeBits = 10;

/// (Deprecated) First address in the virtual address space that is not
/// accessible to user level.
pub const seL4_UserTop = 0x00007ffffffff000;
/// Last address in the virtual address space accessible to user level.
pub const seL4_UserVSpaceTop = seL4_UserTop - 1;

// ---- arch/constants.h ----------------------------------------------------

/// MSIs do not go through VT-d translation by the kernel: a vector X
/// allocated for an MSI is programmed as X + IRQ_OFFSET.
pub const IRQ_OFFSET = 0x20 + 16;

/// The valid range of vectors for IOAPIC or MSI interrupts.
pub const VECTOR_MIN = 0;
pub const VECTOR_MAX = 109;

// Legacy definitions.
pub const MSI_MIN = VECTOR_MIN;
pub const MSI_MAX = VECTOR_MAX;

pub const seL4_VCPUBits = 14;
pub const seL4_X86_VCPUBits = seL4_VCPUBits;

pub const seL4_X86_EPTPML4EntryBits = 3;
pub const seL4_X86_EPTPML4IndexBits = 9;
pub const seL4_X86_EPTPML4Bits = seL4_X86_EPTPML4EntryBits + seL4_X86_EPTPML4IndexBits;

pub const seL4_X86_EPTPDPTEntryBits = 3;
pub const seL4_X86_EPTPDPTIndexBits = 9;
pub const seL4_X86_EPTPDPTBits = seL4_X86_EPTPDPTEntryBits + seL4_X86_EPTPDPTIndexBits;

pub const seL4_X86_EPTPDEntryBits = 3;
pub const seL4_X86_EPTPDIndexBits = 9;
pub const seL4_X86_EPTPDBits = seL4_X86_EPTPDEntryBits + seL4_X86_EPTPDIndexBits;

pub const seL4_X86_EPTPTEntryBits = 3;
pub const seL4_X86_EPTPTIndexBits = 9;
pub const seL4_X86_EPTPTBits = seL4_X86_EPTPTEntryBits + seL4_X86_EPTPTIndexBits;

// ---- sel4_arch/mapping.h, arch/mapping.h ---------------------------------

/// Message register holding the level a failed mapping lookup stopped at
/// (read by seL4_MappingFailedLookupLevel in sel4_sys).
pub const SEL4_MAPPING_LOOKUP_LEVEL = 2;
pub const SEL4_MAPPING_LOOKUP_NO_PT = 21;
pub const SEL4_MAPPING_LOOKUP_NO_PD = 30;
pub const SEL4_MAPPING_LOOKUP_NO_PDPT = 39;
pub const SEL4_MAPPING_LOOKUP_NO_EPTPDPT = 39;
pub const SEL4_MAPPING_LOOKUP_NO_EPTPD = 30;
pub const SEL4_MAPPING_LOOKUP_NO_EPTPT = 21;

// ---- bitfield types (generated by bfgen from shared_types.bf and
// sel4_arch/types.bf), with the C names of their functions ---------------

pub const seL4_MessageInfo_t = shared.seL4_MessageInfo_t;
pub const seL4_CapRights_t = shared.seL4_CapRights_t;
pub const seL4_CNode_CapData_t = shared.seL4_CNode_CapData_t;
/// The badge that makes an IOSpace cap for one PCI device from the master
/// cap (seL4_CapIOSpace). Only with CONFIG_IOMMU.
pub const seL4_X86_IOSpace_CapData_t = if (CONFIG_IOMMU) arch.seL4_X86_IOSpace_CapData_t else void;
pub const seL4_Fault_t = arch.seL4_Fault_t;
pub const seL4_Fault_tag_t = arch.seL4_Fault_tag_t;

pub const seL4_MessageInfo_new = seL4_MessageInfo_t.new;
pub const seL4_MessageInfo_get_label = seL4_MessageInfo_t.get_label;
pub const seL4_MessageInfo_set_label = seL4_MessageInfo_t.set_label;
pub const seL4_MessageInfo_get_capsUnwrapped = seL4_MessageInfo_t.get_capsUnwrapped;
pub const seL4_MessageInfo_set_capsUnwrapped = seL4_MessageInfo_t.set_capsUnwrapped;
pub const seL4_MessageInfo_get_extraCaps = seL4_MessageInfo_t.get_extraCaps;
pub const seL4_MessageInfo_set_extraCaps = seL4_MessageInfo_t.set_extraCaps;
pub const seL4_MessageInfo_get_length = seL4_MessageInfo_t.get_length;
pub const seL4_MessageInfo_set_length = seL4_MessageInfo_t.set_length;

pub const seL4_CapRights_new = seL4_CapRights_t.new;
pub const seL4_CapRights_get_capAllowGrantReply = seL4_CapRights_t.get_capAllowGrantReply;
pub const seL4_CapRights_set_capAllowGrantReply = seL4_CapRights_t.set_capAllowGrantReply;
pub const seL4_CapRights_get_capAllowGrant = seL4_CapRights_t.get_capAllowGrant;
pub const seL4_CapRights_set_capAllowGrant = seL4_CapRights_t.set_capAllowGrant;
pub const seL4_CapRights_get_capAllowRead = seL4_CapRights_t.get_capAllowRead;
pub const seL4_CapRights_set_capAllowRead = seL4_CapRights_t.set_capAllowRead;
pub const seL4_CapRights_get_capAllowWrite = seL4_CapRights_t.get_capAllowWrite;
pub const seL4_CapRights_set_capAllowWrite = seL4_CapRights_t.set_capAllowWrite;

pub const seL4_CNode_CapData_new = seL4_CNode_CapData_t.new;
pub const seL4_CNode_CapData_get_guard = seL4_CNode_CapData_t.get_guard;
pub const seL4_CNode_CapData_set_guard = seL4_CNode_CapData_t.set_guard;
pub const seL4_CNode_CapData_get_guardSize = seL4_CNode_CapData_t.get_guardSize;
pub const seL4_CNode_CapData_set_guardSize = seL4_CNode_CapData_t.set_guardSize;

// Fault labels (enum seL4_Fault_tag, from sel4_arch/types.bf).
pub const seL4_Fault_NullFault: seL4_Word = @backingInt(seL4_Fault_tag_t.NullFault);
pub const seL4_Fault_CapFault: seL4_Word = @backingInt(seL4_Fault_tag_t.CapFault);
pub const seL4_Fault_UnknownSyscall: seL4_Word = @backingInt(seL4_Fault_tag_t.UnknownSyscall);
pub const seL4_Fault_UserException: seL4_Word = @backingInt(seL4_Fault_tag_t.UserException);
pub const seL4_Fault_VMFault: seL4_Word = @backingInt(seL4_Fault_tag_t.VMFault);

// ---- shared_types.h ------------------------------------------------------

/// The IPC buffer, aligned to its own size (1024 bytes) as in C.
pub const seL4_IPCBuffer = extern struct {
    tag: seL4_MessageInfo_t align(@sizeOf(IPCBufferFields)),
    msg: [seL4_MsgMaxLength]seL4_Word,
    userData: seL4_Word,
    caps_or_badges: [seL4_MsgMaxExtraCaps]seL4_Word,
    receiveCNode: seL4_CPtr,
    receiveIndex: seL4_CPtr,
    receiveDepth: seL4_Word,
};

/// seL4_IPCBuffer's fields at natural alignment, to size the alignment.
const IPCBufferFields = extern struct {
    tag: seL4_MessageInfo_t,
    msg: [seL4_MsgMaxLength]seL4_Word,
    userData: seL4_Word,
    caps_or_badges: [seL4_MsgMaxExtraCaps]seL4_Word,
    receiveCNode: seL4_CPtr,
    receiveIndex: seL4_CPtr,
    receiveDepth: seL4_Word,
};

/// Message register indices of a cap fault message.
pub const seL4_CapFault_Msg = c_ulong;
pub const seL4_CapFault_IP: seL4_CapFault_Msg = 0;
pub const seL4_CapFault_Addr: seL4_CapFault_Msg = 1;
pub const seL4_CapFault_InRecvPhase: seL4_CapFault_Msg = 2;
pub const seL4_CapFault_LookupFailureType: seL4_CapFault_Msg = 3;
pub const seL4_CapFault_BitsLeft: seL4_CapFault_Msg = 4;
pub const seL4_CapFault_DepthMismatch_BitsFound: seL4_CapFault_Msg = 5;
pub const seL4_CapFault_GuardMismatch_GuardFound: seL4_CapFault_Msg = seL4_CapFault_DepthMismatch_BitsFound;
pub const seL4_CapFault_GuardMismatch_BitsFound: seL4_CapFault_Msg = 6;

pub const seL4_ReadWrite = seL4_CapRights_new(0, 0, 1, 1);
pub const seL4_AllRights = seL4_CapRights_new(1, 1, 1, 1);
pub const seL4_CanRead = seL4_CapRights_new(0, 0, 1, 0);
pub const seL4_CanWrite = seL4_CapRights_new(0, 0, 0, 1);
pub const seL4_CanGrant = seL4_CapRights_new(0, 1, 0, 0);
pub const seL4_CanGrantReply = seL4_CapRights_new(1, 0, 0, 0);
pub const seL4_NoWrite = seL4_CapRights_new(1, 1, 1, 0);
pub const seL4_NoRead = seL4_CapRights_new(1, 1, 0, 1);
pub const seL4_NoRights = seL4_CapRights_new(0, 0, 0, 0);

// ---- faults.h (the pure helpers; seL4_getFault is in sel4_sys) -----------

pub fn seL4_isVMFault_tag(tag: seL4_MessageInfo_t) bool {
    return seL4_MessageInfo_get_label(tag) == seL4_Fault_VMFault;
}

pub fn seL4_isUnknownSyscall_tag(tag: seL4_MessageInfo_t) bool {
    return seL4_MessageInfo_get_label(tag) == seL4_Fault_UnknownSyscall;
}

pub fn seL4_isUserException_tag(tag: seL4_MessageInfo_t) bool {
    return seL4_MessageInfo_get_label(tag) == seL4_Fault_UserException;
}

pub fn seL4_isNullFault_tag(tag: seL4_MessageInfo_t) bool {
    return seL4_MessageInfo_get_label(tag) == seL4_Fault_NullFault;
}

pub fn seL4_isCapFault_tag(tag: seL4_MessageInfo_t) bool {
    return seL4_MessageInfo_get_label(tag) == seL4_Fault_CapFault;
}

// ---- bootinfo_types.h ----------------------------------------------------

// enum seL4_RootCNodeCapSlots
pub const seL4_CapNull = 0; // null cap
pub const seL4_CapInitThreadTCB = 1; // initial thread's TCB cap
pub const seL4_CapInitThreadCNode = 2; // initial thread's root CNode cap
pub const seL4_CapInitThreadVSpace = 3; // initial thread's VSpace cap
pub const seL4_CapIRQControl = 4; // global IRQ controller cap
pub const seL4_CapASIDControl = 5; // global ASID controller cap
pub const seL4_CapInitThreadASIDPool = 6; // initial thread's ASID pool cap
pub const seL4_CapIOPortControl = 7; // global IO port control cap (null cap if not supported)
pub const seL4_CapIOSpace = 8; // global IO space cap (null cap if no IOMMU support)
pub const seL4_CapBootInfoFrame = 9; // bootinfo frame cap
pub const seL4_CapInitThreadIPCBuffer = 10; // initial thread's IPC buffer frame cap
pub const seL4_CapDomain = 11; // global domain controller cap
pub const seL4_CapSMMUSIDControl = 12; // global SMMU SID controller cap, null cap if not supported
pub const seL4_CapSMMUCBControl = 13; // global SMMU CB controller cap, null cap if not supported
pub const seL4_CapInitThreadSC = 14; // initial thread's scheduling context cap, null cap if not supported
pub const seL4_CapSMC = 15; // global SMC cap, null cap if not supported
pub const seL4_NumInitialCaps = 16;

/// Legacy name.
pub const seL4_CapInitThreadPD = seL4_CapInitThreadVSpace;

pub const seL4_SlotPos = seL4_Word;

pub const seL4_SlotRegion = extern struct {
    /// First CNode slot position of the region.
    start: seL4_SlotPos,
    /// First CNode slot position after the region.
    end: seL4_SlotPos,
};

pub const seL4_UntypedDesc = extern struct {
    /// Physical address of the untyped cap.
    paddr: seL4_Word,
    /// Size (2^n) bytes of each untyped.
    sizeBits: seL4_Uint8,
    /// Whether the untyped is a device.
    isDevice: seL4_Uint8,
    padding: [@sizeOf(seL4_Word) - 2 * @sizeOf(seL4_Uint8)]seL4_Uint8,
};

comptime {
    if (@sizeOf(seL4_UntypedDesc) != 2 * @sizeOf(seL4_Word)) @compileError("invalid_seL4_UntypedDesc");
}

/// Without CONFIG_KERNEL_MCS (no schedcontrol region).
pub const seL4_BootInfo = extern struct {
    /// Length of any additional bootinfo information.
    extraLen: seL4_Word,
    /// ID [0..numNodes-1] of the seL4 node (0 if uniprocessor).
    nodeID: seL4_NodeId,
    /// Number of seL4 nodes (1 if uniprocessor).
    numNodes: seL4_Word,
    /// Number of IOMMU PT levels (0 if no IOMMU support).
    numIOPTLevels: seL4_Word,
    /// The initial thread's IPC buffer.
    ipcBuffer: *seL4_IPCBuffer,
    /// Empty slots (null caps).
    empty: seL4_SlotRegion,
    /// Shared-frame caps (shared between seL4 nodes).
    sharedFrames: seL4_SlotRegion,
    /// Userland-image frame caps.
    userImageFrames: seL4_SlotRegion,
    /// Userland-image paging structure caps.
    userImagePaging: seL4_SlotRegion,
    /// IOSpace caps for ARM SMMU.
    ioSpaceCaps: seL4_SlotRegion,
    /// Caps for any pages used to back the additional bootinfo information.
    extraBIPages: seL4_SlotRegion,
    /// Initial thread's root CNode size (2^n slots).
    initThreadCNodeSizeBits: seL4_Word,
    /// Initial thread's domain ID.
    initThreadDomain: seL4_Domain,
    /// Untyped-object caps (untyped caps).
    untyped: seL4_SlotRegion,
    /// Information about each untyped.
    untypedList: [CONFIG_MAX_NUM_BOOTINFO_UNTYPED_CAPS]seL4_UntypedDesc,
};

pub const seL4_BootInfoFrameBits = seL4_PageBits;
pub const seL4_BootInfoFrameSize = 1 << seL4_BootInfoFrameBits;

comptime {
    if (seL4_BootInfoFrameSize < @sizeOf(seL4_BootInfo)) @compileError("invalid_seL4_BootInfoFrameSize");
}

/// Identifiers of the extra bootinfo chunks.
pub const seL4_BootInfoID = c_ulong;
pub const SEL4_BOOTINFO_HEADER_PADDING: seL4_BootInfoID = 0;
pub const SEL4_BOOTINFO_HEADER_X86_VBE: seL4_BootInfoID = 1;
pub const SEL4_BOOTINFO_HEADER_X86_MBMMAP: seL4_BootInfoID = 2;
pub const SEL4_BOOTINFO_HEADER_X86_ACPI_RSDP: seL4_BootInfoID = 3;
pub const SEL4_BOOTINFO_HEADER_X86_FRAMEBUFFER: seL4_BootInfoID = 4;
/// Frequency in MHz.
pub const SEL4_BOOTINFO_HEADER_X86_TSC_FREQ: seL4_BootInfoID = 5;
/// Device tree.
pub const SEL4_BOOTINFO_HEADER_FDT: seL4_BootInfoID = 6;
pub const SEL4_BOOTINFO_HEADER_NUM: seL4_BootInfoID = 7;

/// Header of an extra bootinfo chunk.
pub const seL4_BootInfoHeader = extern struct {
    /// Identifier of the following blob.
    id: seL4_Word,
    /// Length of the chunk, including this header.
    len: seL4_Word,
};

comptime {
    if (@sizeOf(seL4_BootInfoHeader) != 2 * @sizeOf(seL4_Word)) @compileError("invalid_seL4_BootInfoHeader");
}

// ---- arch/bootinfo_types.h -----------------------------------------------
// SEL4_PACKED structs: extern structs whose multi-byte fields are align(1).

pub const SEL4_MULTIBOOT_MAX_MMAP_ENTRIES = 50;
pub const SEL4_MULTIBOOT_RAM_REGION_TYPE = 1;

pub const seL4_VBEInfoBlock_t = extern struct {
    signature: [4]u8,
    version: seL4_Uint16 align(1),
    oemStringPtr: seL4_Uint32 align(1),
    capabilities: seL4_Uint32 align(1),
    modeListPtr: seL4_Uint32 align(1),
    totalMemory: seL4_Uint16 align(1),
    oemSoftwareRev: seL4_Uint16 align(1),
    oemVendorNamePtr: seL4_Uint32 align(1),
    oemProductNamePtr: seL4_Uint32 align(1),
    oemProductRevPtr: seL4_Uint32 align(1),
    reserved: [222]seL4_Uint8,
    oemData: [256]seL4_Uint8,
};

pub const seL4_VBEModeInfoCommon_t = extern struct {
    modeAttr: seL4_Uint16 align(1),
    winAAttr: seL4_Uint8,
    winBAttr: seL4_Uint8,
    winGranularity: seL4_Uint16 align(1),
    winSize: seL4_Uint16 align(1),
    winASeg: seL4_Uint16 align(1),
    winBSeg: seL4_Uint16 align(1),
    winFuncPtr: seL4_Uint32 align(1),
    bytesPerScanLine: seL4_Uint16 align(1),
};

pub const seL4_VBEInfo12Part1_t = extern struct {
    xRes: seL4_Uint16 align(1),
    yRes: seL4_Uint16 align(1),
    xCharSize: seL4_Uint8,
    yCharSize: seL4_Uint8,
    planes: seL4_Uint8,
    bitsPerPixel: seL4_Uint8,
    banks: seL4_Uint8,
    memoryModel: seL4_Uint8,
    bankSize: seL4_Uint8,
    imagePages: seL4_Uint8,
    reserved1: seL4_Uint8,
};

pub const seL4_VBEInfo12Part2_t = extern struct {
    redLen: seL4_Uint8,
    redOff: seL4_Uint8,
    greenLen: seL4_Uint8,
    greenOff: seL4_Uint8,
    blueLen: seL4_Uint8,
    blueOff: seL4_Uint8,
    rsvdLen: seL4_Uint8,
    rsvdOff: seL4_Uint8,
    /// Direct color mode attributes.
    directColorInfo: seL4_Uint8,
};

pub const seL4_VBEInfo20_t = extern struct {
    physBasePtr: seL4_Uint32 align(1),
    reserved2: [6]seL4_Uint8,
};

pub const seL4_VBEInfo30_t = extern struct {
    linBytesPerScanLine: seL4_Uint16 align(1),
    bnkImagePages: seL4_Uint8,
    linImagePages: seL4_Uint8,
    linRedLen: seL4_Uint8,
    linRedOff: seL4_Uint8,
    linGreenLen: seL4_Uint8,
    linGreenOff: seL4_Uint8,
    linBlueLen: seL4_Uint8,
    linBlueOff: seL4_Uint8,
    linRsvdLen: seL4_Uint8,
    linRsvdOff: seL4_Uint8,
    maxPixelClock: seL4_Uint32 align(1),
    modeId: seL4_Uint16 align(1),
    depth: seL4_Uint8,
};

pub const seL4_VBEModeInfoBlock_t = extern struct {
    /// All VBE revisions.
    vbe_common: seL4_VBEModeInfoCommon_t,
    /// VBE 1.2+.
    vbe12_part1: seL4_VBEInfo12Part1_t,
    vbe12_part2: seL4_VBEInfo12Part2_t,
    /// VBE 2.0+.
    vbe20: seL4_VBEInfo20_t,
    /// VBE 3.0+.
    vbe30: seL4_VBEInfo30_t,
    reserved3: [187]seL4_Uint8,
};

pub const seL4_X86_BootInfo_VBE = extern struct {
    header: seL4_BootInfoHeader align(1),
    vbeInfoBlock: seL4_VBEInfoBlock_t,
    vbeModeInfoBlock: seL4_VBEModeInfoBlock_t,
    vbeMode: seL4_Uint32 align(1),
    vbeInterfaceSeg: seL4_Uint32 align(1),
    vbeInterfaceOff: seL4_Uint32 align(1),
    vbeInterfaceLen: seL4_Uint32 align(1),
};

/// A Multiboot memory map entry.
pub const seL4_X86_mb_mmap_t = extern struct {
    /// Size of this struct in bytes.
    size: u32 align(1),
    /// Physical address of the start of this region.
    base_addr: u64 align(1),
    /// Length of the region in bytes.
    length: u64 align(1),
    /// Memory type of the region; type 1 is RAM.
    type: u32 align(1),
};

pub const seL4_X86_BootInfo_mmap_t = extern struct {
    header: seL4_BootInfoHeader align(1),
    mmap_length: seL4_Uint32 align(1),
    mmap: [SEL4_MULTIBOOT_MAX_MMAP_ENTRIES]seL4_X86_mb_mmap_t,
};

/// struct multiboot2_fb, which libsel4 does not define.
pub const seL4_X86_BootInfo_fb_t = opaque {};

// SPDX-License-Identifier: BSD-2-Clause
//
// The parts of libsel4's headers the kernel uses: object sizes, the initial
// CNode's slots and the bootinfo frame. Ported from seL4
// libsel4/include/sel4/{constants,bootinfo_types}.h,
// libsel4/arch_include/x86/sel4/arch/bootinfo_types.h and
// libsel4/sel4_arch_include/x86_64/sel4/sel4_arch/constants.h:
//   Copyright 2014, General Dynamics C4 Systems
//
// Layouts are checked against the reference kernel's debug info below. The
// constants are checked indirectly: the bootinfo dump test compares the
// slot layout and object placement they determine with the reference
// kernel's.

const std = @import("std");
const config = @import("config");

pub const seL4_Word = u64;
pub const seL4_SlotPos = seL4_Word;

// ---- object sizes (x86_64) ----

pub const seL4_WordBits = 64;
pub const seL4_WordSizeBits = 3;
pub const seL4_PageBits = 12;
pub const seL4_SlotBits = 5;
pub const seL4_TCBBits = if (832 <= config.xsave_size) 12 else 11;
pub const seL4_EndpointBits = 4;
pub const seL4_NotificationBits = if (config.kernel_mcs) 6 else 5;
pub const seL4_PageTableBits = 12;
pub const seL4_PageTableEntryBits = 3;
pub const seL4_PageTableIndexBits = 9;
pub const seL4_PageDirBits = 12;
pub const seL4_PDPTBits = 12;
pub const seL4_PML4Bits = 12;
pub const seL4_VSpaceBits = seL4_PML4Bits;
pub const seL4_LargePageBits = 21;
pub const seL4_HugePageBits = 30;
pub const seL4_NumASIDPoolsBits = 3;
pub const seL4_ASIDPoolBits = 12;
pub const seL4_ASIDPoolIndexBits = 9;
pub const seL4_IOPageTableBits = 12;
pub const seL4_IOPageTableIndexBits = 9;
pub const seL4_IOPageTableEntryBits = 3;
pub const seL4_MinUntypedBits = 4;
pub const seL4_MaxUntypedBits = 47;
pub const seL4_IPCBufferSizeBits = 10;
pub const seL4_BootInfoFrameBits = seL4_PageBits;

pub const seL4_MaxPrio = config.num_priorities - 1;

// ---- the initial thread's CNode ----

pub const seL4_CapNull = 0;
pub const seL4_CapInitThreadTCB = 1;
pub const seL4_CapInitThreadCNode = 2;
pub const seL4_CapInitThreadVSpace = 3;
pub const seL4_CapIRQControl = 4;
pub const seL4_CapASIDControl = 5;
pub const seL4_CapInitThreadASIDPool = 6;
pub const seL4_CapIOPortControl = 7;
pub const seL4_CapIOSpace = 8;
pub const seL4_CapBootInfoFrame = 9;
pub const seL4_CapInitThreadIPCBuffer = 10;
pub const seL4_CapDomain = 11;
pub const seL4_CapSMMUSIDControl = 12;
pub const seL4_CapSMMUCBControl = 13;
pub const seL4_CapInitThreadSC = 14;
pub const seL4_CapSMC = 15;
pub const seL4_NumInitialCaps = 16;

// ---- the bootinfo frame ----

pub const seL4_SlotRegion = extern struct {
    start: seL4_SlotPos,
    end: seL4_SlotPos,
};

pub const seL4_UntypedDesc = extern struct {
    paddr: seL4_Word,
    sizeBits: u8,
    isDevice: u8,
    padding: [6]u8,
};

pub const seL4_BootInfo = extern struct {
    extraLen: seL4_Word,
    nodeID: seL4_Word,
    numNodes: seL4_Word,
    numIOPTLevels: seL4_Word,
    ipcBuffer: seL4_Word,
    empty: seL4_SlotRegion,
    sharedFrames: seL4_SlotRegion,
    userImageFrames: seL4_SlotRegion,
    userImagePaging: seL4_SlotRegion,
    ioSpaceCaps: seL4_SlotRegion,
    extraBIPages: seL4_SlotRegion,
    initThreadCNodeSizeBits: seL4_Word,
    initThreadDomain: seL4_Word,
    untyped: seL4_SlotRegion,
    untypedList: [config.max_num_bootinfo_untyped_caps]seL4_UntypedDesc,
};

pub const SEL4_BOOTINFO_HEADER_PADDING = 0;
pub const SEL4_BOOTINFO_HEADER_X86_VBE = 1;
pub const SEL4_BOOTINFO_HEADER_X86_MBMMAP = 2;
pub const SEL4_BOOTINFO_HEADER_X86_ACPI_RSDP = 3;
pub const SEL4_BOOTINFO_HEADER_X86_FRAMEBUFFER = 4;
pub const SEL4_BOOTINFO_HEADER_X86_TSC_FREQ = 5;
pub const SEL4_BOOTINFO_HEADER_FDT = 6;

pub const seL4_BootInfoHeader = extern struct {
    id: seL4_Word,
    len: seL4_Word,
};

pub const SEL4_MULTIBOOT_MAX_MMAP_ENTRIES = 50;

/// typedef struct multiboot2_fb seL4_X86_BootInfo_fb_t (packed, 22 bytes).
pub const seL4_X86_BootInfo_fb_t = @import("../arch/x86/kernel/multiboot2.zig").multiboot2_fb_t;

/// One Multiboot memory map entry (packed in the C headers).
pub const seL4_X86_mb_mmap_t = extern struct {
    bytes: [24]u8 align(1),
};

/// The Multiboot memory map as passed in the extra bootinfo (packed).
pub const seL4_X86_BootInfo_mmap_t = extern struct {
    header: seL4_BootInfoHeader align(1),
    mmap_length: u32 align(1),
    mmap: [SEL4_MULTIBOOT_MAX_MMAP_ENTRIES]seL4_X86_mb_mmap_t,
};

comptime {
    // Reference kernel: pahole -C seL4_BootInfo,seL4_X86_BootInfo_mmap,...
    std.debug.assert(@sizeOf(seL4_SlotRegion) == 16);
    std.debug.assert(@sizeOf(seL4_UntypedDesc) == 16);
    std.debug.assert(@offsetOf(seL4_BootInfo, "ipcBuffer") == 32);
    std.debug.assert(@offsetOf(seL4_BootInfo, "extraBIPages") == 120);
    std.debug.assert(@offsetOf(seL4_BootInfo, "untyped") == 152);
    std.debug.assert(@offsetOf(seL4_BootInfo, "untypedList") == 168);
    if (config.max_num_bootinfo_untyped_caps == 230) std.debug.assert(@sizeOf(seL4_BootInfo) == 3848);
    std.debug.assert(@sizeOf(seL4_BootInfo) <= 1 << seL4_BootInfoFrameBits);
    std.debug.assert(@sizeOf(seL4_X86_mb_mmap_t) == 24);
    std.debug.assert(@offsetOf(seL4_X86_BootInfo_mmap_t, "mmap_length") == 16);
    std.debug.assert(@offsetOf(seL4_X86_BootInfo_mmap_t, "mmap") == 20);
    std.debug.assert(@sizeOf(seL4_X86_BootInfo_mmap_t) == 1220);
}

// ---- TCB flags ----

pub const seL4_TCBFlag_NoFlag = 0x0;
pub const seL4_TCBFlag_fpuDisabled = 0x1;
pub const seL4_TCBFlag_MASK = seL4_TCBFlag_NoFlag | (if (config.have_fpu) seL4_TCBFlag_fpuDisabled else 0);

// ---- priorities, fast message registers, lookup failures and fault
// message layouts (sel4/constants.h, sel4/shared_types.h, x86_64
// sel4_arch/constants.h) ----

pub const seL4_MinPrio = 0;

pub const seL4_FastMessageRegisters = 4;

// seL4_LookupFailureType
pub const seL4_NoFailure = 0;
pub const seL4_InvalidRoot = 1;
pub const seL4_MissingCapability = 2;
pub const seL4_DepthMismatch = 3;
pub const seL4_GuardMismatch = 4;

// seL4_CapFault_Msg
pub const seL4_CapFault_IP = 0;
pub const seL4_CapFault_Addr = 1;
pub const seL4_CapFault_InRecvPhase = 2;
pub const seL4_CapFault_LookupFailureType = 3;
pub const seL4_CapFault_BitsLeft = 4;
pub const seL4_CapFault_DepthMismatch_BitsFound = 5;
pub const seL4_CapFault_GuardMismatch_GuardFound = seL4_CapFault_DepthMismatch_BitsFound;
pub const seL4_CapFault_GuardMismatch_BitsFound = 6;

// seL4_VMFault_Msg
pub const seL4_VMFault_IP = 0;
pub const seL4_VMFault_Addr = 1;
pub const seL4_VMFault_PrefetchFault = 2;
pub const seL4_VMFault_FSR = 3;
pub const seL4_VMFault_Length = 4;

// seL4_UnknownSyscall_Msg
pub const seL4_UnknownSyscall_RAX = 0;
pub const seL4_UnknownSyscall_RBX = 1;
pub const seL4_UnknownSyscall_RCX = 2;
pub const seL4_UnknownSyscall_RDX = 3;
pub const seL4_UnknownSyscall_RSI = 4;
pub const seL4_UnknownSyscall_RDI = 5;
pub const seL4_UnknownSyscall_RBP = 6;
pub const seL4_UnknownSyscall_R8 = 7;
pub const seL4_UnknownSyscall_R9 = 8;
pub const seL4_UnknownSyscall_R10 = 9;
pub const seL4_UnknownSyscall_R11 = 10;
pub const seL4_UnknownSyscall_R12 = 11;
pub const seL4_UnknownSyscall_R13 = 12;
pub const seL4_UnknownSyscall_R14 = 13;
pub const seL4_UnknownSyscall_R15 = 14;
pub const seL4_UnknownSyscall_FaultIP = 15;
pub const seL4_UnknownSyscall_SP = 16;
pub const seL4_UnknownSyscall_FLAGS = 17;
pub const seL4_UnknownSyscall_Syscall = 18;
pub const seL4_UnknownSyscall_Length = 19;

// seL4_UserException_Msg
pub const seL4_UserException_FaultIP = 0;
pub const seL4_UserException_SP = 1;
pub const seL4_UserException_FLAGS = 2;
pub const seL4_UserException_Number = 3;
pub const seL4_UserException_Code = 4;
pub const seL4_UserException_Length = 5;

// ---- object types (libsel4 sel4/objecttype.h, x86_64 sel4_arch and x86
// arch objecttype.h; non-MCS, huge pages, no VT-x) ----

pub const seL4_UntypedObject = 0;
pub const seL4_TCBObject = 1;
pub const seL4_EndpointObject = 2;
pub const seL4_NotificationObject = 3;
pub const seL4_CapTableObject = 4;
pub const seL4_NonArchObjectTypeCount = 5;
pub const seL4_X86_PDPTObject = seL4_NonArchObjectTypeCount;
pub const seL4_X64_PML4Object = 6;
pub const seL4_X64_HugePageObject = 7;
pub const seL4_ModeObjectTypeCount = 8;
pub const seL4_X86_4K = seL4_ModeObjectTypeCount;
pub const seL4_X86_LargePageObject = 9;
pub const seL4_X86_PageTableObject = 10;
pub const seL4_X86_PageDirectoryObject = 11;
pub const seL4_ObjectTypeCount = if (config.iommu) 13 else 12;
pub const seL4_X86_IOPageTableObject = if (config.iommu) 12 else 0xffffff;
pub const seL4_X86_VCPUObject = 0xfffffe;
pub const seL4_X86_EPTPML4Object = 0xfffffd;
pub const seL4_X86_EPTPDPTObject = 0xfffffc;
pub const seL4_X86_EPTPDObject = 0xfffffb;
pub const seL4_X86_EPTPTObject = 0xfffffa;

comptime {
    if (!config.huge_page or config.vtx or config.kernel_mcs)
        @compileError("object type numbering assumes huge pages, no VT-x/MCS");
}

// ---- message limits (sel4/constants.h) ----

pub const seL4_MsgLengthBits = 7;
pub const seL4_MsgExtraCapBits = 2;
pub const seL4_MsgMaxLength = 120;
pub const seL4_MsgMaxExtraCaps = (1 << seL4_MsgExtraCapBits) - 1;
pub const seL4_CapRightsBits = 4;

// ---- message info words (kernel include/api/types.h) ----

pub fn messageInfoFromWord_raw(w: seL4_Word) @import("shared_types").seL4_MessageInfo_t {
    return .{ .words = .{w} };
}

/// The message info in a user-supplied word, with the length clamped to
/// seL4_MsgMaxLength.
pub fn messageInfoFromWord(w: seL4_Word) @import("shared_types").seL4_MessageInfo_t {
    var mi: @import("shared_types").seL4_MessageInfo_t = .{ .words = .{w} };
    const len = mi.get_length();
    if (seL4_MsgMaxLength < len) {
        mi = mi.set_length(seL4_MsgMaxLength);
    }
    return mi;
}

pub fn wordFromMessageInfo(mi: @import("shared_types").seL4_MessageInfo_t) seL4_Word {
    return mi.words[0];
}

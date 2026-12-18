// SPDX-License-Identifier: GPL-2.0-only
//
// Untyped memory: retyping into new objects and resetting. Ported from seL4
// src/object/untyped.c and include/object/untyped.h:
//   Copyright 2014, General Dynamics C4 Systems
//
// MAX_FREE_INDEX is in kernel/object/structures.zig (the boot code uses it).

const std = @import("std");
const config = @import("config");
const api = @import("api");
const s = @import("structures");
const t = @import("../types.zig");
const st = @import("structures.zig");
const f = @import("../api/failures.zig");
const sel4 = @import("../api/sel4.zig");
const io = @import("../machine/io.zig");
const ks = @import("../model/statedata.zig");
const objecttype = @import("objecttype.zig");
const cnode = @import("cnode.zig");
const tcbo = @import("tcb.zig");
const cspace = @import("../kernel/cspace.zig");
const thread = @import("../kernel/thread.zig");
const kboot = @import("../kernel/boot.zig");
const preemption = @import("../model/preemption.zig");
const syscall = @import("../api/syscall.zig");
const arch_ot = @import("../arch/x86/object/objecttype.zig");
const mode_ot = @import("../arch/x86/64/object/objecttype.zig");

const cap_t = st.cap_t;
const cte_t = st.cte_t;

comptime {
    if (config.kernel_mcs) @compileError("MCS is not ported");
}

// ---- include/object/untyped.h ----
//
// Every untyped is assumed to be within seL4_MinUntypedBits and
// seL4_MaxUntypedBits (inclusive), and capFreeIndex counts in chunks of
// 2^seL4_MinUntypedBits.

pub inline fn FREE_INDEX_TO_OFFSET(freeIndex: t.word_t) t.word_t {
    return freeIndex << sel4.seL4_MinUntypedBits;
}

pub inline fn GET_FREE_REF(base: t.word_t, freeIndex: t.word_t) t.word_t {
    return base +% FREE_INDEX_TO_OFFSET(freeIndex);
}

pub inline fn GET_FREE_INDEX(base: t.word_t, free: t.word_t) t.word_t {
    return (free -% base) >> sel4.seL4_MinUntypedBits;
}

pub inline fn GET_OFFSET_FREE_PTR(base: t.word_t, offset: t.word_t) t.word_t {
    return base +% offset;
}

pub inline fn OFFSET_TO_FREE_INDEX(offset: t.word_t) t.word_t {
    return offset >> sel4.seL4_MinUntypedBits;
}

// ---- src/object/untyped.c ----

fn alignUp(baseValue: t.word_t, alignment: t.word_t) t.word_t {
    return (baseValue +% (t.BIT(alignment) -% 1)) & ~t.MASK(alignment);
}

/// The value C's `(int)x` passes to a `%d` conversion.
inline fn cInt(x: t.word_t) i32 {
    return @bitCast(@as(u32, @truncate(x)));
}

pub fn decodeUntypedInvocation(
    invLabel: t.word_t,
    length: t.word_t,
    slot: *cte_t,
    cap: cap_t,
    call: bool,
    buffer: ?[*]t.word_t,
) f.exception_t {
    _ = call;

    // Ensure operation is valid.
    if (invLabel != @backingInt(api.invocation_label_t.UntypedRetype)) {
        io.userError(@src(), "Untyped cap: Illegal operation attempted.", .{});
        f.current_syscall_error.type = f.seL4_IllegalOperation;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    // Ensure message length valid.
    if (length < 6 or tcbo.current_extra_caps.excaprefs[0] == null) {
        io.userError(@src(), "Untyped invocation: Truncated message.", .{});
        f.current_syscall_error.type = f.seL4_TruncatedMessage;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    // Fetch arguments.
    const newType = syscall.getSyscallArg(0, buffer);
    const userObjSize = syscall.getSyscallArg(1, buffer);
    const nodeIndex = syscall.getSyscallArg(2, buffer);
    const nodeDepth = syscall.getSyscallArg(3, buffer);
    const nodeOffset = syscall.getSyscallArg(4, buffer);
    const nodeWindow = syscall.getSyscallArg(5, buffer);
    const rootSlot = tcbo.current_extra_caps.excaprefs[0].?;

    // Is the requested object type valid?
    if (sel4.seL4_ObjectTypeCount <= newType) {
        io.userError(@src(), "Untyped Retype: Invalid object type.", .{});
        f.current_syscall_error.type = f.seL4_InvalidArgument;
        f.current_syscall_error.invalidArgumentNumber = 0;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    const objectSize = objecttype.getObjectSize(newType, userObjSize);

    // Exclude impossibly large object sizes. getObjectSize can overflow if
    // userObjSize is close to 2^wordBits, which is nonsensical in any case,
    // so we check that this did not happen. userObjSize will always need to
    // be less than wordBits.
    if (t.seL4_WordBits <= userObjSize or sel4.seL4_MaxUntypedBits < objectSize) {
        io.userError(@src(), "Untyped Retype: Invalid object size.", .{});
        f.current_syscall_error.type = f.seL4_RangeError;
        f.current_syscall_error.rangeErrorMin = 0;
        f.current_syscall_error.rangeErrorMax = sel4.seL4_MaxUntypedBits;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    // If the target object is a CNode, is it at least size 1?
    if (newType == sel4.seL4_CapTableObject and userObjSize == 0) {
        io.userError(@src(), "Untyped Retype: Requested CapTable size too small.", .{});
        f.current_syscall_error.type = f.seL4_InvalidArgument;
        f.current_syscall_error.invalidArgumentNumber = 1;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    // If the target object is a Untyped, is it at least size 4?
    if (newType == sel4.seL4_UntypedObject and userObjSize < sel4.seL4_MinUntypedBits) {
        io.userError(@src(), "Untyped Retype: Requested UntypedItem size too small.", .{});
        f.current_syscall_error.type = f.seL4_InvalidArgument;
        f.current_syscall_error.invalidArgumentNumber = 1;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    // Lookup the destination CNode (where our caps will be placed in).
    var nodeCap: cap_t = undefined;
    if (nodeDepth == 0) {
        nodeCap = rootSlot.cap;
    } else {
        const rootCap = rootSlot.cap;
        const lu_ret = cspace.lookupTargetSlot(rootCap, nodeIndex, nodeDepth);
        if (lu_ret.status != .EXCEPTION_NONE) {
            io.userError(@src(), "Untyped Retype: Invalid destination address.", .{});
            return lu_ret.status;
        }
        nodeCap = lu_ret.slot.?.cap;
    }

    // Is the destination actually a CNode?
    if (nodeCap.get_capType() != .cnode_cap) {
        io.userError(@src(), "Untyped Retype: Destination cap invalid or read-only.", .{});
        f.current_syscall_error.type = f.seL4_FailedLookup;
        f.current_syscall_error.failedLookupWasSource = false;
        f.current_lookup_fault = s.lookup_fault_t.missing_capability_new(nodeDepth);
        return .EXCEPTION_SYSCALL_ERROR;
    }

    // Is the region where the user wants to put the caps valid?
    const nodeSize = t.BIT(nodeCap.cnode_cap_get_capCNodeRadix());
    if (nodeSize - 1 < nodeOffset) {
        io.userError(@src(), "Untyped Retype: Destination node offset #{d} too large.", .{cInt(nodeOffset)});
        f.current_syscall_error.type = f.seL4_RangeError;
        f.current_syscall_error.rangeErrorMin = 0;
        f.current_syscall_error.rangeErrorMax = nodeSize - 1;
        return .EXCEPTION_SYSCALL_ERROR;
    }
    if (nodeWindow < 1 or config.retype_fan_out_limit < nodeWindow) {
        io.userError(@src(), "Untyped Retype: Number of requested objects ({d}) too small or large.", .{cInt(nodeWindow)});
        f.current_syscall_error.type = f.seL4_RangeError;
        f.current_syscall_error.rangeErrorMin = 1;
        f.current_syscall_error.rangeErrorMax = config.retype_fan_out_limit;
        return .EXCEPTION_SYSCALL_ERROR;
    }
    if (nodeSize - nodeOffset < nodeWindow) {
        io.userError(@src(), "Untyped Retype: Requested destination window overruns size of node.", .{});
        f.current_syscall_error.type = f.seL4_RangeError;
        f.current_syscall_error.rangeErrorMin = 1;
        f.current_syscall_error.rangeErrorMax = nodeSize - nodeOffset;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    // Ensure that the destination slots are all empty.
    const destCNode: [*]cte_t = @ptrFromInt(nodeCap.cnode_cap_get_capCNodePtr());
    var i: t.word_t = nodeOffset;
    while (i < nodeOffset + nodeWindow) : (i += 1) {
        const status = cnode.ensureEmptySlot(&destCNode[i]);
        if (status != .EXCEPTION_NONE) {
            io.userError(@src(), "Untyped Retype: Slot #{d} in destination window non-empty.", .{cInt(i)});
            return status;
        }
    }

    // Determine where in the Untyped region we should start allocating new
    // objects.
    //
    // If we have no children, we can start allocating from the beginning of
    // our untyped, regardless of what the "free" value in the cap states.
    // (This may happen if all of the objects beneath us got deleted).
    //
    // If we have children, we just keep allocating from the "free" value
    // recorded in the cap.
    var freeIndex: t.word_t = undefined;
    var reset: bool = undefined;
    const status = cnode.ensureNoChildren(slot);
    if (status != .EXCEPTION_NONE) {
        freeIndex = cap.untyped_cap_get_capFreeIndex();
        reset = false;
    } else {
        freeIndex = 0;
        reset = true;
    }
    const freeRef = GET_FREE_REF(cap.untyped_cap_get_capPtr(), freeIndex);

    // Determine the maximum number of objects we can create, and return an
    // error if we don't have enough space.
    //
    // We don't need to worry about alignment in this case, because if
    // anything fits, it will also fit aligned up (by packing it on the right
    // hand side of the untyped).
    const untypedFreeBytes = t.BIT(cap.untyped_cap_get_capBlockSize()) -% FREE_INDEX_TO_OFFSET(freeIndex);

    if ((untypedFreeBytes >> @intCast(objectSize)) < nodeWindow) {
        io.userError(@src(), "Untyped Retype: Insufficient memory ({d} * {d} bytes needed, {d} bytes available).", .{
            nodeWindow,
            if (t.seL4_WordBits <= objectSize) std.math.maxInt(t.word_t) else t.BIT(objectSize),
            untypedFreeBytes,
        });
        f.current_syscall_error.type = f.seL4_NotEnoughMemory;
        f.current_syscall_error.memoryLeft = untypedFreeBytes;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    const deviceMemory = cap.untyped_cap_get_capIsDevice() != 0;
    if ((deviceMemory and !mode_ot.Arch_isFrameType(newType)) and newType != sel4.seL4_UntypedObject) {
        io.userError(@src(), "Untyped Retype: Creating kernel objects with device untyped", .{});
        f.current_syscall_error.type = f.seL4_InvalidArgument;
        f.current_syscall_error.invalidArgumentNumber = 1;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    // Align up the free region so that it is aligned to the target object's
    // size.
    const alignedFreeRef = alignUp(freeRef, objectSize);

    // Perform the retype.
    thread.setThreadState(ks.NODE_STATE().ksCurThread, st.ThreadState_Restart);
    return invokeUntyped_Retype(slot, reset, @ptrFromInt(alignedFreeRef), newType, userObjSize, destCNode, nodeOffset, nodeWindow, deviceMemory);
}

fn resetUntypedCap(srcSlot: *cte_t) f.exception_t {
    const prev_cap = srcSlot.cap;
    const block_size = prev_cap.untyped_cap_get_capBlockSize();
    const regionBase = prev_cap.untyped_cap_get_capPtr();
    const chunk = config.reset_chunk_bits;
    var offset = FREE_INDEX_TO_OFFSET(prev_cap.untyped_cap_get_capFreeIndex());
    const deviceMemory = prev_cap.untyped_cap_get_capIsDevice() != 0;

    if (offset == 0) {
        return .EXCEPTION_NONE;
    }

    if (deviceMemory or block_size < chunk) {
        if (!deviceMemory) {
            kboot.clearMemory(regionBase, block_size);
        }
        srcSlot.cap = prev_cap.untyped_cap_set_capFreeIndex(0);
    } else {
        // Clear chunk by chunk from the top of the used region down; the loop
        // ends when offset wraps below zero.
        offset = t.ROUND_DOWN(offset - 1, chunk);
        while (offset != 0 -% t.BIT(chunk)) : (offset -%= t.BIT(chunk)) {
            kboot.clearMemory(GET_OFFSET_FREE_PTR(regionBase, offset), chunk);
            srcSlot.cap = prev_cap.untyped_cap_set_capFreeIndex(OFFSET_TO_FREE_INDEX(offset));
            const status = preemption.preemptionPoint();
            if (status != .EXCEPTION_NONE) {
                return status;
            }
        }
    }
    arch_ot.Arch_postResetUntyped(deviceMemory, block_size);
    return .EXCEPTION_NONE;
}

pub fn invokeUntyped_Retype(
    srcSlot: *cte_t,
    reset: bool,
    retypeBase: *anyopaque,
    newType: t.word_t,
    userSize: t.word_t,
    destCNode: [*]cte_t,
    destOffset: t.word_t,
    destLength: t.word_t,
    deviceMemory: bool,
) f.exception_t {
    const regionBase = srcSlot.cap.untyped_cap_get_capPtr();

    if (reset) {
        const status = resetUntypedCap(srcSlot);
        if (status != .EXCEPTION_NONE) {
            return status;
        }
    }

    // Update the amount of free space left in this untyped cap.
    //
    // Note that userSize is not necessarily the true size of the object in
    // memory. In the case where newType is seL4_CapTableObject, the size is
    // transformed by getObjectSize.
    const totalObjectSize = destLength << @intCast(objecttype.getObjectSize(newType, userSize));
    const freeRef = @intFromPtr(retypeBase) +% totalObjectSize;
    srcSlot.cap = srcSlot.cap.untyped_cap_set_capFreeIndex(GET_FREE_INDEX(regionBase, freeRef));

    // Create new objects and caps.
    objecttype.createNewObjects(newType, srcSlot, destCNode, destOffset, destLength, retypeBase, userSize, deviceMemory);

    return .EXCEPTION_NONE;
}

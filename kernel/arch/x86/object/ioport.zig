// SPDX-License-Identifier: GPL-2.0-only
//
// I/O port caps. Ported from seL4 src/arch/x86/object/ioport.c and
// include/arch/x86/arch/object/ioport.h:
//   Copyright 2014, General Dynamics C4 Systems

const std = @import("std");
const api = @import("api");
const shared = @import("shared_types");
const t = @import("../../../types.zig");
const io = @import("../../../machine/io.zig");
const st = @import("../../../object/structures.zig");
const f = @import("../../../api/failures.zig");
const ks = @import("../../../model/statedata.zig");
const thread = @import("../../../kernel/thread.zig");
const cspace = @import("../../../kernel/cspace.zig");
const cnode = @import("../../../object/cnode.zig");
const tcbo = @import("../../../object/tcb.zig");
const syscall = @import("../../../api/syscall.zig");
const m = @import("../machine.zig");
const sd = @import("../model/statedata.zig");
const vspace = @import("../kernel/vspace.zig");

const cap_t = st.cap_t;
const cte_t = st.cte_t;
const exception_t = f.exception_t;
const invocation_label_t = api.invocation_label_t;

pub const NUM_IO_PORTS = t.BIT(16);

const CONFIG_WORD_SIZE = 64;

inline fn apply_pattern(w: *t.word_t, pattern: t.word_t, set: bool) void {
    if (set) {
        w.* |= pattern;
    } else {
        w.* &= ~pattern;
    }
}

/// Bits [start, end) set. Callers keep 0 <= start < end <= 64, so both
/// shifts stay below 64.
inline fn make_pattern(start: u32, end: u32) t.word_t {
    // number of bits we want to have set
    const num_bits = end - start;
    // shift down to cut off the bits we don't want, then shift up to put the
    // bits into position
    return (~@as(t.word_t, 0)) >> @intCast(CONFIG_WORD_SIZE - num_bits) << @intCast(start);
}

fn ensurePortOperationAllowed(cap: cap_t, start_port: u32, size: u32) exception_t {
    const first_allowed: u32 = @intCast(cap.io_port_cap_get_capIOPortFirstPort());
    const last_allowed: u32 = @intCast(cap.io_port_cap_get_capIOPortLastPort());
    const end_port = start_port + size - 1;
    std.debug.assert(first_allowed <= last_allowed);
    std.debug.assert(start_port <= end_port);

    if (start_port < first_allowed or last_allowed < end_port) {
        io.userError(@src(), "IOPort: Ports {d}--{d} fall outside permitted range {d}--{d}.", .{
            start_port, end_port, first_allowed, last_allowed,
        });
        f.current_syscall_error.type = f.seL4_IllegalOperation;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    return .EXCEPTION_NONE;
}

pub fn freeIOPortRange(first_port: u16, last_port: u16) void {
    setIOPortMask(&sd.x86KSAllocatedIOPorts, first_port, last_port, false);
}

fn isIOPortRangeFree(first_port: u16, last_port: u16) bool {
    var low_word: usize = first_port >> ks.wordRadix;
    const high_word: usize = last_port >> ks.wordRadix;
    const low_index: u32 = @intCast(first_port & t.MASK(ks.wordRadix));
    const high_index: u32 = @intCast(last_port & t.MASK(ks.wordRadix));
    const ports = &sd.x86KSAllocatedIOPorts;

    // check if we are operating on a partial word
    if (low_word == high_word) {
        if ((ports[low_word] & make_pattern(low_index, high_index + 1)) != 0) {
            return false;
        }
        return true;
    }
    // check the starting word
    if ((ports[low_word] & make_pattern(low_index, CONFIG_WORD_SIZE)) != 0) {
        return false;
    }
    low_word += 1;
    // check the rest of the whole words
    while (low_word < high_word) {
        if (ports[low_word] != 0) {
            return false;
        }
        low_word += 1;
    }
    // check any trailing bits
    if ((ports[low_word] & make_pattern(0, high_index + 1)) != 0) {
        return false;
    }
    return true;
}

fn invokeX86PortControl(first_port: u16, last_port: u16, ioportSlot: *cte_t, controlSlot: *cte_t) exception_t {
    setIOPortMask(&sd.x86KSAllocatedIOPorts, first_port, last_port, true);
    cnode.cteInsert(cap_t.io_port_cap_new(first_port, last_port), controlSlot, ioportSlot);
    return .EXCEPTION_NONE;
}

pub fn decodeX86PortControlInvocation(invLabel: t.word_t, length: t.word_t, cptr: t.word_t, slot: *cte_t, cap: cap_t, buffer: ?[*]t.word_t) exception_t {
    _ = cptr;
    _ = cap;

    if (@as(invocation_label_t, @fromBackingInt(@intCast(invLabel))) != .X86IOPortControlIssue) {
        io.userError(@src(), "IOPortControl: Unknown operation.", .{});
        f.current_syscall_error.type = f.seL4_IllegalOperation;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    if (length < 4 or tcbo.current_extra_caps.excaprefs[0] == null) {
        io.userError(@src(), "IOPortControl: Truncated message.", .{});
        f.current_syscall_error.type = f.seL4_TruncatedMessage;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    const first_port: u16 = @truncate(syscall.getSyscallArg(0, buffer) & 0xffff);
    const last_port: u16 = @truncate(syscall.getSyscallArg(1, buffer) & 0xffff);
    const index = syscall.getSyscallArg(2, buffer);
    const depth = syscall.getSyscallArg(3, buffer);

    const cnodeCap = tcbo.current_extra_caps.excaprefs[0].?.cap;

    if (last_port < first_port) {
        io.userError(@src(), "IOPortControl: Last port must be > first port.", .{});
        f.current_syscall_error.type = f.seL4_InvalidArgument;
        f.current_syscall_error.invalidArgumentNumber = 1;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    if (!isIOPortRangeFree(first_port, last_port)) {
        io.userError(@src(), "IOPortControl: Some ports in range already in use.", .{});
        f.current_syscall_error.type = f.seL4_RevokeFirst;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    const lu_ret = cspace.lookupTargetSlot(cnodeCap, index, depth);
    if (lu_ret.status != .EXCEPTION_NONE) {
        io.userError(@src(), "Target slot for new IO Port cap invalid: cap {d}.", .{tcbo.getExtraCPtr(buffer, 0)});
        return lu_ret.status;
    }
    const destSlot = lu_ret.slot.?;

    const status = cnode.ensureEmptySlot(destSlot);
    if (status != .EXCEPTION_NONE) {
        io.userError(@src(), "Target slot for new IO Port cap not empty: cap {d}.", .{tcbo.getExtraCPtr(buffer, 0)});
        return status;
    }

    thread.setThreadState(ks.NODE_STATE().ksCurThread, st.ThreadState_Restart);
    return invokeX86PortControl(first_port, last_port, destSlot, slot);
}

fn invokeX86PortIn(invLabel: invocation_label_t, port: u16, call: bool) exception_t {
    var res: u32 = 0;
    const thr = ks.NODE_STATE().ksCurThread;

    switch (invLabel) {
        .X86IOPortIn8 => res = m.in8(port),
        .X86IOPortIn16 => res = m.in16(port),
        .X86IOPortIn32 => res = m.in32(port),
        else => {},
    }

    if (call) {
        const ipcBuffer = vspace.lookupIPCBuffer(true, thr);
        sd.setRegister(thr, sd.badgeRegister, 0);
        const length: t.word_t = tcbo.setMR(thr, ipcBuffer, 0, res);
        sd.setRegister(thr, sd.msgInfoRegister, shared.seL4_MessageInfo_t.new(0, 0, 0, length).words[0]);
    }
    thread.setThreadState(ks.NODE_STATE().ksCurThread, st.ThreadState_Running);
    return .EXCEPTION_NONE;
}

fn invokeX86PortOut(invLabel: invocation_label_t, port: u16, data: u32) exception_t {
    switch (invLabel) {
        .X86IOPortOut8 => m.out8(port, @truncate(data)),
        .X86IOPortOut16 => m.out16(port, @truncate(data)),
        .X86IOPortOut32 => m.out32(port, data),
        else => {},
    }
    return .EXCEPTION_NONE;
}

pub fn decodeX86PortInvocation(invLabel: t.word_t, length: t.word_t, cptr: t.word_t, slot: *cte_t, cap: cap_t, call: bool, buffer: ?[*]t.word_t) exception_t {
    _ = cptr;
    _ = slot;
    var ret: exception_t = .EXCEPTION_NONE;
    const label: invocation_label_t = @fromBackingInt(@intCast(invLabel));

    if (label == .X86IOPortIn8 or label == .X86IOPortIn16 or label == .X86IOPortIn32) {
        if (length < 1) {
            io.userError(@src(), "IOPort: Truncated message.", .{});
            f.current_syscall_error.type = f.seL4_TruncatedMessage;
            return .EXCEPTION_SYSCALL_ERROR;
        }
        // Get the port the user is trying to read from.
        const port: u16 = @truncate(syscall.getSyscallArg(0, buffer) & 0xffff);
        switch (label) {
            .X86IOPortIn8 => ret = ensurePortOperationAllowed(cap, port, 1),
            .X86IOPortIn16 => ret = ensurePortOperationAllowed(cap, port, 2),
            .X86IOPortIn32 => ret = ensurePortOperationAllowed(cap, port, 4),
            else => {},
        }
        if (ret != .EXCEPTION_NONE) return ret;
        thread.setThreadState(ks.NODE_STATE().ksCurThread, st.ThreadState_Restart);
        return invokeX86PortIn(label, port, call);
    } else if (label == .X86IOPortOut8 or label == .X86IOPortOut16 or label == .X86IOPortOut32) {
        // Ensure the incoming message is long enough for the write.
        if (length < 2) {
            io.userError(@src(), "IOPort Out: Truncated message.", .{});
            f.current_syscall_error.type = f.seL4_TruncatedMessage;
            return .EXCEPTION_SYSCALL_ERROR;
        }
        // Get the port the user is trying to write to.
        const port: u16 = @truncate(syscall.getSyscallArg(0, buffer) & 0xffff);
        const raw_data = syscall.getSyscallArg(1, buffer);
        // Only the bits of the actual port size reach invokeX86PortOut.
        var data: u32 = 0;

        switch (label) {
            .X86IOPortOut8 => {
                ret = ensurePortOperationAllowed(cap, port, 1);
                data = @truncate(raw_data & 0xff);
            },
            .X86IOPortOut16 => {
                ret = ensurePortOperationAllowed(cap, port, 2);
                data = @truncate(raw_data & 0xffff);
            },
            .X86IOPortOut32 => {
                ret = ensurePortOperationAllowed(cap, port, 4);
                data = @truncate(raw_data & 0xffffffff);
            },
            else => {},
        }
        if (ret != .EXCEPTION_NONE) return ret;
        thread.setThreadState(ks.NODE_STATE().ksCurThread, st.ThreadState_Restart);
        return invokeX86PortOut(label, port, data);
    } else {
        io.userError(@src(), "IOPort: Unknown operation.", .{});
        f.current_syscall_error.type = f.seL4_IllegalOperation;
        return .EXCEPTION_SYSCALL_ERROR;
    }
}

/// Set or clear the bits for ports [low, high] in a 65536-bit bitmap.
pub fn setIOPortMask(ioport_bitmap: []t.word_t, low: u16, high: u16, set: bool) void {
    const bitmap = ioport_bitmap;

    var low_word: usize = low >> ks.wordRadix;
    const high_word: usize = high >> ks.wordRadix;
    const low_index: u32 = @intCast(low & t.MASK(ks.wordRadix));
    const high_index: u32 = @intCast(high & t.MASK(ks.wordRadix));

    // see if we are just manipulating bits inside a single word. handling this
    // specially makes reasoning easier
    if (low_word == high_word) {
        apply_pattern(&bitmap[low_word], make_pattern(low_index, high_index + 1), set);
    } else {
        // operate on the potentially partial first word
        apply_pattern(&bitmap[low_word], make_pattern(low_index, CONFIG_WORD_SIZE), set);
        low_word += 1;
        // iterate over the whole words
        while (low_word < high_word) {
            apply_pattern(&bitmap[low_word], ~@as(t.word_t, 0), set);
            low_word += 1;
        }
        // apply to any remaining bits
        apply_pattern(&bitmap[low_word], make_pattern(0, high_index + 1), set);
    }
}

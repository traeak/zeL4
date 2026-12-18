// SPDX-License-Identifier: GPL-2.0-only
//
// Ported from seL4 src/object/domain.c (the domain schedule state and the
// include/object/domain.h inlines are in kernel/model/statedata.zig):
//   Copyright 2014, General Dynamics C4 Systems
//   Copyright 2025, Indan Zupancic

const std = @import("std");
const config = @import("config");
const api = @import("api");
const t = @import("../types.zig");
const f = @import("../api/failures.zig");
const io = @import("../machine/io.zig");
const st = @import("structures.zig");
const ks = @import("../model/statedata.zig");
const thread = @import("../kernel/thread.zig");
const syscall = @import("../api/syscall.zig");
const tcbo = @import("tcb.zig");

comptime {
    if (config.kernel_mcs) @compileError("MCS domain schedules (timer ticks) are not ported");
}

/// enum domainConstants (include/api/types.h)
const domScheduleLength: t.word_t = config.num_domain_schedules;
/// TIME_ARG_SIZE (include/api/syscall.h): ticks_t is one word on x86_64.
const TIME_ARG_SIZE = @sizeOf(u64) / @sizeOf(t.word_t);

/// mode_parseTimeArg (include/64/mode/api/ipc_buffer.h)
inline fn mode_parseTimeArg(i: t.word_t, buffer: ?[*]t.word_t) u64 {
    return syscall.getSyscallArg(i, buffer);
}

fn invokeDomainSetSet(tcb: *st.tcb_t, domain: st.dom_t) void {
    thread.prepareSetDomain(tcb, domain);
    thread.setDomain(tcb, domain);
}

fn decodeDomainSetSetInvocation(length: t.word_t, buffer: ?[*]t.word_t) f.exception_t {
    var domain: st.dom_t = undefined;

    if (length == 0) {
        io.userError(@src(), "Domain Configure: Truncated message.", .{});
        f.current_syscall_error.type = f.seL4_TruncatedMessage;
        return .EXCEPTION_SYSCALL_ERROR;
    } else {
        domain = syscall.getSyscallArg(0, buffer);
        if (ks.numDomains <= domain) {
            io.userError(@src(), "Domain Configure: invalid domain ({d} >= {d}).", .{ domain, ks.numDomains });
            f.current_syscall_error.type = f.seL4_InvalidArgument;
            f.current_syscall_error.invalidArgumentNumber = 0;
            return .EXCEPTION_SYSCALL_ERROR;
        }
    }

    if (tcbo.current_extra_caps.excaprefs[0] == null) {
        io.userError(@src(), "Domain Configure: Truncated message.", .{});
        f.current_syscall_error.type = f.seL4_TruncatedMessage;
        return .EXCEPTION_SYSCALL_ERROR;
    }

    const tcap = tcbo.current_extra_caps.excaprefs[0].?.cap;
    if (tcap.get_capType() != .thread_cap) {
        io.userError(@src(), "Domain Configure: thread cap required.", .{});
        f.current_syscall_error.type = f.seL4_InvalidArgument;
        f.current_syscall_error.invalidArgumentNumber = 1;
        return .EXCEPTION_SYSCALL_ERROR;
    }
    thread.setThreadState(ks.NODE_STATE().ksCurThread, st.ThreadState_Restart);
    invokeDomainSetSet(st.TCB_PTR(tcap.thread_cap_get_capTCBPtr()), domain);
    return .EXCEPTION_NONE;
}

fn invokeDomainScheduleConfigure(index: t.word_t, domain: st.dom_t, duration: u64) void {
    ks.ksDomSchedule[index] = ks.dschedule_make(domain, duration);
}

fn decodeDomainScheduleConfigure(length: t.word_t, buffer: ?[*]t.word_t) f.exception_t {
    if (length < 2 + TIME_ARG_SIZE) {
        io.userError(@src(), "Domain Schedule Configure: Truncated message.", .{});
        f.current_syscall_error.type = f.seL4_TruncatedMessage;
        return .EXCEPTION_SYSCALL_ERROR;
    }
    const index = syscall.getSyscallArg(0, buffer);
    const domain: st.dom_t = syscall.getSyscallArg(1, buffer);
    const duration = mode_parseTimeArg(2, buffer);

    // Last entry must stay an end marker, hence the -1:
    if (domScheduleLength - 1 <= index) {
        io.userError(@src(), "Domain Schedule Configure: Invalid index.", .{});
        f.current_syscall_error.type = f.seL4_RangeError;
        f.current_syscall_error.rangeErrorMin = 0;
        f.current_syscall_error.rangeErrorMax = domScheduleLength - 2;
        return .EXCEPTION_SYSCALL_ERROR;
    }
    if (ks.numDomains <= domain) {
        io.userError(@src(), "Domain Schedule Configure: Invalid domain.", .{});
        f.current_syscall_error.type = f.seL4_RangeError;
        f.current_syscall_error.rangeErrorMin = 0;
        f.current_syscall_error.rangeErrorMax = ks.numDomains - 1;
        return .EXCEPTION_SYSCALL_ERROR;
    }
    if (ks.DSCHED_MAX_DURATION < duration) {
        io.userError(@src(), "Domain Schedule Configure: Duration must fit in 56 bits.", .{});
        f.current_syscall_error.invalidArgumentNumber = 2;
        f.current_syscall_error.type = f.seL4_InvalidArgument;
        return .EXCEPTION_SYSCALL_ERROR;
    }
    if (duration == 0 and domain != 0) {
        io.userError(@src(), "Domain Schedule Configure: Both domain and duration must be zero for end markers.", .{});
        f.current_syscall_error.invalidArgumentNumber = 1;
        f.current_syscall_error.type = f.seL4_InvalidArgument;
        return .EXCEPTION_SYSCALL_ERROR;
    }
    if (index == ks.ksDomScheduleStart and duration == 0) {
        io.userError(@src(), "Domain Schedule Configure: Starting schedule's duration must not be zero.", .{});
        f.current_syscall_error.invalidArgumentNumber = 2;
        f.current_syscall_error.type = f.seL4_InvalidArgument;
        return .EXCEPTION_SYSCALL_ERROR;
    }
    thread.setThreadState(ks.NODE_STATE().ksCurThread, st.ThreadState_Restart);
    invokeDomainScheduleConfigure(index, domain, duration);
    return .EXCEPTION_NONE;
}

fn invokeDomainScheduleSetStart(index: t.word_t) void {
    ks.ksDomScheduleStart = index;
    // End the current domain schedule and force an immediate switch to the
    // new starting index:
    ks.ksDomainTime = 0;
    ks.ksDomScheduleIdx = domScheduleLength - 2;
    thread.rescheduleRequired();
}

fn decodeDomainScheduleSetStart(length: t.word_t, buffer: ?[*]t.word_t) f.exception_t {
    if (length < 1) {
        io.userError(@src(), "Domain Schedule Configure: Truncated message.", .{});
        f.current_syscall_error.type = f.seL4_TruncatedMessage;
        return .EXCEPTION_SYSCALL_ERROR;
    }
    const index = syscall.getSyscallArg(0, buffer);

    if (domScheduleLength <= index) {
        io.userError(@src(), "Domain Schedule Set Start: Invalid index.", .{});
        f.current_syscall_error.type = f.seL4_RangeError;
        f.current_syscall_error.rangeErrorMin = 0;
        f.current_syscall_error.rangeErrorMax = domScheduleLength - 1;
        return .EXCEPTION_SYSCALL_ERROR;
    }
    if (ks.dschedule_is_end_marker(index)) {
        io.userError(@src(), "Domain Schedule Set Start: Starting schedule must not be an end marker.", .{});
        f.current_syscall_error.invalidArgumentNumber = 0;
        f.current_syscall_error.type = f.seL4_InvalidArgument;
        return .EXCEPTION_SYSCALL_ERROR;
    }
    thread.setThreadState(ks.NODE_STATE().ksCurThread, st.ThreadState_Restart);
    invokeDomainScheduleSetStart(index);
    return .EXCEPTION_NONE;
}

pub fn decodeDomainInvocation(invLabel: t.word_t, length: t.word_t, buffer: ?[*]t.word_t) f.exception_t {
    return switch (invLabel) {
        @backingInt(api.invocation_label_t.DomainSetSet) => decodeDomainSetSetInvocation(length, buffer),
        @backingInt(api.invocation_label_t.DomainScheduleConfigure) => decodeDomainScheduleConfigure(length, buffer),
        @backingInt(api.invocation_label_t.DomainScheduleSetStart) => decodeDomainScheduleSetStart(length, buffer),
        else => blk: {
            f.current_syscall_error.type = f.seL4_IllegalOperation;
            break :blk .EXCEPTION_SYSCALL_ERROR;
        },
    };
}

// SPDX-License-Identifier: GPL-2.0-only
//
// Kernel exceptions and the per-entry error state. Ported from seL4
// include/api/failures.h and src/api/faults.c (the globals):
//   Copyright 2014, General Dynamics C4 Systems

const s = @import("structures");
const t = @import("../types.zig");

pub const exception_t = enum(t.word_t) {
    EXCEPTION_NONE = 0,
    EXCEPTION_FAULT = 1,
    EXCEPTION_LOOKUP_FAULT = 2,
    EXCEPTION_SYSCALL_ERROR = 3,
    EXCEPTION_PREEMPTED = 4,
};

pub const syscall_error_t = struct {
    invalidArgumentNumber: t.word_t = 0,
    invalidCapNumber: t.word_t = 0,
    rangeErrorMin: t.word_t = 0,
    rangeErrorMax: t.word_t = 0,
    memoryLeft: t.word_t = 0,
    failedLookupWasSource: bool = false,
    type: t.word_t = 0,
};

/// seL4_Error values (libsel4 errors.h).
pub const seL4_NoError = 0;
pub const seL4_InvalidArgument = 1;
pub const seL4_InvalidCapability = 2;
pub const seL4_IllegalOperation = 3;
pub const seL4_RangeError = 4;
pub const seL4_AlignmentError = 5;
pub const seL4_FailedLookup = 6;
pub const seL4_TruncatedMessage = 7;
pub const seL4_DeleteFirst = 8;
pub const seL4_RevokeFirst = 9;
pub const seL4_NotEnoughMemory = 10;

pub var current_lookup_fault: s.lookup_fault_t = .{ .words = .{ 0, 0 } };
pub var current_fault: s.seL4_Fault_t = .{ .words = .{ 0, 0 } };
pub var current_syscall_error: syscall_error_t = .{};

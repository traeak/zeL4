// SPDX-License-Identifier: BSD-2-Clause
//
// `zig build test-libsel4`: libsel4/types.zig against the reference build's
// libsel4 headers (libsel4/shim/types.h, translated by translate-c).
//
// - Every pub declaration of types.zig exists in C (or is listed in
//   zig_only), and every seL4_*/SEL4_* declaration of the C headers exists
//   in types.zig (or sys.zig, for functions), or is listed in c_only with
//   its reason. So a constant missing on either side fails.
// - Constants: equal values. Capability rights: equal words.
// - Integer types: equal width and signedness. Enums: every member equal.
// - Structs: equal size, alignment and field count, and per field equal
//   offset and size.
// - required: names that must be in both, so that losing a header from the
//   shim cannot make the checks vacuous.
//
// It also runs the IPC buffer accessors of sys.zig against a local buffer
// (the system calls themselves need the kernel).

const std = @import("std");
const c = @import("libsel4_c");
const z = @import("sel4_types");
const sys = @import("sel4_sys");

/// pub declarations of types.zig with no C counterpart.
const zig_only = [_][]const u8{
    // C's int and long, for the generated stubs.
    "int",
    "long",
    // The build's SMP flag as a bool (sys.zig selects on it); C's autoconf
    // defines it only when set.
    "CONFIG_ENABLE_SMP_SUPPORT",
    // The same, for the object numbering.
    "CONFIG_IOMMU",
    // In C only with CONFIG_IOMMU; void in types.zig without it, which the
    // type comparison rejects if C has it.
    "seL4_X86_IOSpace_CapData_t",
};

/// seL4_*/SEL4_* declarations of the C headers types.zig leaves out.
const c_only = [_][]const u8{
    // The syscall enum's typedef; the numbers are in the api module
    // (seL4_Sys*, checked by test-idlgen).
    "seL4_Syscall_ID",
    // Struct and enum tags; their typedef names are checked.
    "seL4_UserContext_",
    "seL4_VCPUContext_",
    "seL4_Fault",
    "seL4_Fault_tag",
    "seL4_CNode_CapData",
    "seL4_X86_IOSpace_CapData",
    "seL4_CapRights",
    "seL4_MessageInfo",
    "seL4_IPCBuffer_",
    "seL4_MsgLimits",
    "seL4_RootCNodeCapSlots",
    "seL4_VBEInfoBlock",
    "seL4_VBEModeInfoCommon",
    "seL4_VBEInfo12Part1",
    "seL4_VBEInfo12Part2",
    "seL4_VBEInfo20",
    "seL4_VBEInfo30",
    "seL4_VBEModeInfoBlock",
    "seL4_X86_mb_mmap",
    "seL4_X86_BootInfo_mmap",
    // Zig's null.
    "seL4_Null",
    // Compiler attributes, assertions and printf formats.
    "SEL4_PACKED",
    "SEL4_DEPRECATED",
    "SEL4_DEPRECATE_MACRO",
    "SEL4_COMPILE_ASSERT",
    "SEL4_SIZE_SANITY",
    "SEL4_FORCE_LONG_ENUM",
    "SEL4_WORD_IS_UINT64",
    "SEL4_INT64_IS_LONG",
    "SEL4_PRId64",
    "SEL4_PRIi64",
    "SEL4_PRIu64",
    "SEL4_PRIx64",
    "SEL4_PRId_word",
    "SEL4_PRIi_word",
    "SEL4_PRIu_word",
    "SEL4_PRIx_word",
    "SEL4_PRI_word",
    "seL4_integer_size_assert",
    "seL4_Fail",
    "seL4_Assert",
    "seL4_CompileTimeAssert",
    "seL4_DebugAssert",
};

/// Prefixes of C functions that are bfgen bitfield accessors (methods of
/// the generated types, checked by test-bfgen), not libsel4 functions.
const bitfield_fn_prefixes = [_][]const u8{
    "seL4_Fault_",
    "seL4_MessageInfo_",
    "seL4_CapRights_",
    "seL4_CNode_CapData_",
    "seL4_X86_IOSpace_CapData_",
};

/// C declarations without the seL4_/SEL4_ prefix that types.zig covers.
const c_unprefixed = [_][]const u8{
    "TLS_GDT_ENTRY",
    "TLS_GDT_SELECTOR",
    "IPCBUF_GDT_ENTRY",
    "IPCBUF_GDT_SELECTOR",
    "IRQ_OFFSET",
    "VECTOR_MIN",
    "VECTOR_MAX",
    "MSI_MIN",
    "MSI_MAX",
    "api_object_t",
    "object_t",
};

/// Must exist on both sides.
const required = [_][]const u8{
    "CONFIG_NUM_PRIORITIES",
    "CONFIG_MAX_NUM_BOOTINFO_UNTYPED_CAPS",
    "CONFIG_RETYPE_FAN_OUT_LIMIT",
    "CONFIG_XSAVE_SIZE",
    "seL4_Word",
    "seL4_MsgMaxLength",
    "seL4_MsgMaxExtraCaps",
    "seL4_PageBits",
    "seL4_SlotBits",
    "seL4_TCBBits",
    "seL4_UserTop",
    "seL4_MaxPrio",
    "seL4_UntypedObject",
    "seL4_X64_HugePageObject",
    "seL4_ObjectTypeCount",
    "seL4_X86_IOPageTableObject",
    "seL4_AllRights",
    "seL4_CapNull",
    "seL4_CapInitThreadTCB",
    "seL4_NumInitialCaps",
    "SEL4_BOOTINFO_HEADER_X86_TSC_FREQ",
    "seL4_CapFault_IP",
    "seL4_VMFault_Length",
    "seL4_UnknownSyscall_Length",
    "seL4_UserException_Length",
    "seL4_Fault_VMFault",
    "seL4_NoError",
    "seL4_IPCBuffer",
    "seL4_BootInfo",
    "seL4_SlotRegion",
    "seL4_UntypedDesc",
    "seL4_BootInfoHeader",
    "seL4_UserContext",
    "seL4_VCPUContext",
    "seL4_X86_BootInfo_VBE",
    "seL4_X86_BootInfo_mmap_t",
    "SEL4_MAPPING_LOOKUP_LEVEL",
    "seL4_isVMFault_tag",
};

/// Structs whose layout must match.
const layouts = [_][]const u8{
    "seL4_IPCBuffer",
    "seL4_BootInfo",
    "seL4_SlotRegion",
    "seL4_UntypedDesc",
    "seL4_BootInfoHeader",
    "seL4_UserContext",
    "seL4_VCPUContext",
};

/// bfgen's tag enum is word-sized; C's enum seL4_Fault_tag is an int. Its
/// members are C's seL4_Fault_<tag>.
const fault_tag = "seL4_Fault_tag_t";

fn inList(comptime list: []const []const u8, comptime name: []const u8) bool {
    for (list) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

fn hasPrefix(comptime list: []const []const u8, comptime name: []const u8) bool {
    for (list) |p| if (std.mem.startsWith(u8, name, p)) return true;
    return false;
}

fn isSeL4Name(comptime name: []const u8) bool {
    return std.mem.startsWith(u8, name, "seL4_") or std.mem.startsWith(u8, name, "SEL4_");
}

var failures: usize = 0;

fn fail(comptime fmt: []const u8, args: anytype) void {
    std.debug.print(fmt ++ "\n", args);
    failures += 1;
}

/// An integer or enum constant as a comptime_int.
fn intValue(comptime v: anytype) ?comptime_int {
    return switch (@typeInfo(@TypeOf(v))) {
        .int, .comptime_int => v,
        .@"enum" => @backingInt(v),
        // A C flag macro is 1 when defined.
        .bool => @intFromBool(v),
        else => null,
    };
}

fn checkValue(comptime name: []const u8) void {
    const zv = @field(z, name);
    const cv = @field(c, name);
    if (comptime intValue(zv)) |zi| {
        const ci = comptime intValue(cv) orelse return fail("{s}: Zig integer, C {s}", .{ name, @typeName(@TypeOf(cv)) });
        if (zi != ci) fail("{s}: Zig {d}, C {d}", .{ name, zi, ci });
        return;
    }
    const ZT = @TypeOf(zv);
    if (@typeInfo(ZT) == .@"struct" and @hasField(ZT, "words")) {
        if (!@hasField(@TypeOf(cv), "words")) return fail("{s}: C value has no words", .{name});
        if (zv.words.len != cv.words.len) return fail("{s}: word count", .{name});
        for (zv.words, cv.words) |zw, cw| if (zw != cw) fail("{s}: Zig words {any}, C {any}", .{ name, zv.words, cv.words });
        return;
    }
    fail("{s}: no comparison for Zig {s}", .{ name, @typeName(ZT) });
}

fn checkStruct(comptime name: []const u8, comptime Z: type, comptime C: type) void {
    const zi = @typeInfo(Z).@"struct";
    const ci = @typeInfo(C).@"struct";
    if (zi.layout != .@"extern") fail("{s}: Zig struct is not extern", .{name});
    if (@sizeOf(Z) != @sizeOf(C)) fail("{s}: size Zig {d}, C {d}", .{ name, @sizeOf(Z), @sizeOf(C) });
    // translate-c drops the typedef's alignment attribute on seL4_IPCBuffer;
    // the shim has the C compiler's value.
    const c_align = if (comptime std.mem.eql(u8, name, "seL4_IPCBuffer")) c.zel4_alignof_seL4_IPCBuffer else @alignOf(C);
    if (@alignOf(Z) != c_align) fail("{s}: alignment Zig {d}, C {d}", .{ name, @alignOf(Z), c_align });
    if (zi.field_names.len != ci.field_names.len) fail("{s}: Zig {d} fields, C {d}", .{ name, zi.field_names.len, ci.field_names.len });
    inline for (zi.field_names, zi.field_types) |f, FT| {
        if (!@hasField(C, f)) {
            fail("{s}.{s}: not in C", .{ name, f });
        } else {
            if (@offsetOf(Z, f) != @offsetOf(C, f)) fail("{s}.{s}: offset Zig {d}, C {d}", .{ name, f, @offsetOf(Z, f), @offsetOf(C, f) });
            const CF = @FieldType(C, f);
            if (@sizeOf(FT) != @sizeOf(CF)) fail("{s}.{s}: size Zig {d}, C {d}", .{ name, f, @sizeOf(FT), @sizeOf(CF) });
        }
    }
}

fn checkType(comptime name: []const u8) void {
    const Z = @field(z, name);
    const C = @field(c, name);
    switch (@typeInfo(Z)) {
        .int => |zi| {
            const ci = switch (@typeInfo(C)) {
                .int => |i| i,
                else => return fail("{s}: Zig integer, C {s}", .{ name, @typeName(C) }),
            };
            if (zi.bits != ci.bits or zi.signedness != ci.signedness) fail("{s}: Zig {s}, C {s}", .{ name, @typeName(Z), @typeName(C) });
        },
        .@"enum" => |ei| {
            const is_fault = comptime std.mem.eql(u8, name, fault_tag);
            if (!is_fault and @sizeOf(Z) != @sizeOf(C)) fail("{s}: size Zig {d}, C {d}", .{ name, @sizeOf(Z), @sizeOf(C) });
            inline for (ei.field_names, ei.field_values) |f, v| {
                const cname = if (is_fault) "seL4_Fault_" ++ f else f;
                if (!@hasDecl(c, cname)) {
                    fail("{s}.{s}: no C {s}", .{ name, f, cname });
                } else if (v != @field(c, cname)) {
                    fail("{s}.{s}: Zig {d}, C {d}", .{ name, f, v, @field(c, cname) });
                }
            }
        },
        .@"struct" => if (@typeInfo(C) == .@"struct") checkStruct(name, Z, C) else fail("{s}: Zig struct, C {s}", .{ name, @typeName(C) }),
        .@"opaque" => if (@typeInfo(C) != .@"opaque") fail("{s}: Zig opaque, C {s}", .{ name, @typeName(C) }),
        else => fail("{s}: no comparison for Zig type {s}", .{ name, @typeName(Z) }),
    }
}

test "types.zig against the C headers" {
    @setEvalBranchQuota(10_000_000);
    failures = 0;
    var constants: usize = 0;
    var type_count: usize = 0;

    // Zig to C.
    inline for (comptime std.meta.declarations(z)) |name| {
        if (comptime !@hasDecl(c, name)) {
            if (comptime !inList(&zig_only, name)) fail("{s}: in types.zig, not in C", .{name});
        } else {
            const T = @TypeOf(@field(z, name));
            if (T == type) {
                checkType(name);
                type_count += 1;
            } else if (@typeInfo(T) != .@"fn") {
                checkValue(name);
                constants += 1;
            }
        }
    }

    // C to Zig.
    var c_names: usize = 0;
    inline for (comptime std.meta.declarations(c)) |name| {
        if (comptime (isSeL4Name(name) or inList(&c_unprefixed, name)) and
            !inList(&c_only, name) and !std.mem.startsWith(u8, name, "seL4_Sys"))
        {
            c_names += 1;
            if (comptime !@hasDecl(z, name)) {
                const is_fn = comptime @typeInfo(@TypeOf(@field(c, name))) == .@"fn";
                if (!is_fn) {
                    fail("{s}: in C, not in types.zig", .{name});
                } else if (comptime !hasPrefix(&bitfield_fn_prefixes, name) and !@hasDecl(sys, name)) {
                    fail("{s}: C function in neither types.zig nor sys.zig", .{name});
                }
            }
        }
    }

    inline for (required) |name| {
        if (!@hasDecl(z, name)) fail("{s}: required, not in types.zig", .{name});
        if (!@hasDecl(c, name)) fail("{s}: required, not in C", .{name});
    }
    inline for (layouts) |name| {
        if (@typeInfo(@field(z, name)) != .@"struct") fail("{s}: not a struct", .{name});
    }

    if (failures != 0) {
        std.debug.print("libsel4: {d} constants and {d} types compared, {d} C names covered\n", .{ constants, type_count, c_names });
    }
    try std.testing.expectEqual(@as(usize, 0), failures);
}

test "IPC buffer accessors" {
    var buf: z.seL4_IPCBuffer = std.mem.zeroes(z.seL4_IPCBuffer);
    sys.seL4_SetIPCBuffer(&buf);
    try std.testing.expectEqual(&buf, sys.seL4_GetIPCBuffer());

    sys.seL4_SetMR(0, 11);
    sys.seL4_SetMR(z.seL4_MsgMaxLength - 1, 22);
    try std.testing.expectEqual(@as(z.seL4_Word, 11), buf.msg[0]);
    try std.testing.expectEqual(@as(z.seL4_Word, 22), sys.seL4_GetMR(z.seL4_MsgMaxLength - 1));

    sys.seL4_SetUserData(33);
    try std.testing.expectEqual(@as(z.seL4_Word, 33), buf.userData);
    try std.testing.expectEqual(@as(z.seL4_Word, 33), sys.seL4_GetUserData());

    sys.seL4_SetCap(2, 44);
    try std.testing.expectEqual(@as(z.seL4_Word, 44), buf.caps_or_badges[2]);
    try std.testing.expectEqual(@as(z.seL4_CPtr, 44), sys.seL4_GetCap(2));
    try std.testing.expectEqual(@as(z.seL4_Word, 44), sys.seL4_GetBadge(2));

    sys.seL4_SetCapReceivePath(5, 6, 7);
    var cnode: z.seL4_CPtr = 0;
    var depth: z.seL4_Word = 0;
    sys.seL4_GetCapReceivePath(&cnode, null, &depth);
    try std.testing.expectEqual(@as(z.seL4_CPtr, 5), cnode);
    try std.testing.expectEqual(@as(z.seL4_Word, 7), depth);
    try std.testing.expectEqual(@as(z.seL4_Word, 6), buf.receiveIndex);

    // A VM fault message as the kernel delivers it.
    sys.seL4_SetMR(z.seL4_VMFault_IP, 0x401000);
    sys.seL4_SetMR(z.seL4_VMFault_Addr, 0xdead000);
    sys.seL4_SetMR(z.seL4_VMFault_PrefetchFault, 1);
    sys.seL4_SetMR(z.seL4_VMFault_FSR, 0x14);
    const tag = z.seL4_MessageInfo_new(z.seL4_Fault_VMFault, 0, 0, z.seL4_VMFault_Length);
    try std.testing.expect(z.seL4_isVMFault_tag(tag));
    try std.testing.expect(!z.seL4_isCapFault_tag(tag));
    const f = sys.seL4_getFault(tag);
    try std.testing.expectEqual(z.seL4_Fault_tag_t.VMFault, f.get_seL4_FaultType());
    try std.testing.expectEqual(@as(u64, 0x401000), f.VMFault_get_IP());
    try std.testing.expectEqual(@as(u64, 0xdead000), f.VMFault_get_Addr());
    try std.testing.expectEqual(@as(u64, 1), f.VMFault_get_PrefetchFault());
    try std.testing.expectEqual(@as(u64, 0x14), f.VMFault_get_FSR());

    const nf = sys.seL4_getFault(z.seL4_MessageInfo_new(0, 0, 0, 0));
    try std.testing.expectEqual(z.seL4_Fault_tag_t.NullFault, nf.get_seL4_FaultType());
}

/// The shim's seL4_GetMR, which the translated fault helpers reference
/// (never called here).
fn cGetMR(i: c_int) callconv(.c) z.seL4_Word {
    return sys.seL4_GetMR(i);
}
comptime {
    @export(&cGetMR, .{ .name = "seL4_GetMR" });
}

// ---- sys.zig against upstream's syscall and function headers --------------

const sys_headers = [_][]const u8{
    @embedFile("sys_header0"), @embedFile("sys_header1"), @embedFile("sys_header2"),
    @embedFile("sys_header3"), @embedFile("sys_header4"), @embedFile("sys_header5"),
};

/// Functions the headers define only under configuration this build does
/// not have, with the condition.
const sys_absent = [_]struct { name: []const u8, why: []const u8, present: bool = false }{
    .{ .name = "seL4_BenchmarkDumpAllThreadsUtilisation", .why = "CONFIG_ENABLE_BENCHMARKS" },
    .{ .name = "seL4_BenchmarkFinalizeLog", .why = "CONFIG_ENABLE_BENCHMARKS" },
    .{ .name = "seL4_BenchmarkFlushCaches", .why = "CONFIG_ENABLE_BENCHMARKS" },
    .{ .name = "seL4_BenchmarkFlushL1Caches", .why = "CONFIG_ENABLE_BENCHMARKS" },
    .{ .name = "seL4_BenchmarkGetThreadUtilisation", .why = "CONFIG_ENABLE_BENCHMARKS" },
    .{ .name = "seL4_BenchmarkNullSyscall", .why = "CONFIG_ENABLE_BENCHMARKS" },
    .{ .name = "seL4_BenchmarkResetAllThreadsUtilisation", .why = "CONFIG_ENABLE_BENCHMARKS" },
    .{ .name = "seL4_BenchmarkResetLog", .why = "CONFIG_ENABLE_BENCHMARKS" },
    .{ .name = "seL4_BenchmarkResetThreadUtilisation", .why = "CONFIG_ENABLE_BENCHMARKS" },
    .{ .name = "seL4_BenchmarkSetLogBuffer", .why = "CONFIG_ENABLE_BENCHMARKS" },
    .{ .name = "seL4_CanPrintError", .why = "CONFIG_KERNEL_INVOCATION_REPORT_ERROR_IPC" },
    .{ .name = "seL4_GetDebugError", .why = "CONFIG_KERNEL_INVOCATION_REPORT_ERROR_IPC" },
    .{ .name = "seL4_SetPrintError", .why = "CONFIG_KERNEL_INVOCATION_REPORT_ERROR_IPC" },
    .{ .name = "seL4_DebugGetThreadAffinity", .why = "CONFIG_ENABLE_SMP_SUPPORT", .present = z.CONFIG_ENABLE_SMP_SUPPORT },
    .{ .name = "seL4_DebugSendIPI", .why = "CONFIG_ENABLE_SMP_SUPPORT" },
    .{ .name = "seL4_DebugRun", .why = "CONFIG_DANGEROUS_CODE_INJECTION" },
    .{ .name = "seL4_NBSendRecv", .why = "CONFIG_KERNEL_MCS" },
    .{ .name = "seL4_NBSendRecvWithMRs", .why = "CONFIG_KERNEL_MCS" },
    .{ .name = "seL4_NBSendWait", .why = "CONFIG_KERNEL_MCS" },
    .{ .name = "seL4_NBSendWaitWithMRs", .why = "CONFIG_KERNEL_MCS" },
    .{ .name = "seL4_NBWait", .why = "CONFIG_KERNEL_MCS" },
    .{ .name = "seL4_WaitWithMRs", .why = "CONFIG_KERNEL_MCS" },
    .{ .name = "x64_sys_nbsend_recv", .why = "CONFIG_KERNEL_MCS" },
    .{ .name = "seL4_SetTLSBase", .why = "CONFIG_SET_TLS_BASE_SELF" },
    .{ .name = "seL4_VMEnter", .why = "CONFIG_VTX" },
    .{ .name = "seL4_X86DangerousRDMSR", .why = "CONFIG_KERNEL_X86_DANGEROUS_MSR" },
    .{ .name = "seL4_X86DangerousWRMSR", .why = "CONFIG_KERNEL_X86_DANGEROUS_MSR" },
};

fn isIdentChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

/// The functions a header defines or declares: an identifier starting with
/// seL4_ or x64_sys_ directly followed by '(' that starts a line or follows
/// a LIBSEL4_INLINE(_FUNC) return type on the same line.
fn headerFunctions(comptime text: []const u8) []const []const u8 {
    @setEvalBranchQuota(100_000_000);
    comptime var out: []const []const u8 = &.{};
    comptime var lines = std.mem.splitScalar(u8, text, '\n');
    inline while (comptime lines.next()) |line| {
        const inline_line = comptime std.mem.startsWith(u8, line, "LIBSEL4_INLINE");
        comptime var i: usize = 0;
        inline while (i < line.len) : (i += 1) {
            const at_start = i == 0;
            if (comptime (at_start or inline_line) and (std.mem.startsWith(u8, line[i..], "seL4_") or std.mem.startsWith(u8, line[i..], "x64_sys_")) and (i == 0 or !isIdentChar(line[i - 1]))) {
                comptime var j = i;
                inline while (j < line.len and isIdentChar(line[j])) : (j += 1) {}
                if (comptime j < line.len and line[j] == '(') {
                    const name = line[i..j];
                    const dup = comptime for (out) |o| {
                        if (std.mem.eql(u8, o, name)) break true;
                    } else false;
                    if (!dup) out = out ++ .{name};
                }
                i = j;
            }
        }
    }
    return out;
}

test "sys.zig has every function upstream's headers define for this config" {
    @setEvalBranchQuota(100_000_000);
    var missing = false;
    var total: usize = 0;
    inline for (sys_headers) |h| {
        inline for (comptime headerFunctions(h)) |name| {
            total += 1;
            const absent = comptime for (sys_absent) |a| {
                if (std.mem.eql(u8, a.name, name)) break !a.present;
            } else false;
            const has = comptime @hasDecl(sys, name) and @TypeOf(@field(sys, name)) != void;
            if (!absent and !has) {
                std.debug.print("sys.zig lacks {s}\n", .{name});
                missing = true;
            }
            if (absent and has) {
                std.debug.print("{s} is listed absent but sys.zig has it\n", .{name});
                missing = true;
            }
        }
    }
    try std.testing.expect(!missing);
    // The headers define dozens; a parse that found none would pass vacuously.
    try std.testing.expect(50 < total);
}

// SPDX-License-Identifier: BSD-2-Clause
//
// zeL4 kernel configuration: the replacement for seL4's CMake config options.
//
// Each field corresponds to the seL4 option `CONFIG_<FIELD NAME IN UPPER CASE>`,
// so `kernel_mcs` is CONFIG_KERNEL_MCS. That correspondence lets the build
//   - pass the config to the generators as preprocessor-style defines, and
//   - check it against the reference C kernel's own record of its config
//     (`zig build test-config`), so differential tests compare like with like.
//
// Defaults are the v1 configuration (PLAN.md): x86_64 pc99, classic scheduler,
// one core, debug build with printing, no IOMMU or virtualisation yet. Only
// options that zeL4 code or its generators consult are listed; add more as
// the port needs them.

const std = @import("std");

pub const Config = struct {
    // Architecture and platform (fixed for v1).
    arch_x86: bool = true,
    arch_x86_64: bool = true,
    arch_ia32: bool = false,
    plat_pc99: bool = true,
    word_size: u32 = 64,

    // Kernel features.
    kernel_mcs: bool = false,
    max_num_nodes: u32 = 1,
    debug_build: bool = true,
    printing: bool = true,
    hardware_debug_api: bool = false,
    set_tls_base_self: bool = false,
    dangerous_code_injection: bool = false,
    enable_benchmarks: bool = false,
    benchmark_track_utilisation: bool = false,

    // x86 features.
    iommu: bool = false,
    vtx: bool = false,
    x86_64_vtx_64bit_guests: bool = false,
    kernel_x86_dangerous_msr: bool = false,
    huge_page: bool = true,
    fsgsbase_inst: bool = true,

    pub fn enableSmpSupport(c: Config) bool {
        return c.max_num_nodes > 1;
    }

    /// Defines as seL4's generated config headers would provide them: enabled
    /// booleans as `CONFIG_X=1`, numbers as `CONFIG_X=<n>`, disabled booleans
    /// absent. Also the derived ENABLE_SMP_SUPPORT symbols.
    pub fn defines(c: Config, arena: std.mem.Allocator) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        inline for (comptime std.meta.fieldNames(Config)) |fname| {
            const key = comptime upper(fname);
            const v = @field(c, fname);
            switch (@TypeOf(v)) {
                bool => if (v) try out.append(arena, "CONFIG_" ++ key ++ "=1"),
                u32 => try out.append(arena, try std.fmt.allocPrint(arena, "CONFIG_" ++ key ++ "={d}", .{v})),
                else => @compileError("unsupported config field type"),
            }
        }
        if (c.enableSmpSupport()) {
            try out.append(arena, "CONFIG_ENABLE_SMP_SUPPORT=1");
            try out.append(arena, "ENABLE_SMP_SUPPORT=1");
        }
        if (c.word_size == 64) try out.append(arena, "__KERNEL_64__=1");
        return out.items;
    }

    /// `KEY=VALUE` pairs, keyed by seL4 option name without the CONFIG_ prefix,
    /// for checking against the reference build's gen_config.json.
    pub fn checkPairs(c: Config, arena: std.mem.Allocator) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        inline for (comptime std.meta.fieldNames(Config)) |fname| {
            const v = @field(c, fname);
            try out.append(arena, try std.fmt.allocPrint(arena, "{s}={any}", .{ comptime upper(fname), v }));
        }
        try out.append(arena, try std.fmt.allocPrint(arena, "ENABLE_SMP_SUPPORT={any}", .{c.enableSmpSupport()}));
        return out.items;
    }
};

fn upper(comptime s: []const u8) []const u8 {
    comptime {
        var buf: [s.len]u8 = undefined;
        for (s, 0..) |ch, i| buf[i] = std.ascii.toUpper(ch);
        const final = buf;
        return &final;
    }
}

/// Include directories for .bf files, in the order seL4's build uses for
/// x86_64 pc99 (relative to the repository root).
pub const bf_include_dirs = [_][]const u8{
    "spec/include",
    "spec/include/64",
    "spec/include/arch/x86",
    "spec/include/arch/x86/arch/64",
    "spec/include/plat/pc99",
    "spec/include/plat/pc99/plat/64",
    "spec/libsel4/include",
    "spec/libsel4/arch_include/x86",
    "spec/libsel4/sel4_arch_include/x86_64",
    "spec/libsel4/sel4_plat_include/pc99",
    "spec/libsel4/mode_include/64",
};

pub const Bitfield = struct {
    /// Module name for the generated Zig.
    name: []const u8,
    /// Specification, relative to the repository root.
    spec: []const u8,
    /// Base names of the reference build's unpruned headers and preprocessed
    /// inputs in .ref/oracle that this module is tested against.
    oracles: []const []const u8,
};

/// The bitfield specifications the x86_64 kernel and libsel4 use. seL4
/// generates shared_types.bf twice (kernel and libsel4 type names); the Zig is
/// identical, so zeL4 has one module, checked against both headers.
pub const bitfields = [_]Bitfield{
    .{ .name = "structures", .spec = "spec/include/arch/x86/arch/object/structures.bf", .oracles = &.{"structures"} },
    .{ .name = "hardware", .spec = "spec/include/plat/pc99/plat/64/plat_mode/machine/hardware.bf", .oracles = &.{"hardware"} },
    .{ .name = "shared_types", .spec = "spec/libsel4/mode_include/64/sel4/shared_types.bf", .oracles = &.{ "shared_types", "libsel4_shared_types" } },
    .{ .name = "sel4_arch_types", .spec = "spec/libsel4/sel4_arch_include/x86_64/sel4/sel4_arch/types.bf", .oracles = &.{"libsel4_sel4_arch_types"} },
};

/// Interface definitions for tools/idlgen (x86_64).
pub const idl = struct {
    pub const syscalls = "spec/libsel4/include/api/syscall.xml";
    pub const generic = "spec/libsel4/include/interfaces/object-api.xml";
    pub const sel4_arch = "spec/libsel4/sel4_arch_include/x86_64/interfaces/object-api-sel4-arch.xml";
    pub const arch = "spec/libsel4/arch_include/x86/interfaces/object-api-arch.xml";
};

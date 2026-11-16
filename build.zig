// SPDX-License-Identifier: BSD-2-Clause
//
// zeL4 build. See PLAN.md for the milestones this grows through.
//
// Steps:
//   zig build                 build user images, host tools, and generated code (zig-out/gen)
//   zig build ref             build the upstream C seL4 kernel (test reference)
//   zig build qemu-ref        boot the reference kernel with the stub root task
//   zig build test-ref        boot it headless and check for the stub's marker
//   zig build test            host-side unit tests, and compile all generated code
//   zig build test-bfgen      bfgen against upstream bitfield_gen.py (needs ref)
//   zig build test-idlgen     idlgen against upstream's syscall/invocation headers (needs ref)
//   zig build test-config     zeL4 config against the reference build's (needs ref)
//   zig build test-gen        all three of the above

const std = @import("std");
const zconfig = @import("build/config.zig");

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .ReleaseSafe });
    const host = b.graph.host;

    // Hardware baseline (PLAN.md): x86-64-v3 + FSGSBASE + SMEP + SMAP + XSAVEC,
    // i.e. AMD Zen 1 / Intel Skylake and later. QEMU's EPYC model is Zen 1.
    const kvm = b.option(bool, "kvm", "Run QEMU with KVM (default: true)") orelse true;
    const qemu_cpu = b.option([]const u8, "qemu-cpu", "QEMU CPU model (default: EPYC, i.e. Zen 1)") orelse "EPYC";
    const sel4_src = b.option([]const u8, "sel4-src", "Path to upstream seL4 source for the reference kernel") orelse "../seL4";
    const kconfig: zconfig.Config = .{};

    // x86_64 user target: the x86-64-v3 level, not an AMD- or Intel-specific
    // model, so std never emits instructions only one vendor has (e.g. SHA on Zen 1).
    const user_target = b.resolveTargetQuery(.{
        .cpu_arch = .x86_64,
        .os_tag = .freestanding,
        .abi = .none,
        .cpu_model = .{ .explicit = &std.Target.x86.cpu.x86_64_v3 },
    });

    // ---- host tools -------------------------------------------------------
    const elf32 = b.addExecutable(.{
        .name = "elf32",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/elf32/main.zig"),
            .target = host,
            .optimize = .Debug,
        }),
    });
    b.installArtifact(elf32);

    const qemu_check = b.addExecutable(.{
        .name = "qemu-check",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/qemu-check/main.zig"),
            .target = host,
            .optimize = .Debug,
        }),
    });
    b.installArtifact(qemu_check);

    const bfgen = b.addExecutable(.{
        .name = "bfgen",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/bfgen/main.zig"),
            .target = host,
            .optimize = .Debug,
        }),
    });
    b.installArtifact(bfgen);

    const idlgen = b.addExecutable(.{
        .name = "idlgen",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/idlgen/main.zig"),
            .target = host,
            .optimize = .Debug,
        }),
    });
    b.installArtifact(idlgen);

    const config_check = b.addExecutable(.{
        .name = "config-check",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/config-check/main.zig"),
            .target = host,
            .optimize = .Debug,
        }),
    });

    // ---- generated code ---------------------------------------------------
    // Bitfield types from spec/*.bf. These modules are what kernel and libsel4
    // code import; building them needs nothing from the reference build.
    const defines = kconfig.defines(b.allocator) catch @panic("OOM");
    var bitfield_modules: [zconfig.bitfields.len]*std.Build.Module = undefined;
    for (zconfig.bitfields, 0..) |bf, i| {
        const run = bfgenRun(b, bfgen, defines, bf);
        const out = run.addPrefixedOutputFileArg("-o", b.fmt("{s}.zig", .{bf.name}));
        bitfield_modules[i] = b.createModule(.{ .root_source_file = out });
        // Installed for reading: kernel code is written against these names.
        b.getInstallStep().dependOn(&b.addInstallFile(out, b.fmt("gen/{s}.zig", .{bf.name})).step);
    }

    // Syscall numbers and invocation labels from spec/libsel4 XML.
    const idl_run = idlgenRun(b, idlgen, defines);
    const api_zig = idl_run.addPrefixedOutputFileArg("-o", "api.zig");
    const api_module = b.createModule(.{ .root_source_file = api_zig });
    b.getInstallStep().dependOn(&b.addInstallFile(api_zig, "gen/api.zig").step);

    // ---- stub root task ---------------------------------------------------
    const stub = b.addExecutable(.{
        .name = "stub-roottask",
        .root_module = b.createModule(.{
            .root_source_file = b.path("user/stub/main.zig"),
            .target = user_target,
            .optimize = optimize,
            .red_zone = false,
            .pic = false,
        }),
        // Freestanding images use the LLVM backend: its assembler handles the
        // inline asm kernel and runtime code needs.
        .use_llvm = true,
    });
    stub.entry = .{ .symbol_name = "_start" };
    stub.setLinkerScript(b.path("user/user.ld"));
    b.installArtifact(stub);

    // ---- reference C kernel -----------------------------------------------
    // Built from upstream seL4 by tools/ref/build.sh into .ref/ (gitignored).
    const ref_build = b.addSystemCommand(&.{ "sh", "tools/ref/build.sh", sel4_src, ".ref" });
    ref_build.has_side_effects = true;
    const ref_step = b.step("ref", "Build the upstream C seL4 kernel used as a test reference");
    ref_step.dependOn(&ref_build.step);

    const ref_k32 = b.addRunArtifact(elf32);
    ref_k32.step.dependOn(&ref_build.step);
    ref_k32.addFileArg(b.path(".ref/build/kernel.elf"));
    const ref_kernel32 = ref_k32.addOutputFileArg("ref-kernel32.elf");

    // ---- QEMU -------------------------------------------------------------
    const qemu_ref = b.addSystemCommand(&.{"qemu-system-x86_64"});
    qemu_ref.addArgs(&qemuArgs(qemu_cpu, kvm));
    qemu_ref.addArg("-kernel");
    qemu_ref.addFileArg(ref_kernel32);
    qemu_ref.addArg("-initrd");
    qemu_ref.addArtifactArg(stub);
    qemu_ref.stdio = .inherit;
    b.step("qemu-ref", "Boot the reference kernel with the stub root task in QEMU").dependOn(&qemu_ref.step);

    const test_ref = b.step("test-ref", "Boot the reference kernel headless and check the stub root task runs");
    test_ref.dependOn(qemuCheck(b, qemu_check, qemu_cpu, kvm, ref_kernel32, stub));

    // One model per vendor and generation at or above the baseline. QEMU's
    // Skylake-Client model omits 1 GiB pages, which real Skylake parts have.
    const test_ref_cpus = b.step("test-ref-cpus", "Boot the reference kernel on each baseline CPU model");
    for ([_][]const u8{ "EPYC", "EPYC-Rome", "Skylake-Client,+pdpe1gb", "Skylake-Server" }) |cpu| {
        test_ref_cpus.dependOn(qemuCheck(b, qemu_check, cpu, kvm, ref_kernel32, stub));
    }

    // ---- reference comparisons (need `zig build ref`, run as a dependency) ---
    const test_bfgen = b.step("test-bfgen", "Check bfgen against upstream bitfield_gen.py on random inputs");
    for (zconfig.bitfields) |bf| {
        for (bf.oracles) |oracle| {
            const run = bfgenRun(b, bfgen, defines, bf);
            run.step.dependOn(&ref_build.step);
            run.setName(b.fmt("bfgen {s} vs {s}", .{ bf.name, oracle }));
            const gen_zig = run.addPrefixedOutputFileArg("-o", b.fmt("{s}.zig", .{bf.name}));
            run.addArg("--check-pbf");
            run.addFileArg(b.path(b.fmt(".ref/oracle/{s}.pbf", .{oracle})));
            run.addArg("--oracle-header");
            run.addFileArg(b.path(b.fmt(".ref/oracle/{s}_gen.h", .{oracle})));
            const test_zig = run.addPrefixedOutputFileArg("--difftest=", b.fmt("{s}_test.zig", .{oracle}));

            const tc = b.addTranslateC(.{
                .root_source_file = b.path(b.fmt(".ref/oracle/{s}_gen.h", .{oracle})),
                .target = host,
                .optimize = .Debug,
            });
            tc.step.dependOn(&ref_build.step);
            tc.addIncludePath(b.path("tools/bfgen/shim"));

            const t = b.addTest(.{
                .name = b.fmt("bfgen-{s}", .{oracle}),
                .root_module = b.createModule(.{
                    .root_source_file = test_zig,
                    .target = host,
                    .optimize = .Debug,
                    .imports = &.{
                        .{ .name = "gen", .module = b.createModule(.{ .root_source_file = gen_zig }) },
                        .{ .name = "ref", .module = tc.createModule() },
                    },
                }),
            });
            test_bfgen.dependOn(&b.addRunArtifact(t).step);
        }
    }

    const test_idlgen = b.step("test-idlgen", "Check idlgen against upstream's generated syscall and invocation headers");
    {
        const run = idlgenRun(b, idlgen, defines);
        const gen_zig = run.addPrefixedOutputFileArg("-o", "api.zig");
        const test_zig = run.addPrefixedOutputFileArg("--difftest=", "api_test.zig");
        const tc = b.addTranslateC(.{
            .root_source_file = b.path("tools/idlgen/shim/oracle.h"),
            .target = host,
            .optimize = .Debug,
        });
        tc.step.dependOn(&ref_build.step);
        tc.addIncludePath(b.path(".ref/build/gen_config"));
        tc.addIncludePath(b.path(".ref/build/gen_headers"));
        const t = b.addTest(.{
            .name = "idlgen",
            .root_module = b.createModule(.{
                .root_source_file = test_zig,
                .target = host,
                .optimize = .Debug,
                .imports = &.{
                    .{ .name = "gen", .module = b.createModule(.{ .root_source_file = gen_zig }) },
                    .{ .name = "ref", .module = tc.createModule() },
                },
            }),
        });
        test_idlgen.dependOn(&b.addRunArtifact(t).step);
    }

    const test_config = b.step("test-config", "Check the zeL4 kernel config against the reference build's");
    const cc = b.addRunArtifact(config_check);
    cc.step.dependOn(&ref_build.step);
    cc.addFileArg(b.path(".ref/oracle/kernel_config.json"));
    cc.addArgs(kconfig.checkPairs(b.allocator) catch @panic("OOM"));
    test_config.dependOn(&cc.step);

    const test_gen = b.step("test-gen", "Check all generators and the config against the reference build");
    test_gen.dependOn(test_bfgen);
    test_gen.dependOn(test_idlgen);
    test_gen.dependOn(test_config);

    // ---- host unit tests --------------------------------------------------
    const test_step = b.step("test", "Run host-side unit tests and compile all generated code");
    const elf32_tests = b.addTest(.{ .root_module = elf32.root_module });
    test_step.dependOn(&b.addRunArtifact(elf32_tests).step);
    const bfgen_tests = b.addTest(.{ .root_module = bfgen.root_module });
    test_step.dependOn(&b.addRunArtifact(bfgen_tests).step);
    const idlgen_tests = b.addTest(.{ .root_module = idlgen.root_module });
    test_step.dependOn(&b.addRunArtifact(idlgen_tests).step);

    // Generated code is only analysed when referenced, so reference all of it.
    var check_src: std.ArrayList(u8) = .empty;
    check_src.appendSlice(b.allocator,
        \\const std = @import("std");
        \\fn refAll(comptime T: type) void {
        \\    inline for (comptime std.meta.declarations(T)) |name| {
        \\        const v = @field(T, name);
        \\        if (@TypeOf(v) == type and @typeInfo(v) == .@"struct") refAll(v) else _ = &v;
        \\    }
        \\}
        \\test "generated code compiles" {
        \\
    ) catch @panic("OOM");
    for (zconfig.bitfields) |bf| check_src.appendSlice(b.allocator, b.fmt("    refAll(@import(\"{s}\"));\n", .{bf.name})) catch @panic("OOM");
    check_src.appendSlice(b.allocator, "    refAll(@import(\"api\"));\n") catch @panic("OOM");
    check_src.appendSlice(b.allocator, "}\n") catch @panic("OOM");
    const check_file = b.addWriteFiles().add("check_generated.zig", check_src.items);
    var check_imports: [zconfig.bitfields.len + 1]std.Build.Module.Import = undefined;
    for (zconfig.bitfields, 0..) |bf, i| check_imports[i] = .{ .name = bf.name, .module = bitfield_modules[i] };
    check_imports[zconfig.bitfields.len] = .{ .name = "api", .module = api_module };
    const check_gen = b.addTest(.{
        .name = "check-generated",
        .root_module = b.createModule(.{
            .root_source_file = check_file,
            .target = host,
            .optimize = .Debug,
            .imports = &check_imports,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(check_gen).step);
}

/// A bfgen run for one specification with the include path and config
/// defines; callers add the output arguments.
fn bfgenRun(b: *std.Build, bfgen: *std.Build.Step.Compile, defines: []const []const u8, bf: zconfig.Bitfield) *std.Build.Step.Run {
    const run = b.addRunArtifact(bfgen);
    run.setName(b.fmt("bfgen {s}", .{bf.name}));
    for (zconfig.bf_include_dirs) |dir| run.addPrefixedDirectoryArg("-I", b.path(dir));
    for (defines) |d| run.addArgs(&.{ "-D", d });
    run.addArgs(&.{ "--source", bf.spec });
    run.addFileArg(b.path(bf.spec));
    _ = run.addPrefixedDepFileOutputArg("--depfile=", b.fmt("{s}.d", .{bf.name}));
    return run;
}

fn qemuArgs(cpu: []const u8, kvm: bool) [12][]const u8 {
    return .{
        "-machine",   "q35",
        "-cpu",       cpu,
        "-m",         "512M",
        "-nographic", "-no-reboot",
        "-serial",    "mon:stdio",
        "-accel",     if (kvm) "kvm" else "tcg",
    };
}

fn qemuCheck(
    b: *std.Build,
    qemu_check: *std.Build.Step.Compile,
    cpu: []const u8,
    kvm: bool,
    kernel: std.Build.LazyPath,
    roottask: *std.Build.Step.Compile,
) *std.Build.Step {
    const run = b.addRunArtifact(qemu_check);
    run.setName(b.fmt("qemu-check {s}{s}", .{ cpu, if (kvm) " (kvm)" else "" }));
    run.addArgs(&.{ "--expect", "ZEL4-STUB-OK", "--timeout", "30", "--", "qemu-system-x86_64" });
    run.addArgs(&qemuArgs(cpu, kvm));
    run.addArg("-kernel");
    run.addFileArg(kernel);
    run.addArg("-initrd");
    run.addArtifactArg(roottask);
    run.has_side_effects = true;
    return &run.step;
}

/// An idlgen run over the x86_64 interface definitions with the config
/// defines; callers add the output arguments.
fn idlgenRun(b: *std.Build, idlgen: *std.Build.Step.Compile, defines: []const []const u8) *std.Build.Step.Run {
    const run = b.addRunArtifact(idlgen);
    for (defines) |d| run.addArgs(&.{ "-D", d });
    run.addArg("--syscalls");
    run.addFileArg(b.path(zconfig.idl.syscalls));
    run.addArg("--invocations");
    run.addFileArg(b.path(zconfig.idl.generic));
    run.addArg("--sel4-arch-invocations");
    run.addFileArg(b.path(zconfig.idl.sel4_arch));
    run.addArg("--arch-invocations");
    run.addFileArg(b.path(zconfig.idl.arch));
    return run;
}

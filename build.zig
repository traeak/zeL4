// SPDX-License-Identifier: BSD-2-Clause
//
// zeL4 build. See PLAN.md for the milestones this grows through.
//
// Steps:
//   zig build                 build user images and host tools
//   zig build ref             build the upstream C seL4 kernel (test reference)
//   zig build qemu-ref        boot the reference kernel with the stub root task
//   zig build test-ref        boot it headless and check for the stub's marker
//   zig build test            host-side unit tests

const std = @import("std");

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .ReleaseSafe });
    const host = b.graph.host;

    // Hardware baseline (PLAN.md): x86-64-v3 + FSGSBASE + SMEP + SMAP + XSAVEC,
    // i.e. AMD Zen 1 / Intel Skylake and later. QEMU's EPYC model is Zen 1.
    const kvm = b.option(bool, "kvm", "Run QEMU with KVM (default: true)") orelse true;
    const qemu_cpu = b.option([]const u8, "qemu-cpu", "QEMU CPU model (default: EPYC, i.e. Zen 1)") orelse "EPYC";
    const sel4_src = b.option([]const u8, "sel4-src", "Path to upstream seL4 source for the reference kernel") orelse "../seL4";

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

    // ---- host unit tests --------------------------------------------------
    const test_step = b.step("test", "Run host-side unit tests");
    const elf32_tests = b.addTest(.{ .root_module = elf32.root_module });
    test_step.dependOn(&b.addRunArtifact(elf32_tests).step);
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

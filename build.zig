// SPDX-License-Identifier: BSD-2-Clause
//
// zeL4 build. See PLAN.md for the milestones this grows through.
//
// Steps:
//   zig build                 build user images, host tools, and generated code (zig-out/gen)
//   zig build ref             build the upstream C seL4 kernel (test reference)
//   zig build qemu            boot zeL4 with the stub root task (interactive)
//   zig build test-kernel     boot zeL4 headless with each root task on each baseline CPU model
//   zig build qemu-ref        boot the reference kernel with the stub root task
//   zig build test-ref        boot it headless with each root task and check their markers
//   zig build test            host-side unit tests, and compile all generated code
//   zig build test-bfgen      bfgen against upstream bitfield_gen.py (needs ref)
//   zig build test-idlgen     idlgen against upstream's syscall/invocation headers (needs ref)
//   zig build test-config     zeL4 config against the reference build's (needs ref)
//   zig build test-bootlog    zeL4's output against the reference kernel's, boot to halt (needs ref)
//   zig build test-gen        all three of the above
//   zig build test-sel4test   sel4test on both kernels, compared test by test (fetches sel4test)
//   zig build test-bootlog-iommu   test-bootlog for the IOMMU configuration (M9)
//   zig build test-sel4test-iommu  test-sel4test for the IOMMU configuration (M9)
//   zig build ref-patched     the reference with tools/ref/patches applied (.ref/build-patched)
//   zig build ref-patched-fb  the patched reference with tools/ref/fb-patches too (.ref/build-patched-fb;
//                             the framebuffer console, for the test machine)
//   zig build ref-patched-fb-smp  the same in the SMP configuration (.ref/build-patched-fb-smp)
//   zig build sel4test-patched  sel4test with tools/ref/sel4test-patches applied (.ref/sel4test-patched)
//   zig build test-grub       test-kernel, test-ref-cpus, test-bootlog and test-sel4test through
//                             GRUB/UEFI (-grub steps; the patched reference and sel4test;
//                             needs grub-mkstandalone, OVMF); test-fbcon-grub, zeL4's framebuffer console;
//                             test-usb, the USB stick tree booted entry by entry;
//                             test-sel4test-pit-grub, sel4test on the PIT (QEMU's HPET off);
//                             test-fbcon-remap-grub, both consoles with their own mapping
//   zig build virglrenderer   QEMU's renderer, with Venus (.ref/virglrenderer; fetches it)
//   zig build test-venus      Vulkan commands for the host's GPU, and what it draws on QEMU's screens (M16, M17)
//   zig build test-nographicsapi  zig-nographicsapi's triangle example on the host's GPU (M17; needs that library beside this repository, and slangc)
//   zig build test-shaders    user/vulkan's programs for the GPU, compiled again (M17; needs slangc)
//   zig build bench-ipc       the IPC benchmark on zeL4 and the reference, as a table (not a check)
//   zig build usb             the USB stick's boot partition tree in zig-out/usb (M7 step 5)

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

    const pci_check = b.addExecutable(.{
        .name = "pci-check",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/pci-check/main.zig"),
            .target = host,
            .optimize = .Debug,
        }),
    });
    b.installArtifact(pci_check);

    // M16: QEMU's renderer, built with Venus into .ref/, and whether it has it.
    // For these tests only, and none of the others needs it: it takes a fetch
    // the first time, and a GPU with a Vulkan driver.
    const virgl_build = b.addSystemCommand(&.{ "sh", "tools/ref/virglrenderer.sh", ".ref/virglrenderer" });
    virgl_build.has_side_effects = true;
    b.step("virglrenderer", "Fetch virglrenderer and build it with Venus (.ref/virglrenderer; M16)").dependOn(&virgl_build.step);
    const venus_check_mod = b.createModule(.{
        .root_source_file = b.path("tools/venus-check/main.zig"),
        .target = host,
        .optimize = .Debug,
        .link_libc = true,
    });
    const venus_check = b.addExecutable(.{ .name = "venus-check", .root_module = venus_check_mod });
    // Whether the GPUs that user/vulkan lists are the host's.
    const gpu_check_mod = b.createModule(.{
        .root_source_file = b.path("tools/gpu-check/main.zig"),
        .target = host,
        .optimize = .Debug,
    });
    const gpu_check = b.addExecutable(.{ .name = "gpu-check", .root_module = gpu_check_mod });
    // The parts of this machine's AMD cards, as Linux lists them: what user/amdgpu has
    // to print there (M18).
    const amd_parts_mod = b.createModule(.{
        .root_source_file = b.path("tools/amd-parts/main.zig"),
        .target = host,
        .optimize = .Debug,
        .imports = &.{.{ .name = "amdgpu", .module = b.createModule(.{ .root_source_file = b.path("user/amdgpu/host.zig") }) }},
    });
    const amd_parts_exe = b.addExecutable(.{ .name = "amd-parts", .root_module = amd_parts_mod });
    const amd_parts = b.addRunArtifact(amd_parts_exe);
    amd_parts.has_side_effects = true;
    amd_parts.stdio = .inherit;
    b.step("amd-parts", "Not a check: list the parts of this machine's AMD cards as Linux has them, to compare user/amdgpu's list on a real machine with (M18)").dependOn(&amd_parts.step);
    // AMD's firmware for the card, fetched, and taken apart (M18).
    const amd_firmware_fetch = b.addSystemCommand(&.{ "sh", "tools/ref/amd-firmware.sh", ".ref/amd-firmware" });
    amd_firmware_fetch.has_side_effects = true;
    const amd_firmware = b.addRunArtifact(b.addExecutable(.{ .name = "amd-firmware", .root_module = b.createModule(.{
        .root_source_file = b.path("tools/amd-firmware/main.zig"),
        .target = host,
        .optimize = .Debug,
        .imports = &.{.{ .name = "amdgpu", .module = amd_parts_mod.import_table.get("amdgpu").? }},
    }) }));
    amd_firmware.addArg(".ref/amd-firmware");
    amd_firmware.has_side_effects = true;
    amd_firmware.step.dependOn(&amd_firmware_fetch.step);
    b.step("test-amd-firmware", "AMD's firmware for the card of user/amdgpu, fetched into .ref/amd-firmware on first use, is taken apart as expected (M18)").dependOn(&amd_firmware.step);
    // And whether QEMU's screens show what it drew.
    const shown_check_mod = b.createModule(.{
        .root_source_file = b.path("tools/shown-check/main.zig"),
        .target = host,
        .optimize = .Debug,
        .imports = &.{
            .{ .name = "triangle", .module = b.createModule(.{ .root_source_file = b.path("user/vulkan/triangle.zig") }) },
            .{ .name = "example", .module = b.createModule(.{ .root_source_file = b.path("user/nographicsapi/picture.zig") }) },
        },
    });
    const shown_check = b.addExecutable(.{ .name = "shown-check", .root_module = shown_check_mod });
    const test_venus = b.step("test-venus", "Vulkan commands (user/vulkan) for the host's GPU, on both kernels, through QEMU's renderer built with Venus (M16)");
    const virgl_server = ".ref/virglrenderer/libexec/virgl_render_server";
    const venus_ready = ready: {
        const run = b.addRunArtifact(venus_check);
        run.step.dependOn(&virgl_build.step);
        run.addArg(".ref/virglrenderer/lib/libvirglrenderer.so.1");
        run.setEnvironmentVariable("RENDER_SERVER_EXEC_PATH", virgl_server);
        run.has_side_effects = true;
        test_venus.dependOn(&run.step);
        break :ready &run.step;
    };

    // The programs for the GPU are in the repository, so that only this needs the compiler.
    const test_shaders = b.step("test-shaders", "Whether user/vulkan's programs for the GPU (.spv) are what slangc makes of their sources (M17)");
    for ([_][]const u8{ "fillwords", "triangle" }) |name| {
        const run = b.addSystemCommand(&.{ "slangc", "-target", "spirv", "-profile", "spirv_1_5", "-emit-spirv-directly", "-fvk-use-c-layout", "-fvk-use-entrypoint-name" });
        run.addFileArg(b.path(b.fmt("user/vulkan/{s}.slang", .{name})));
        run.addArg("-o");
        const made = run.addOutputFileArg(b.fmt("{s}.spv", .{name}));
        const same = b.addSystemCommand(&.{"cmp"});
        same.addFileArg(made);
        same.addFileArg(b.path(b.fmt("user/vulkan/{s}.spv", .{name})));
        test_shaders.dependOn(&same.step);
    }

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

    const bootlog_diff = b.addExecutable(.{
        .name = "bootlog-diff",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/bootlog-diff/main.zig"),
            .target = host,
            .optimize = .Debug,
        }),
    });

    // fbcon-check decodes screenshots with the kernel console's font
    // (kernel/plat/pc99/font.zig, BSD-2-Clause like the tools).
    const fbcon_check_mod = b.createModule(.{
        .root_source_file = b.path("tools/fbcon-check/main.zig"),
        .target = host,
        .optimize = .Debug,
    });
    fbcon_check_mod.addImport("font", b.createModule(.{ .root_source_file = b.path("kernel/plat/pc99/font.zig") }));
    shown_check_mod.addImport("ppm", fbcon_check_mod);

    const config_check = b.addExecutable(.{
        .name = "config-check",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/config-check/main.zig"),
            .target = host,
            .optimize = .Debug,
        }),
    });

    // ---- configurations ---------------------------------------------------
    // up: one core, the default; every step without "smp" in its name uses
    // it. smp: M8's four-core configuration; iommu: M9's, one core with
    // CONFIG_IOMMU (build/config.zig). Each has its
    // own generated code (bitfields, syscall numbers and invocation labels:
    // the SMP configuration adds TCBSetAffinity, which shifts every later
    // label), libsel4 and root tasks; see configure().
    const up = configure(b, bfgen, idlgen, kconfig, user_target, optimize, "");
    // As it is, from AMD; its licence goes with it, onto the stick.
    for ([_][]const u8{ "sos", "smc", "sdma", "ce", "pfp", "me", "mec", "mec2", "rlc" }) |name| up.amdgpu_paged.root_module.addAnonymousImport(name, .{ .root_source_file = b.path(b.fmt(".ref/amd-firmware/beige_goby_{s}.bin", .{name})) });
    up.amdgpu_paged.step.dependOn(&amd_firmware_fetch.step);
    const smp = configure(b, bfgen, idlgen, zconfig.smp, user_target, optimize, "-smp");
    const iommu = configure(b, bfgen, idlgen, zconfig.iommu, user_target, optimize, "-iommu");
    // Without CONFIG_DEBUG_BUILD: only the IPC benchmark's kernels use it,
    // so it has no libsel4 or root tasks (those use debug system calls).
    const release = generate(b, bfgen, idlgen, zconfig.release);
    // Installed for reading: kernel code is written against these names.
    for (zconfig.bitfields, 0..) |bf, i| b.getInstallStep().dependOn(&b.addInstallFile(up.bitfield_zig[i], b.fmt("gen/{s}.zig", .{bf.name})).step);
    b.getInstallStep().dependOn(&b.addInstallFile(up.api_zig, "gen/api.zig").step);
    b.getInstallStep().dependOn(&b.addInstallFile(up.client_zig, "gen/sel4_client.zig").step);
    const bitfield_modules = up.bitfields;
    const api_module = up.api;
    const libsel4 = up.libsel4;
    const rt_module = up.rt;
    const stub = up.stub;
    const bidump = up.bidump;
    const hello = up.hello;
    const tests = up.tests;
    const caps_task = up.caps;
    const alloc_task = up.alloc;
    const kwindow_task = up.kwindow;
    const kwin_present = "read physical memory window: fault at 0xffffff8000100000, fsr 0x5: present";
    const kwin_absent = "read physical memory window: fault at 0xffffff8000100000, fsr 0x4: not present";
    const kwin_idt = "read the IDT (sidt): fault, fsr 0x5: present";
    for ([_]*std.Build.Step.Compile{ smp.stub, smp.bidump, smp.hello, smp.tests, iommu.stub, iommu.bidump, iommu.hello, iommu.tests, iommu.dma.?, iommu.dma_clear.?, iommu.hda.?, up.regs, smp.regs, iommu.regs, smp.caps, iommu.caps, smp.alloc, iommu.alloc, smp.spawn, smp.devices, iommu.spawn, iommu.devices, smp.kwindow, iommu.kwindow }) |task| b.getInstallStep().dependOn(&task.step);

    // ---- kernel -----------------------------------------------------------
    // x86-64-v3 baseline without any SIMD state: kernel code must not touch
    // FPU/SSE/AVX registers, which belong to user threads (upstream builds
    // with -mno-mmx -mno-sse -mno-sse2).
    const x86 = std.Target.x86;
    const kernel_target = b.resolveTargetQuery(.{
        .cpu_arch = .x86_64,
        .os_tag = .freestanding,
        .abi = .none,
        .cpu_model = .{ .explicit = &x86.cpu.x86_64_v3 },
        .cpu_features_sub = x86.featureSet(&.{
            .mmx, .sse,  .sse2,   .sse3, .ssse3,   .sse4_1, .sse4_2,
            .avx, .avx2, .fma,    .f16c, .avx512f, .vaes,   .vpclmulqdq,
            .sha, .aes,  .pclmul,
        }),
        .cpu_features_add = x86.featureSet(&.{.soft_float}),
    });
    const kernel_options = b.addOptions();
    kconfig.addOptions(kernel_options);
    const kernel_parts: KernelParts = .{
        .target = kernel_target,
        .options = kernel_options,
        .api = api_module,
        .bitfields = &bitfield_modules,
    };
    const kernel = zel4Kernel(b, "zel4-kernel", optimize, kernel_parts);
    b.installArtifact(kernel);

    // M8: the SMP configuration's kernel (PLAN.md, M8).
    const kernel_smp_options = b.addOptions();
    zconfig.smp.addOptions(kernel_smp_options);
    const kernel_smp = zel4Kernel(b, "zel4-kernel-smp", optimize, .{
        .target = kernel_target,
        .options = kernel_smp_options,
        .api = smp.api,
        .bitfields = &smp.bitfields,
    });
    const kernel_smp_step = b.step("kernel-smp", "Build the zeL4 kernel of the SMP configuration (M8, in progress)");
    kernel_smp_step.dependOn(&b.addInstallArtifact(kernel_smp, .{}).step);
    b.getInstallStep().dependOn(kernel_smp_step);
    const ksmp32 = b.addRunArtifact(elf32);
    ksmp32.addArtifactArg(kernel_smp);
    const kernel_smp32 = ksmp32.addOutputFileArg("zel4-kernel-smp32.elf");

    // M9: the IOMMU configuration's kernel (PLAN.md, M9).
    const kernel_iommu_options = b.addOptions();
    zconfig.iommu.addOptions(kernel_iommu_options);
    const kernel_iommu = zel4Kernel(b, "zel4-kernel-iommu", optimize, .{
        .target = kernel_target,
        .options = kernel_iommu_options,
        .api = iommu.api,
        .bitfields = &iommu.bitfields,
    });
    const kernel_iommu_step = b.step("kernel-iommu", "Build the zeL4 kernel of the IOMMU configuration (M9)");
    kernel_iommu_step.dependOn(&b.addInstallArtifact(kernel_iommu, .{}).step);
    b.getInstallStep().dependOn(kernel_iommu_step);
    const kiommu32 = b.addRunArtifact(elf32);
    kiommu32.addArtifactArg(kernel_iommu);
    const kernel_iommu32 = kiommu32.addOutputFileArg("zel4-kernel-iommu32.elf");

    // The SKIM window's kernel: the one-core configuration with the Meltdown
    // mitigation (build/config.zig skim), which Intel parts that do not
    // report RDCL_NO need. Its root tasks are the one-core ones.
    const kernel_skim_options = b.addOptions();
    zconfig.skim.addOptions(kernel_skim_options);
    const kernel_skim = zel4Kernel(b, "zel4-kernel-skim", optimize, .{
        .skim = true,
        .target = kernel_target,
        .options = kernel_skim_options,
        .api = api_module,
        .bitfields = &bitfield_modules,
    });
    const kernel_skim_step = b.step("kernel-skim", "Build the zeL4 kernel with the SKIM window");
    kernel_skim_step.dependOn(&b.addInstallArtifact(kernel_skim, .{}).step);
    b.getInstallStep().dependOn(kernel_skim_step);
    const kskim32 = b.addRunArtifact(elf32);
    kskim32.addArtifactArg(kernel_skim);
    const kernel_skim32 = kskim32.addOutputFileArg("zel4-kernel-skim32.elf");
    b.getInstallStep().dependOn(&b.addInstallBinFile(kernel_skim32, "zel4-kernel-skim32.elf").step);

    // And the SMP configuration with the SKIM window (build/config.zig
    // smp_skim). Its root tasks are the SMP ones.
    const kernel_smp_skim_options = b.addOptions();
    zconfig.smp_skim.addOptions(kernel_smp_skim_options);
    const kernel_smp_skim = zel4Kernel(b, "zel4-kernel-smp-skim", optimize, .{
        .skim = true,
        .skim_smp = true,
        .target = kernel_target,
        .options = kernel_smp_skim_options,
        .api = smp.api,
        .bitfields = &smp.bitfields,
    });
    const kernel_smp_skim_step = b.step("kernel-smp-skim", "Build the zeL4 kernel of the SMP configuration with the SKIM window");
    kernel_smp_skim_step.dependOn(&b.addInstallArtifact(kernel_smp_skim, .{}).step);
    b.getInstallStep().dependOn(kernel_smp_skim_step);
    const ksmpskim32 = b.addRunArtifact(elf32);
    ksmpskim32.addArtifactArg(kernel_smp_skim);
    const kernel_smp_skim32 = ksmpskim32.addOutputFileArg("zel4-kernel-smp-skim32.elf");
    b.getInstallStep().dependOn(&b.addInstallBinFile(kernel_smp_skim32, "zel4-kernel-smp-skim32.elf").step);

    // Multiboot 1 loaders take an ELF32 image.
    const k32 = b.addRunArtifact(elf32);
    k32.addArtifactArg(kernel);
    const kernel32 = k32.addOutputFileArg("zel4-kernel32.elf");
    b.getInstallStep().dependOn(&b.addInstallBinFile(kernel32, "zel4-kernel32.elf").step);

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

    // The SMP configuration's reference (M8): .ref/build-smp, with its
    // generator oracles in .ref/oracle-smp.
    const ref_smp_build = b.addSystemCommand(&.{ "sh", "tools/ref/build.sh", sel4_src, ".ref", "smp" });
    ref_smp_build.has_side_effects = true;
    b.step("ref-smp", "Build the upstream C seL4 kernel in the SMP configuration (M8)").dependOn(&ref_smp_build.step);
    const ref_smp_k32 = b.addRunArtifact(elf32);
    ref_smp_k32.step.dependOn(&ref_smp_build.step);
    ref_smp_k32.addFileArg(b.path(".ref/build-smp/kernel.elf"));
    const ref_smp_kernel32 = ref_smp_k32.addOutputFileArg("ref-smp-kernel32.elf");

    // The IOMMU configuration's reference (M9): .ref/build-iommu, with its
    // generator oracles in .ref/oracle-iommu.
    const ref_iommu_build = b.addSystemCommand(&.{ "sh", "tools/ref/build.sh", sel4_src, ".ref", "iommu" });
    ref_iommu_build.has_side_effects = true;
    b.step("ref-iommu", "Build the upstream C seL4 kernel in the IOMMU configuration (M9)").dependOn(&ref_iommu_build.step);
    const ref_iommu_k32 = b.addRunArtifact(elf32);
    ref_iommu_k32.step.dependOn(&ref_iommu_build.step);
    ref_iommu_k32.addFileArg(b.path(".ref/build-iommu/kernel.elf"));
    const ref_iommu_kernel32 = ref_iommu_k32.addOutputFileArg("ref-iommu-kernel32.elf");

    // The SKIM window's reference: .ref/build-skim, with its generator
    // oracles in .ref/oracle-skim.
    const ref_skim_build = b.addSystemCommand(&.{ "sh", "tools/ref/build.sh", sel4_src, ".ref", "skim" });
    ref_skim_build.has_side_effects = true;
    b.step("ref-skim", "Build the upstream C seL4 kernel with the SKIM window").dependOn(&ref_skim_build.step);
    const ref_skim_k32 = b.addRunArtifact(elf32);
    ref_skim_k32.step.dependOn(&ref_skim_build.step);
    ref_skim_k32.addFileArg(b.path(".ref/build-skim/kernel.elf"));
    const ref_skim_kernel32 = ref_skim_k32.addOutputFileArg("ref-skim-kernel32.elf");
    // And the SMP configuration's with the SKIM window: .ref/build-smp-skim,
    // oracles in .ref/oracle-smp-skim.
    const ref_smp_skim_build = b.addSystemCommand(&.{ "sh", "tools/ref/build.sh", sel4_src, ".ref", "smp-skim" });
    ref_smp_skim_build.has_side_effects = true;
    // Both write the Python venv the first time.
    ref_smp_skim_build.step.dependOn(&ref_skim_build.step);
    b.step("ref-smp-skim", "Build the upstream C seL4 kernel in the SMP configuration with the SKIM window").dependOn(&ref_smp_skim_build.step);
    const ref_smp_skim_k32 = b.addRunArtifact(elf32);
    ref_smp_skim_k32.step.dependOn(&ref_smp_skim_build.step);
    ref_smp_skim_k32.addFileArg(b.path(".ref/build-smp-skim/kernel.elf"));
    const ref_smp_skim_kernel32 = ref_smp_skim_k32.addOutputFileArg("ref-smp-skim-kernel32.elf");

    // The reference without CONFIG_DEBUG_BUILD, with the fastpath off and on
    // (.ref/build-bench, .ref/build-bench-fastpath): the IPC benchmark's, and
    // what the release configuration is checked against.
    var ref_bench_builds: [2]*std.Build.Step.Run = undefined;
    for ([_][]const u8{ "bench", "bench-fastpath" }, 0..) |variant, i| {
        ref_bench_builds[i] = b.addSystemCommand(&.{ "sh", "tools/ref/build.sh", sel4_src, ".ref", variant });
        ref_bench_builds[i].has_side_effects = true;
    }

    // What the generator checks compare each configuration with.
    const GenCheck = struct { tag: []const u8, suffix: []const u8, c: *const Configured, ref: []const u8, oracle: []const u8, ref_step: *std.Build.Step };
    const gen_checks = [_]GenCheck{
        .{ .tag = "", .suffix = "", .c = &up, .ref = ".ref/build", .oracle = ".ref/oracle", .ref_step = &ref_build.step },
        .{ .tag = " smp", .suffix = "-smp", .c = &smp, .ref = ".ref/build-smp", .oracle = ".ref/oracle-smp", .ref_step = &ref_smp_build.step },
        .{ .tag = " iommu", .suffix = "-iommu", .c = &iommu, .ref = ".ref/build-iommu", .oracle = ".ref/oracle-iommu", .ref_step = &ref_iommu_build.step },
    };

    // ---- QEMU -------------------------------------------------------------
    const qemu_ref = b.addSystemCommand(&.{"qemu-system-x86_64"});
    qemu_ref.addArgs(&qemuArgs(qemu_cpu, kvm));
    qemu_ref.addArg("-kernel");
    qemu_ref.addFileArg(ref_kernel32);
    qemu_ref.addArg("-initrd");
    qemu_ref.addArtifactArg(stub);
    qemu_ref.stdio = .inherit;
    b.step("qemu-ref", "Boot the reference kernel with the stub root task in QEMU").dependOn(&qemu_ref.step);

    const qemu_kernel = b.addSystemCommand(&.{"qemu-system-x86_64"});
    qemu_kernel.addArgs(&qemuArgs(qemu_cpu, kvm));
    qemu_kernel.addArg("-kernel");
    qemu_kernel.addFileArg(kernel32);
    qemu_kernel.addArg("-initrd");
    qemu_kernel.addArtifactArg(stub);
    qemu_kernel.stdio = .inherit;
    b.step("qemu", "Boot zeL4 with the stub root task in QEMU").dependOn(&qemu_kernel.step);

    // One model per vendor and generation at or above the baseline. QEMU's
    // Skylake-Client model omits 1 GiB pages, which real Skylake parts have.
    const cpus = [_][]const u8{ "EPYC", "EPYC-Rome", "Skylake-Client,+pdpe1gb", "Skylake-Server" };

    // Each root task and the markers it prints when it has run correctly.
    // On zeL4, bidump must also have been interrupted by the timer, and tests
    // must have taken both halves of the IPC fastpath: zeL4's halt report says
    // so after upstream's output.
    const checks = [_]struct { task: *std.Build.Step.Compile, markers: []const []const u8, zel4_markers: []const []const u8 }{
        .{ .task = stub, .markers = &.{"ZEL4-STUB-OK"}, .zel4_markers = &.{"ZEL4-STUB-OK"} },
        .{ .task = bidump, .markers = &.{"ZEL4-PREEMPT-OK"}, .zel4_markers = &.{ "ZEL4-PREEMPT-OK", "ZEL4-USER-TICKS-OK" } },
        .{ .task = tests, .markers = &.{"ZEL4-TESTS-OK"}, .zel4_markers = &.{ "ZEL4-TESTS-OK", "ZEL4-FASTPATH-OK" } },
        .{ .task = hello, .markers = &.{"ZEL4-HELLO-OK"}, .zel4_markers = &.{"ZEL4-HELLO-OK"} },
        // M10: the typed libsel4 layer.
        .{ .task = caps_task, .markers = &.{"ZEL4-CAPS-OK"}, .zel4_markers = &.{"ZEL4-CAPS-OK"} },
        // M10: the allocators (user/mem).
        .{ .task = alloc_task, .markers = &.{"ZEL4-ALLOC-OK"}, .zel4_markers = &.{"ZEL4-ALLOC-OK"} },
        // M10: processes (user/proc).
        .{ .task = up.spawn, .markers = &.{"ZEL4-SPAWN-OK"}, .zel4_markers = &.{"ZEL4-SPAWN-OK"} },
        // M11: device memory (user/mem), ACPI tables (user/acpi) and PCI
        // functions (user/pci).
        .{ .task = up.devices, .markers = &.{"ZEL4-DEVICES-OK"}, .zel4_markers = &.{"ZEL4-DEVICES-OK"} },
        // What of the kernel a user address space maps: all of it (present,
        // supervisor-only) without the SKIM window; the SKIM steps look for
        // what is missing with it.
        .{ .task = kwindow_task, .markers = &.{ "ZEL4-KWIN-OK", kwin_present }, .zel4_markers = &.{ "ZEL4-KWIN-OK", kwin_present } },
    };

    const test_kernel = b.step("test-kernel", "Boot zeL4 headless with each root task on each baseline CPU model");
    for (cpus) |cpu| for (checks) |c| {
        test_kernel.dependOn(qemuCheck(b, qemu_check, cpu, kvm, kernel32, c.task, c.zel4_markers, &.{}));
    };

    const test_ref = b.step("test-ref", "Boot the reference kernel headless with each root task");
    for (checks) |c| test_ref.dependOn(qemuCheck(b, qemu_check, qemu_cpu, kvm, ref_kernel32, c.task, c.markers, &.{}));

    const test_ref_cpus = b.step("test-ref-cpus", "Boot the reference kernel with each root task on each baseline CPU model");
    for (cpus) |cpu| for (checks) |c| {
        test_ref_cpus.dependOn(qemuCheck(b, qemu_check, cpu, kvm, ref_kernel32, c.task, c.markers, &.{}));
    };

    // M8: the SMP configuration's root tasks on the SMP reference with four
    // cores, and with two and eight (below and above its node limit).
    const test_ref_smp = b.step("test-ref-smp", "Boot the SMP reference kernel with each SMP root task on each baseline CPU model, -smp 2, 4 and 8 (M8)");
    {
        const smp_tasks = [_]*std.Build.Step.Compile{ smp.stub, smp.bidump, smp.tests, smp.hello, smp.caps, smp.alloc, smp.spawn, smp.devices, smp.kwindow };
        for (cpus) |cpu| for (checks, smp_tasks) |c, task| for ([_][]const u8{ "2", "4", "8" }) |n| {
            test_ref_smp.dependOn(qemuCheck(b, qemu_check, cpu, kvm, ref_smp_kernel32, task, c.markers, &.{ "-smp", n }));
        };
        // An interrupt to each core (M12).
        for (cpus) |cpu| for ([_][]const u8{ "2", "4", "8" }) |n| {
            test_ref_smp.dependOn(qemuCheck(b, qemu_check, cpu, kvm, ref_smp_kernel32, smp.devices, &.{ "ZEL4-DEVICES-OK", "ZEL4-EDU-OK", "ZEL4-MSI-OK", "ZEL4-DMAMEM-OK", "ZEL4-MSIX-OK", "ZEL4-E1000E-OK" }, &(.{ "-smp", n } ++ edu_devices ++ msix_devices)));
        };
    }

    // M9: the IOMMU configuration's root tasks on its reference, without an
    // IOMMU and with QEMU's VT-d (no interrupt remapping, which the kernel
    // does not use).
    const test_ref_iommu = b.step("test-ref-iommu", "Boot the IOMMU reference kernel with each IOMMU-configuration root task on each baseline CPU model, with and without QEMU's intel-iommu (M9)");
    {
        const iommu_tasks = [_]*std.Build.Step.Compile{ iommu.stub, iommu.bidump, iommu.tests, iommu.hello, iommu.caps, iommu.alloc, iommu.spawn, iommu.devices, iommu.kwindow };
        for (cpus) |cpu| for (checks, iommu_tasks) |c, task| {
            test_ref_iommu.dependOn(qemuCheck(b, qemu_check, cpu, kvm, ref_iommu_kernel32, task, c.markers, &.{}));
            test_ref_iommu.dependOn(qemuCheck(b, qemu_check, cpu, kvm, ref_iommu_kernel32, task, c.markers, &.{ "-device", "intel-iommu,intremap=off" }));
        };
        for (cpus) |cpu| test_ref_iommu.dependOn(qemuCheck(b, qemu_check, cpu, kvm, ref_iommu_kernel32, iommu.dma.?, &.{"ZEL4-DMA-OK"}, &(.{ "-device", "intel-iommu,intremap=off" } ++ edu_devices)));
        for (cpus) |cpu| test_ref_iommu.dependOn(qemuCheck(b, qemu_check, cpu, kvm, ref_iommu_kernel32, iommu.devices, &.{ "ZEL4-DEVICES-OK", "ZEL4-EDU-OK", "ZEL4-MSI-OK", "ZEL4-DMAMEM-OK", "ZEL4-MSIX-OK", "ZEL4-E1000E-OK" }, &(.{ "-device", "intel-iommu,intremap=off" } ++ edu_devices ++ msix_devices)));
        // One edu behind a PCI bridge, whose DMA comes from another address (M13).
        for (cpus) |cpu| test_ref_iommu.dependOn(qemuCheck(b, qemu_check, cpu, kvm, ref_iommu_kernel32, iommu.devices, &.{ "ZEL4-DEVICES-OK", "ZEL4-RESET-OK", "ZEL4-EDU-OK", "ZEL4-MSI-OK", "ZEL4-DMAMEM-OK", "ZEL4-MSIX-OK", "ZEL4-E1000E-OK" }, &(.{ "-device", "intel-iommu,intremap=off" } ++ pci_devices)));
        for (cpus) |cpu| test_ref_iommu.dependOn(qemuCheck(b, qemu_check, cpu, kvm, ref_iommu_kernel32, iommu.hda.?, &.{"ZEL4-HDA-OK"}, &(.{ "-device", "intel-iommu,intremap=off" } ++ hda_devices)));
    }

    // ---- reference comparisons (need `zig build ref`, run as a dependency) ---
    const test_bfgen = b.step("test-bfgen", "Check bfgen against upstream bitfield_gen.py on random inputs");
    for (gen_checks) |gk| for (zconfig.bitfields) |bf| {
        for (bf.oracles) |oracle| {
            const run = bfgenRun(b, bfgen, gk.c.defines, bf);
            run.step.dependOn(gk.ref_step);
            run.setName(b.fmt("bfgen {s} vs {s}{s}", .{ bf.name, oracle, gk.tag }));
            const gen_zig = run.addPrefixedOutputFileArg("-o", b.fmt("{s}.zig", .{bf.name}));
            run.addArg("--check-pbf");
            run.addFileArg(b.path(b.fmt("{s}/{s}.pbf", .{ gk.oracle, oracle })));
            run.addArg("--oracle-header");
            run.addFileArg(b.path(b.fmt("{s}/{s}_gen.h", .{ gk.oracle, oracle })));
            const test_zig = run.addPrefixedOutputFileArg("--difftest=", b.fmt("{s}_test.zig", .{oracle}));

            const tc = b.addTranslateC(.{
                .root_source_file = b.path(b.fmt("{s}/{s}_gen.h", .{ gk.oracle, oracle })),
                .target = host,
                .optimize = .Debug,
            });
            tc.step.dependOn(gk.ref_step);
            tc.addIncludePath(b.path("tools/bfgen/shim"));

            const t = b.addTest(.{
                .name = b.fmt("bfgen-{s}{s}", .{ oracle, gk.suffix }),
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
    };

    // The release configuration has no bitfield oracles (the build is not
    // the unpatched one's), only its generated headers and its config.
    const IdlCheck = struct { tag: []const u8, suffix: []const u8, defines: []const []const u8, kconfig: zconfig.Config, ref: []const u8, ref_step: *std.Build.Step };
    var idl_checks: [gen_checks.len + 3]IdlCheck = undefined;
    for (gen_checks, 0..) |gk, i| idl_checks[i] = .{ .tag = gk.tag, .suffix = gk.suffix, .defines = gk.c.defines, .kconfig = gk.c.kconfig, .ref = gk.ref, .ref_step = gk.ref_step };
    idl_checks[gen_checks.len] = .{ .tag = " release", .suffix = "-release", .defines = release.defines, .kconfig = zconfig.release, .ref = ".ref/build-bench-fastpath", .ref_step = &ref_bench_builds[1].step };
    idl_checks[gen_checks.len + 1] = .{ .tag = " skim", .suffix = "-skim", .defines = zconfig.skim.defines(b.allocator) catch @panic("OOM"), .kconfig = zconfig.skim, .ref = ".ref/build-skim", .ref_step = &ref_skim_build.step };
    idl_checks[gen_checks.len + 2] = .{ .tag = " smp-skim", .suffix = "-smp-skim", .defines = zconfig.smp_skim.defines(b.allocator) catch @panic("OOM"), .kconfig = zconfig.smp_skim, .ref = ".ref/build-smp-skim", .ref_step = &ref_smp_skim_build.step };
    const test_idlgen = b.step("test-idlgen", "Check idlgen against upstream's generated syscall and invocation headers");
    for (idl_checks) |gk| {
        const run = idlgenRun(b, idlgen, gk.defines);
        const gen_zig = run.addPrefixedOutputFileArg("-o", "api.zig");
        const test_zig = run.addPrefixedOutputFileArg("--difftest=", "api_test.zig");
        const tc = b.addTranslateC(.{
            .root_source_file = b.path("tools/idlgen/shim/oracle.h"),
            .target = host,
            .optimize = .Debug,
        });
        tc.step.dependOn(gk.ref_step);
        tc.addIncludePath(b.path(b.fmt("{s}/gen_config", .{gk.ref})));
        tc.addIncludePath(b.path(b.fmt("{s}/gen_headers", .{gk.ref})));
        const t = b.addTest(.{
            .name = b.fmt("idlgen{s}", .{gk.suffix}),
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
    for (idl_checks) |gk| {
        const cc = b.addRunArtifact(config_check);
        cc.setName(b.fmt("config-check{s}", .{gk.tag}));
        cc.step.dependOn(gk.ref_step);
        cc.addFileArg(b.path(b.fmt("{s}/gen_config/kernel/gen_config.json", .{gk.ref})));
        cc.addArgs(gk.kconfig.checkPairs(b.allocator) catch @panic("OOM"));
        test_config.dependOn(&cc.step);
    }

    // Boot both kernels with the same QEMU command and each root task, and
    // compare their output from the first boot message to the halt report.
    const test_bootlog = b.step("test-bootlog", "Compare zeL4's output with the reference kernel's, boot log to halt");
    for (checks) |c| {
        const end_marker = "Kernel entry via";
        var logs: [2]std.Build.LazyPath = undefined;
        for ([_]std.Build.LazyPath{ ref_kernel32, kernel32 }, 0..) |k, i| {
            const run = b.addRunArtifact(qemu_check);
            run.setName(b.fmt("{s} log {s}", .{ c.task.name, if (i == 0) "reference" else "zeL4" }));
            // The halt report's last line has no newline: give it time to arrive.
            run.addArgs(&.{ "--expect", end_marker, "--timeout", "120", "--linger-ms", "500" });
            // Distinct names: runs with side effects share one output
            // directory, so a shared name would make both logs one file.
            logs[i] = run.addPrefixedOutputFileArg("--save=", b.fmt("{s}-{s}.log", .{ c.task.name, if (i == 0) "ref" else "zel4" }));
            run.addArgs(&.{ "--", "qemu-system-x86_64" });
            run.addArgs(&qemuArgs(qemu_cpu, kvm));
            run.addArg("-kernel");
            run.addFileArg(k);
            run.addArg("-initrd");
            run.addArtifactArg(c.task);
            run.has_side_effects = true;
        }
        const diff = b.addRunArtifact(bootlog_diff);
        diff.setName(b.fmt("bootlog-diff {s}", .{c.task.name}));
        diff.addArg(end_marker);
        diff.addFileArg(logs[0]);
        diff.addFileArg(logs[1]);
        diff.has_side_effects = true;
        test_bootlog.dependOn(&diff.step);
    }

    // The SKIM window (one core): the root tasks on its reference and on
    // zeL4's SKIM kernel, on each CPU model, and the two compared boot to
    // halt. And the Intel parts that need it: QEMU's Skylake with
    // IA32_ARCH_CAPABILITIES and RDCL_NO clear, as the i5-6300U (KVM only:
    // the emulator does not offer the MSR). The kernels without the window
    // must stop there, as upstream does; with it they must run.
    const test_ref_skim = b.step("test-ref-skim", "Boot the SKIM-window reference kernel with each root task on each baseline CPU model");
    const test_kernel_skim = b.step("test-kernel-skim", "Boot zeL4's SKIM-window kernel with each root task on each baseline CPU model");
    const kwin_skim_markers: []const []const u8 = &.{ "ZEL4-KWIN-OK", kwin_absent, kwin_idt };
    for (cpus) |cpu| for (checks) |c| {
        const is_kwin = c.task == kwindow_task;
        test_ref_skim.dependOn(qemuCheck(b, qemu_check, cpu, kvm, ref_skim_kernel32, c.task, if (is_kwin) kwin_skim_markers else c.markers, &.{}));
        test_kernel_skim.dependOn(qemuCheck(b, qemu_check, cpu, kvm, kernel_skim32, c.task, if (is_kwin) kwin_skim_markers else c.zel4_markers, &.{}));
    };
    const test_bootlog_skim = b.step("test-bootlog-skim", "Compare zeL4's SKIM-window kernel with the SKIM-window reference, boot log to halt");
    for (checks) |c| {
        const end_marker = "Kernel entry via";
        var logs: [2]std.Build.LazyPath = undefined;
        for ([_]std.Build.LazyPath{ ref_skim_kernel32, kernel_skim32 }, 0..) |k, i| {
            const run = b.addRunArtifact(qemu_check);
            run.setName(b.fmt("{s} skim log {s}", .{ c.task.name, if (i == 0) "reference" else "zeL4" }));
            run.addArgs(&.{ "--expect", end_marker, "--timeout", "120", "--linger-ms", "500" });
            logs[i] = run.addPrefixedOutputFileArg("--save=", b.fmt("{s}-skim-{s}.log", .{ c.task.name, if (i == 0) "ref" else "zel4" }));
            run.addArgs(&.{ "--", "qemu-system-x86_64" });
            run.addArgs(&qemuArgs(qemu_cpu, kvm));
            run.addArg("-kernel");
            run.addFileArg(k);
            run.addArg("-initrd");
            run.addArtifactArg(c.task);
            run.has_side_effects = true;
        }
        const diff = b.addRunArtifact(bootlog_diff);
        diff.setName(b.fmt("bootlog-diff skim {s}", .{c.task.name}));
        diff.addArg(end_marker);
        diff.addFileArg(logs[0]);
        diff.addFileArg(logs[1]);
        diff.has_side_effects = true;
        test_bootlog_skim.dependOn(&diff.step);
    }
    // KVM only (the emulator does not offer IA32_ARCH_CAPABILITIES): on
    // QEMU's Skylake reporting Meltdown, and on it reporting RDCL_NO, where
    // a kernel with the window says it is not needed.
    if (kvm) for ([_]struct { name: []const u8, cpu: []const u8, marker: []const u8 }{
        .{ .name = "meltdown", .cpu = "Skylake-Client,+pdpe1gb,+arch-capabilities,-rdctl-no,vendor=GenuineIntel", .marker = "Kernel entry via" },
        .{ .name = "rdcl-no", .cpu = "Skylake-Client,+pdpe1gb,+arch-capabilities,+rdctl-no,vendor=GenuineIntel", .marker = "Performance is needlessly being impacted, consider disabling." },
    }) |v| {
        const end_marker = "Kernel entry via";
        var logs: [2]std.Build.LazyPath = undefined;
        for ([_]std.Build.LazyPath{ ref_skim_kernel32, kernel_skim32 }, 0..) |k, i| {
            const run = b.addRunArtifact(qemu_check);
            run.setName(b.fmt("stub skim {s} log {s}", .{ v.name, if (i == 0) "reference" else "zeL4" }));
            run.addArgs(&.{ "--expect", v.marker, "--expect", end_marker, "--timeout", "120", "--linger-ms", "500" });
            logs[i] = run.addPrefixedOutputFileArg("--save=", b.fmt("stub-skim-{s}-{s}.log", .{ v.name, if (i == 0) "ref" else "zel4" }));
            run.addArgs(&.{ "--", "qemu-system-x86_64" });
            run.addArgs(&qemuArgs(v.cpu, kvm));
            run.addArg("-kernel");
            run.addFileArg(k);
            run.addArg("-initrd");
            run.addArtifactArg(stub);
            run.has_side_effects = true;
        }
        const diff = b.addRunArtifact(bootlog_diff);
        diff.setName(b.fmt("bootlog-diff skim {s} stub", .{v.name}));
        diff.addArg(end_marker);
        diff.addFileArg(logs[0]);
        diff.addFileArg(logs[1]);
        diff.has_side_effects = true;
        test_bootlog_skim.dependOn(&diff.step);
    };
    if (kvm) {
        const meltdown_cpu = "Skylake-Client,+pdpe1gb,+arch-capabilities,-rdctl-no,vendor=GenuineIntel";
        const stop = "yet SKIM window is *not* enabled. Please re-build with SKIM window enabled.";
        for ([_]std.Build.LazyPath{ ref_kernel32, kernel32 }) |k| test_kernel_skim.dependOn(qemuCheck(b, qemu_check, meltdown_cpu, kvm, k, stub, &.{stop}, &.{}));
        for (checks) |c| {
            const is_kwin = c.task == kwindow_task;
            test_ref_skim.dependOn(qemuCheck(b, qemu_check, meltdown_cpu, kvm, ref_skim_kernel32, c.task, if (is_kwin) kwin_skim_markers else c.markers, &.{}));
            test_kernel_skim.dependOn(qemuCheck(b, qemu_check, meltdown_cpu, kvm, kernel_skim32, c.task, if (is_kwin) kwin_skim_markers else c.zel4_markers, &.{}));
        }
    }

    // The SMP configuration with the SKIM window, in the same steps: each SMP
    // root task on both kernels at -smp 2, 4 and 8, and (KVM) on the Meltdown
    // CPU at -smp 4, where the SMP kernels without the window stop; and the
    // boot logs compared at -smp 1, 2, 4 and 8.
    {
        const smp_tasks = [_]*std.Build.Step.Compile{ smp.stub, smp.bidump, smp.tests, smp.hello, smp.caps, smp.alloc, smp.spawn, smp.devices, smp.kwindow };
        const meltdown_cpu = "Skylake-Client,+pdpe1gb,+arch-capabilities,-rdctl-no,vendor=GenuineIntel";
        for (checks, smp_tasks) |c, task| {
            const is_kwin = c.task == kwindow_task;
            for (cpus) |cpu| for ([_][]const u8{ "2", "4", "8" }) |n| {
                test_ref_skim.dependOn(qemuCheck(b, qemu_check, cpu, kvm, ref_smp_skim_kernel32, task, if (is_kwin) kwin_skim_markers else c.markers, &.{ "-smp", n }));
                test_kernel_skim.dependOn(qemuCheck(b, qemu_check, cpu, kvm, kernel_smp_skim32, task, if (is_kwin) kwin_skim_markers else c.zel4_markers, &.{ "-smp", n }));
            };
            if (kvm) {
                test_ref_skim.dependOn(qemuCheck(b, qemu_check, meltdown_cpu, kvm, ref_smp_skim_kernel32, task, if (is_kwin) kwin_skim_markers else c.markers, &.{ "-smp", "4" }));
                test_kernel_skim.dependOn(qemuCheck(b, qemu_check, meltdown_cpu, kvm, kernel_smp_skim32, task, if (is_kwin) kwin_skim_markers else c.zel4_markers, &.{ "-smp", "4" }));
            }
        }
        if (kvm) for ([_]std.Build.LazyPath{ ref_smp_kernel32, kernel_smp32 }) |k| test_kernel_skim.dependOn(qemuCheck(b, qemu_check, meltdown_cpu, kvm, k, smp.stub, &.{"yet SKIM window is *not* enabled. Please re-build with SKIM window enabled."}, &.{ "-smp", "4" }));
        for ([_][]const u8{ "1", "2", "4", "8" }) |n| for (smp_tasks) |task| {
            const end_marker = "Kernel entry via";
            var logs: [2]std.Build.LazyPath = undefined;
            for ([_]std.Build.LazyPath{ ref_smp_skim_kernel32, kernel_smp_skim32 }, 0..) |k, i| {
                const run = b.addRunArtifact(qemu_check);
                run.setName(b.fmt("{s} smp{s} skim log {s}", .{ task.name, n, if (i == 0) "reference" else "zeL4" }));
                run.addArgs(&.{ "--expect", end_marker, "--timeout", "120", "--linger-ms", "500" });
                logs[i] = run.addPrefixedOutputFileArg("--save=", b.fmt("{s}-smp{s}-skim-{s}.log", .{ task.name, n, if (i == 0) "ref" else "zel4" }));
                run.addArgs(&.{ "--", "qemu-system-x86_64" });
                run.addArgs(&qemuArgs(qemu_cpu, kvm));
                run.addArgs(&.{ "-smp", n });
                run.addArg("-kernel");
                run.addFileArg(k);
                run.addArg("-initrd");
                run.addArtifactArg(task);
                run.has_side_effects = true;
            }
            const diff = b.addRunArtifact(bootlog_diff);
            diff.setName(b.fmt("bootlog-diff smp{s} skim {s}", .{ n, task.name }));
            diff.addArg(end_marker);
            diff.addFileArg(logs[0]);
            diff.addFileArg(logs[1]);
            diff.has_side_effects = true;
            test_bootlog_skim.dependOn(&diff.step);
        };
    }

    // M8: the SMP configuration, zeL4 against the SMP reference, boot to
    // halt: on one CPU, and on two, four and eight (below, at and above the
    // node limit).
    const test_bootlog_smp1 = b.step("test-bootlog-smp1", "Compare zeL4's SMP kernel with the SMP reference on one CPU, boot log to halt (M8)");
    const test_bootlog_smp = b.step("test-bootlog-smp", "Compare zeL4's SMP kernel with the SMP reference, boot log to halt, -smp 1, 2, 4 and 8 (M8)");
    test_bootlog_smp.dependOn(test_bootlog_smp1);
    for ([_][]const u8{ "1", "2", "4", "8" }) |n| {
        // The last one again, with devices to interrupt each core (M12).
        for ([_]*std.Build.Step.Compile{ smp.stub, smp.bidump, smp.tests, smp.hello, smp.caps, smp.alloc, smp.spawn, smp.kwindow, smp.devices, smp.devices }, 0..) |task, at| {
            const with = at == 9;
            const name = if (with) b.fmt("{s}-pci", .{task.name}) else task.name;
            const end_marker = "Kernel entry via";
            var logs: [2]std.Build.LazyPath = undefined;
            for ([_]std.Build.LazyPath{ ref_smp_kernel32, kernel_smp32 }, 0..) |k, i| {
                const run = b.addRunArtifact(qemu_check);
                run.setName(b.fmt("{s} smp{s} log {s}", .{ name, n, if (i == 0) "reference" else "zeL4" }));
                run.addArgs(&.{ "--expect", end_marker, "--timeout", "120", "--linger-ms", "500" });
                logs[i] = run.addPrefixedOutputFileArg("--save=", b.fmt("{s}-smp{s}-{s}.log", .{ name, n, if (i == 0) "ref" else "zel4" }));
                run.addArgs(&.{ "--", "qemu-system-x86_64" });
                run.addArgs(&qemuArgs(qemu_cpu, kvm));
                run.addArgs(&.{ "-smp", n });
                if (with) run.addArgs(&(edu_devices ++ msix_devices));
                run.addArg("-kernel");
                run.addFileArg(k);
                run.addArg("-initrd");
                run.addArtifactArg(task);
                run.has_side_effects = true;
            }
            const diff = b.addRunArtifact(bootlog_diff);
            diff.setName(b.fmt("bootlog-diff smp{s} {s}", .{ n, name }));
            diff.addArg(end_marker);
            diff.addFileArg(logs[0]);
            diff.addFileArg(logs[1]);
            diff.has_side_effects = true;
            (if (std.mem.eql(u8, n, "1")) test_bootlog_smp1 else test_bootlog_smp).dependOn(&diff.step);
        }
    }

    // M9: the IOMMU configuration, zeL4 against the IOMMU reference, boot to
    // halt. Every root task without an IOMMU and with QEMU's intel-iommu;
    // then bidump (which prints the bootinfo, untypeds included) with other
    // CPU models, other intel-iommu settings, amd-iommu with the IOMMU
    // disabled, and a second DMAR table (tools/dmar) with reserved regions or
    // with entries the kernels refuse; and tests with 39-bit I/O addresses and
    // with reserved regions; and dma, which has two of QEMU's edu devices do
    // DMA. Two cases stop the boot: their logs are compared up to the reason.
    // M14: user/disk on QEMU's virtio-blk, on every configuration: both
    // kernels, whose output must be the same, on each CPU model, and zeL4 with
    // amd-iommu. The image is written by tools/diskimg, and QEMU keeps what is
    // written to it for itself (snapshot=on), so that runs can share it.
    const test_disk = b.step("test-disk", "The disk drivers (user/disk) on QEMU's disks, on both kernels in each configuration (M14)");
    const disk_image = blk: {
        const diskimg = b.addExecutable(.{
            .name = "diskimg",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tools/diskimg/main.zig"),
                .target = host,
                .optimize = .Debug,
                .imports = &.{.{ .name = "pattern", .module = b.createModule(.{ .root_source_file = b.path("user/disk/pattern.zig") }) }},
            }),
        });
        break :blk b.addRunArtifact(diskimg).addOutputFileArg("disk.img");
    };
    // M22: one with partitions, and files in them.
    const files_image = blk: {
        const filesimg = b.addExecutable(.{
            .name = "filesimg",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tools/diskimg/files.zig"),
                .target = host,
                .optimize = .Debug,
                .imports = &.{
                    .{ .name = "content", .module = b.createModule(.{ .root_source_file = b.path("user/fat/content.zig") }) },
                    .{ .name = "fat_name", .module = b.createModule(.{ .root_source_file = b.path("user/fat/name.zig") }) },
                },
            }),
        });
        break :blk b.addRunArtifact(filesimg).addOutputFileArg("files.img");
    };
    {
        const DiskCase = struct {
            name: []const u8,
            task: *std.Build.Step.Compile,
            /// Null: only zeL4 runs it.
            ref: ?std.Build.LazyPath,
            zel4: std.Build.LazyPath,
            args: []const []const u8 = &.{},
            platform: bool = false,
        };
        const halt = "Kernel entry via";
        for ([_]DiskCase{
            .{ .name = "plain", .task = up.disk, .ref = ref_kernel32, .zel4 = kernel32 },
            .{ .name = "skim", .task = up.disk, .ref = ref_skim_kernel32, .zel4 = kernel_skim32 },
            .{ .name = "smp", .task = smp.disk, .ref = ref_smp_kernel32, .zel4 = kernel_smp32, .args = &.{ "-smp", "4" } },
            .{ .name = "no-iommu", .task = iommu.disk, .ref = ref_iommu_kernel32, .zel4 = kernel_iommu32 },
            .{ .name = "vtd", .task = iommu.disk, .ref = ref_iommu_kernel32, .zel4 = kernel_iommu32, .args = &.{ "-device", "intel-iommu,intremap=off" }, .platform = true },
            .{ .name = "amd", .task = iommu.disk, .ref = null, .zel4 = kernel_iommu32, .args = &.{ "-device", "amd-iommu,dma-remap=on,intremap=off" }, .platform = true },
        }) |c| for (cpus) |cpu| {
            var logs: [2]std.Build.LazyPath = undefined;
            for ([_]?std.Build.LazyPath{ c.ref, c.zel4 }, [_][]const u8{ "ref", "zel4" }, 0..) |maybe, which, i| {
                const k = maybe orelse continue;
                const run = b.addRunArtifact(qemu_check);
                run.setName(b.fmt("disk {s} {s} {s}{s}", .{ c.name, cpu, which, if (kvm) " (kvm)" else "" }));
                run.addArgs(&.{ "--expect", "ZEL4-DISK-OK", "--expect", halt, "--timeout", "120", "--linger-ms", "500" });
                logs[i] = run.addPrefixedOutputFileArg("--save=", b.fmt("disk-{s}-{s}-{s}.log", .{ c.name, cpu, which }));
                run.addArgs(&.{ "--", "qemu-system-x86_64" });
                run.addArgs(&qemuArgs(cpu, kvm));
                run.addArgs(c.args);
                addDisks(run, disk_image, c.platform);
                run.addArg("-kernel");
                run.addFileArg(k);
                run.addArg("-initrd");
                run.addArtifactArg(c.task);
                run.has_side_effects = true;
                test_disk.dependOn(&run.step);
            }
            if (c.ref == null) continue;
            const diff = b.addRunArtifact(bootlog_diff);
            diff.setName(b.fmt("bootlog-diff disk {s} {s}", .{ c.name, cpu }));
            diff.addArg(halt);
            diff.addFileArg(logs[0]);
            diff.addFileArg(logs[1]);
            diff.has_side_effects = true;
            test_disk.dependOn(&diff.step);
        };
    }

    // M14: user/net on two of QEMU's e1000e, on one hub with nobody else.
    const test_net = b.step("test-net", "Two network cards' drivers (user/net) on QEMU's e1000e, on both kernels in each configuration (M14)");
    {
        const NetCase = struct {
            name: []const u8,
            task: *std.Build.Step.Compile,
            /// Null: only zeL4 runs it.
            ref: ?std.Build.LazyPath,
            zel4: std.Build.LazyPath,
            args: []const []const u8 = &.{},
        };
        const halt = "Kernel entry via";
        for ([_]NetCase{
            .{ .name = "plain", .task = up.net, .ref = ref_kernel32, .zel4 = kernel32 },
            .{ .name = "skim", .task = up.net, .ref = ref_skim_kernel32, .zel4 = kernel_skim32 },
            .{ .name = "smp", .task = smp.net, .ref = ref_smp_kernel32, .zel4 = kernel_smp32, .args = &.{ "-smp", "4" } },
            .{ .name = "no-iommu", .task = iommu.net, .ref = ref_iommu_kernel32, .zel4 = kernel_iommu32 },
            .{ .name = "vtd", .task = iommu.net, .ref = ref_iommu_kernel32, .zel4 = kernel_iommu32, .args = &.{ "-device", "intel-iommu,intremap=off" } },
            .{ .name = "amd", .task = iommu.net, .ref = null, .zel4 = kernel_iommu32, .args = &.{ "-device", "amd-iommu,dma-remap=on,intremap=off" } },
        }) |c| for (cpus) |cpu| {
            var logs: [2]std.Build.LazyPath = undefined;
            for ([_]?std.Build.LazyPath{ c.ref, c.zel4 }, [_][]const u8{ "ref", "zel4" }, 0..) |maybe, which, i| {
                const k = maybe orelse continue;
                const run = b.addRunArtifact(qemu_check);
                run.setName(b.fmt("net {s} {s} {s}{s}", .{ c.name, cpu, which, if (kvm) " (kvm)" else "" }));
                run.addArgs(&.{ "--expect", "ZEL4-NET-OK", "--expect", halt, "--timeout", "120", "--linger-ms", "500" });
                logs[i] = run.addPrefixedOutputFileArg("--save=", b.fmt("net-{s}-{s}-{s}.log", .{ c.name, cpu, which }));
                run.addArgs(&.{ "--", "qemu-system-x86_64" });
                run.addArgs(&qemuArgs(cpu, kvm));
                run.addArgs(c.args);
                run.addArgs(&.{
                    "-netdev", "hubport,id=h0,hubid=0",
                    "-netdev", "hubport,id=h1,hubid=0",
                    "-device", "e1000e,netdev=h0,mac=52:54:00:00:00:0a,addr=5.0,romfile=",
                    "-device", "e1000e,netdev=h1,mac=52:54:00:00:00:0b,addr=6.0,romfile=",
                });
                run.addArg("-kernel");
                run.addFileArg(k);
                run.addArg("-initrd");
                run.addArtifactArg(c.task);
                run.has_side_effects = true;
                test_net.dependOn(&run.step);
            }
            if (c.ref == null) continue;
            const diff = b.addRunArtifact(bootlog_diff);
            diff.setName(b.fmt("bootlog-diff net {s} {s}", .{ c.name, cpu }));
            diff.addArg(halt);
            diff.addFileArg(logs[0]);
            diff.addFileArg(logs[1]);
            diff.has_side_effects = true;
            test_net.dependOn(&diff.step);
        };
    }

    // M20: user/keyboard on QEMU's xHCI controllers; M21: user/init with the same.
    const test_keyboard = b.step("test-keyboard", "The USB controllers (user/xhci, by user/keyboard) of QEMU's machine, on both kernels in each configuration (M20)");
    const test_init = b.step("test-init", "The services that user/init starts, and a program that gets lines typed, on both kernels in each configuration (M21)");
    {
        const KeyboardCase = struct {
            name: []const u8,
            /// user/init, not user/keyboard.
            init: bool = false,
            task: *std.Build.Step.Compile,
            /// Null: only zeL4 runs it.
            ref: ?std.Build.LazyPath,
            zel4: std.Build.LazyPath,
            args: []const []const u8 = &.{},
            devices: []const []const u8 = &.{ "-device", "qemu-xhci,id=x0", "-device", "usb-kbd,bus=x0.0,port=1,usb_version=1", "-device", "usb-mouse,bus=x0.0,port=3" },
            /// The disks are to go by the IOMMU.
            platform: bool = false,
            says: []const []const u8 = &.{ "port 5: a device, 12 Mb/s", "USB controllers: 1, started: 1, ports with a device: 2, keyboards: 1", "keyboard 0627:0001 in port 5, 12 Mb/s, endpoint 0 of 8 bytes" },
        };
        // Two controllers, of two kinds and with the two kinds of interrupt, and one
        // device of each speed QEMU has. Each has a
        // keyboard; QEMU presses the one made last, which is the one found last.
        const two: []const []const u8 = &.{
            "-device", "qemu-xhci,id=x0,p2=3,p3=2",
            "-device", "usb-kbd,bus=x0.0,port=2,usb_version=1",
            "-device", "nec-usb-xhci,id=x1,msix=off,msi=on",
            "-device", "usb-kbd,bus=x1.0,port=2,usb_version=2",
            "-device", "usb-mouse,bus=x0.0,port=3,usb_version=1",
            "-drive",  "if=none,id=u0,driver=null-co,read-zeroes=on,size=1M",
            "-device", "usb-storage,bus=x0.0,port=1,drive=u0",
        };
        // Two keyboards among others, one of which has packets of 64 bytes at 12 Mb/s.
        const many: []const []const u8 = &.{
            "-device", "qemu-xhci,id=x0,p2=6,p3=0",
            "-device", "usb-ccid,bus=x0.0,port=1",
            "-device", "usb-kbd,bus=x0.0,port=2,usb_version=1",
            // The last one made is the one whose keys QEMU presses, and not the first one found.
            "-device", "usb-kbd,bus=x0.0,port=3",
            "-drive",  "if=none,id=u0,driver=null-co,read-zeroes=on,size=1M",
            "-device", "usb-storage,bus=x0.0,port=4,drive=u0",
            "-device", "usb-hub,bus=x0.0,port=5",
            "-device", "usb-tablet,bus=x0.0,port=6",
        };
        const init_says: []const []const u8 = &.{ "stopped and reset\r\nkeyboard 0:   started\r\nkeyboard 0:   commands", "keyboard 0:   port 5: a device, 12 Mb/s", "services for keyboard: 1", "time: an interrupt of the PIT: comes", "least priority runs\r\nfirst to wake\r\nsecond to wake\r\nthird to wake\r\nfourth to wake", "interrupts while nobody waits: 0", "nothing typed so far", "told again ten times, and its driver slept in between", "caps I have: 8", "> Hellx\r\n> Hello, ", "lines: 2", "virtio disk: started", "nvme disk: started", "with other drivers: 1; wrong: 0", "after a pause it is still the same: yes", "nvme disk: does not answer", "with other drivers: 2; wrong: 0", "virtio disk: there is another one\r\n> ", "nvme: it can't be read", "numbers: 3", "trial 3: given up", "trial 2, asked: there is none\r\ntrial 3, asked: there is none", "the time goes on\r\nand wakes who slept", "driver crashes\r\ninit: keyboard 0: crashed", "driver hangs\r\ninit: keyboard 0: does not answer", "files disk: started", "FAT32 in partition 1, 129022 clusters, clean", "a name of 255 bytes, 255", "in \"many\": 300", "big.bin: 1500000 bytes, wrong: 0", "write the disk: not allowed", "the file service is still the same: yes", "file services after the first: 2", "what the one before had open: NotOpen", "init: failures of services: 22" };
        const halt = "Kernel entry via";
        for ([_]KeyboardCase{
            .{ .name = "plain", .task = up.keyboard, .ref = ref_kernel32, .zel4 = kernel32 },
            .{ .name = "skim", .task = up.keyboard, .ref = ref_skim_kernel32, .zel4 = kernel_skim32 },
            .{ .name = "smp", .task = smp.keyboard, .ref = ref_smp_kernel32, .zel4 = kernel_smp32, .args = &.{ "-smp", "4" } },
            .{ .name = "no-iommu", .task = iommu.keyboard, .ref = ref_iommu_kernel32, .zel4 = kernel_iommu32 },
            .{ .name = "vtd", .task = iommu.keyboard, .ref = ref_iommu_kernel32, .zel4 = kernel_iommu32, .args = &.{ "-device", "intel-iommu,intremap=off" } },
            .{ .name = "amd", .task = iommu.keyboard, .ref = null, .zel4 = kernel_iommu32, .args = &.{ "-device", "amd-iommu,dma-remap=on,intremap=off" } },
            .{ .name = "two", .task = up.keyboard, .ref = ref_kernel32, .zel4 = kernel32, .devices = two, .says = &.{ "a device, 5 Gb/s", "a device, 12 Mb/s", "a device, 480 Mb/s", "USB controllers: 2, started: 2, ports with a device: 4, keyboards: 2", "it interrupts by MSI\r\n", "too fast for a keyboard", "keyboard 0627:0001 in port 6, 480 Mb/s, endpoint 0 of 64 bytes" } },
            .{ .name = "many", .task = up.keyboard, .ref = ref_kernel32, .zel4 = kernel32, .devices = many, .says = &.{ "12 Mb/s, class 00, endpoint 0 of 64 bytes", "class 09", "ports with a device: 6, keyboards: 2", "keyboard 0627:0001 in port 2, 12 Mb/s", "keyboard 0627:0001 in port 3, 480 Mb/s" } },
            .{ .name = "none", .task = up.keyboard, .ref = ref_kernel32, .zel4 = kernel32, .devices = &.{}, .says = &.{"USB controllers: 0, started: 0, ports with a device: 0, keyboards: 0"} },
            .{ .name = "plain", .init = true, .task = up.init, .ref = ref_kernel32, .zel4 = kernel32, .says = init_says },
            .{ .name = "skim", .init = true, .task = up.init, .ref = ref_skim_kernel32, .zel4 = kernel_skim32, .says = init_says },
            .{ .name = "smp", .init = true, .task = smp.init, .ref = ref_smp_kernel32, .zel4 = kernel_smp32, .args = &.{ "-smp", "4" }, .says = init_says },
            .{ .name = "no-iommu", .init = true, .task = iommu.init, .ref = ref_iommu_kernel32, .zel4 = kernel_iommu32, .says = init_says },
            .{ .name = "vtd", .init = true, .task = iommu.init, .ref = ref_iommu_kernel32, .zel4 = kernel_iommu32, .args = &.{ "-device", "intel-iommu,intremap=off" }, .platform = true, .says = init_says },
            .{ .name = "amd", .init = true, .task = iommu.init, .ref = null, .zel4 = kernel_iommu32, .args = &.{ "-device", "amd-iommu,dma-remap=on,intremap=off" }, .platform = true, .says = init_says },
            .{ .name = "two", .init = true, .task = up.init, .ref = ref_kernel32, .zel4 = kernel32, .devices = two, .says = &.{ "keyboard 1:     a keyboard, set up", "services for keyboard: 2", "lines: 2", "driver hangs\r\ninit: keyboard 1: does not answer", "numbers: 3", "init: failures of services: 22" } },
            .{ .name = "none", .init = true, .task = up.init, .ref = ref_kernel32, .zel4 = kernel32, .devices = &.{}, .says = &.{ "services for keyboard: 0", "no keyboard: lines is not started", "no virtio disk", "no nvme disk", "no virtio_disk: sectors is not started", "no nvme_disk: sectors is not started", "no files_disk: files is not started", "no files: readers is not started", "init: failures of services: 11" } },
        }) |c| for (cpus) |cpu| {
            const what = if (c.init) "init" else "keyboard";
            const step = if (c.init) test_init else test_keyboard;
            var logs: [2]std.Build.LazyPath = undefined;
            for ([_]?std.Build.LazyPath{ c.ref, c.zel4 }, [_][]const u8{ "ref", "zel4" }, 0..) |maybe, which, i| {
                const k = maybe orelse continue;
                const run = b.addRunArtifact(qemu_check);
                run.setName(b.fmt("{s} {s} {s} {s}{s}", .{ what, c.name, cpu, which, if (kvm) " (kvm)" else "" }));
                for (c.says) |says| run.addArgs(&.{ "--expect", says });
                run.addArgs(&.{ "--expect", if (c.init) "ZEL4-INIT-OK" else "ZEL4-KEYBOARD-OK", "--expect", halt, "--timeout", "300", "--linger-ms", "500" });
                // Every key, with and without shift, and what has to come of it. QEMU cannot
                // have a comma in the path of its socket, and some of the CPUs have one.
                if (c.devices.len != 0) {
                    run.addArgs(&.{ "--keys", if (c.init) "lines" else "layout" });
                    _ = run.addPrefixedOutputFileArg("--keys-save=", b.fmt("keys-{s}-{s}.txt", .{ b.fmt("{s}{s}", .{ if (c.init) "init-" else "", c.name }), which }));
                }
                logs[i] = run.addPrefixedOutputFileArg("--save=", b.fmt("{s}-{s}-{s}-{s}.log", .{ what, c.name, cpu, which }));
                run.addArgs(&.{ "--", "qemu-system-x86_64" });
                run.addArgs(&qemuArgs(cpu, kvm));
                run.addArgs(c.args);
                run.addArgs(c.devices);
                if (c.init and c.devices.len != 0) {
                    addDisks(run, disk_image, c.platform);
                    // M22: one with partitions and files, for init only.
                    run.addArg("-drive");
                    run.addPrefixedFileArg("format=raw,if=none,id=disk2,snapshot=on,file=", files_image);
                    run.addArgs(&.{ "-device", "nvme,drive=disk2,serial=files" });
                }
                run.addArg("-kernel");
                run.addFileArg(k);
                run.addArg("-initrd");
                run.addArtifactArg(c.task);
                run.has_side_effects = true;
                // Its output is shown if it fails. Else one would wait for the other, and these
                // wait for seconds on end.
                if (c.init) run.expectExitCode(0);
                step.dependOn(&run.step);
            }
            if (c.ref == null) continue;
            const diff = b.addRunArtifact(bootlog_diff);
            diff.setName(b.fmt("bootlog-diff {s} {s} {s}", .{ what, c.name, cpu }));
            diff.addArg(halt);
            diff.addFileArg(logs[0]);
            diff.addFileArg(logs[1]);
            diff.has_side_effects = true;
            step.dependOn(&diff.step);
        };
    }

    // M15: user/gpu on QEMU's virtio-gpu, whose screen has to show its picture.
    const test_gpu = b.step("test-gpu", "A display (user/gpu) on QEMU's virtio-gpu, on both kernels in each configuration, and what is on its screen (M15)");
    {
        const screen_check = b.addExecutable(.{ .name = "screen-check", .root_module = screenCheck(b, fbcon_check_mod, host) });
        const GpuCase = struct {
            name: []const u8,
            task: *std.Build.Step.Compile,
            /// Null: only zeL4 runs it.
            ref: ?std.Build.LazyPath,
            zel4: std.Build.LazyPath,
            args: []const []const u8 = &.{},
            platform: bool = false,
            size: [2][]const u8 = .{ "1280", "800" },
            text: bool = false,
        };
        const halt = "Kernel entry via";
        for ([_]GpuCase{
            .{ .name = "plain", .task = up.gpu, .ref = ref_kernel32, .zel4 = kernel32 },
            .{ .name = "skim", .task = up.gpu, .ref = ref_skim_kernel32, .zel4 = kernel_skim32, .size = .{ "800", "600" } },
            .{ .name = "smp", .task = smp.gpu, .ref = ref_smp_kernel32, .zel4 = kernel_smp32, .args = &.{ "-smp", "4" } },
            .{ .name = "no-iommu", .task = iommu.gpu, .ref = ref_iommu_kernel32, .zel4 = kernel_iommu32 },
            .{ .name = "vtd", .task = iommu.gpu, .ref = ref_iommu_kernel32, .zel4 = kernel_iommu32, .args = &.{ "-device", "intel-iommu,intremap=off" }, .platform = true },
            .{ .name = "amd", .task = iommu.gpu, .ref = null, .zel4 = kernel_iommu32, .args = &.{ "-device", "amd-iommu,dma-remap=on,intremap=off" }, .platform = true },
            .{ .name = "text", .task = up.gpu_text, .ref = ref_kernel32, .zel4 = kernel32, .size = .{ "800", "600" }, .text = true },
            .{ .name = "text-vtd", .task = iommu.gpu_text, .ref = ref_iommu_kernel32, .zel4 = kernel_iommu32, .args = &.{ "-device", "intel-iommu,intremap=off" }, .platform = true, .size = .{ "800", "600" }, .text = true },
        }) |c| for (cpus) |cpu| {
            var logs: [2]std.Build.LazyPath = undefined;
            for ([_]?std.Build.LazyPath{ c.ref, c.zel4 }, [_][]const u8{ "ref", "zel4" }, 0..) |maybe, which, i| {
                const k = maybe orelse continue;
                const run = b.addRunArtifact(qemu_check);
                run.setName(b.fmt("gpu {s} {s} {s}{s}", .{ c.name, cpu, which, if (kvm) " (kvm)" else "" }));
                run.addArgs(&.{ "--expect", "ZEL4-GPU-OK", "--expect", halt, "--timeout", "120", "--linger-ms", "500" });
                logs[i] = run.addPrefixedOutputFileArg("--save=", b.fmt("gpu-{s}-{s}-{s}.log", .{ c.name, cpu, which }));
                const screen = run.addPrefixedOutputFileArg("--screendump=", b.fmt("gpu-{s}-{s}-{s}.ppm", .{ c.name, cpu, which }));
                run.addArgs(&.{ "--", "qemu-system-x86_64" });
                run.addArgs(&qemuArgs(cpu, kvm));
                run.addArgs(c.args);
                run.addArgs(&.{ "-vga", "none", "-device", "pcie-root-port,id=rp0,chassis=1,slot=1,addr=8.0" });
                run.addArgs(&.{ "-device", b.fmt("virtio-gpu-pci,bus=rp0,xres={s},yres={s}{s}", .{ c.size[0], c.size[1], if (c.platform) ",disable-legacy=on,iommu_platform=on" else "" }) });
                run.addArg("-kernel");
                run.addFileArg(k);
                run.addArg("-initrd");
                run.addArtifactArg(c.task);
                run.has_side_effects = true;
                const look = b.addRunArtifact(screen_check);
                look.setName(b.fmt("screen-check {s} {s} {s}", .{ c.name, cpu, which }));
                look.addFileArg(screen);
                look.addArgs(&c.size);
                if (c.text) look.addArg("--text");
                look.has_side_effects = true;
                test_gpu.dependOn(&look.step);
            }
            if (c.ref == null) continue;
            const diff = b.addRunArtifact(bootlog_diff);
            diff.setName(b.fmt("bootlog-diff gpu {s} {s}", .{ c.name, cpu }));
            diff.addArg(halt);
            diff.addFileArg(logs[0]);
            diff.addFileArg(logs[1]);
            diff.has_side_effects = true;
            test_gpu.dependOn(&diff.step);
        };
    }

    // M18: user/amdgpu, where there is no card for it: QEMU has none. "other" has a card of
    // AMD's that is not one of those it is for. "direct" and "index" have shared memory that
    // it is built to take for a card: in the second, BAR 0 seems not to reach the
    // table, and it writes to the index registers, which do nothing there. "train" and "hand"
    // start the security processor as step 4 does, which never answers there: the first waits
    // for the memory's training, the second for the first piece of firmware, which is made up.
    const test_amdgpu = b.step("test-amdgpu", "The driver for AMD's cards (user/amdgpu) finds none in QEMU, and leaves another one alone, on both kernels in each configuration (M18)");
    {
        const halt = "Kernel entry via";
        const ok = "ZEL4-AMDGPU-OK";
        const image = b.addRunArtifact(amd_parts_exe);
        image.addArg("--pretend");
        const shared = image.addOutputFileArg("amd-card.img");
        for ([_]struct { []const u8, *std.Build.Step.Compile, std.Build.LazyPath, std.Build.LazyPath, []const []const u8, []const []const u8 }{
            .{ "plain", up.amdgpu, ref_kernel32, kernel32, &.{}, &.{ "cards: 0, others of AMD's: 0", ok } },
            .{ "skim", up.amdgpu, ref_skim_kernel32, kernel_skim32, &.{}, &.{ "cards: 0, others of AMD's: 0", ok } },
            .{ "smp", smp.amdgpu, ref_smp_kernel32, kernel_smp32, &.{ "-smp", "4" }, &.{ "cards: 0, others of AMD's: 0", ok } },
            .{ "iommu", iommu.amdgpu, ref_iommu_kernel32, kernel_iommu32, &.{ "-device", "intel-iommu,intremap=off" }, &.{ "cards: 0, others of AMD's: 0", ok } },
            .{ "other", up.amdgpu, ref_kernel32, kernel32, &.{ "-vga", "none", "-device", "ati-vga" }, &.{ "cards: 0, others of AMD's: 1", ok } },
            .{ "direct", up.amdgpu_direct, ref_kernel32, kernel32, &.{}, &.{ "MP1 0, 11.0.13, at 16000 dc0000 e00000 e40000 243fc00", "DAZ 0, 127.127.63, at 4c0000 2404800", "34 parts, digest 0x7a93afd3", "its boot loader waits", "the memory is at 0x8000000000 to 0x8006000000", "the screen shows 1024x768 from 0x100000 on", "ZEL4-AMDGPU-CARD-OK", ok } },
            .{ "index", up.amdgpu_index, ref_kernel32, kernel32, &.{}, &.{ "writing to the card", "FAIL: error.BadSignature", "ZEL4-AMDGPU-END failures=1" } },
            .{ "train", up.amdgpu_train, ref_kernel32, kernel32, &.{}, &.{ "the memory is to be trained", "trained: no answer, 3000 ms, 00100000", "last: training the memory; trained: no", "FAIL: error.TrainingUnanswered", "ZEL4-AMDGPU-END failures=1" } },
            .{ "hand", up.amdgpu_hand, ref_kernel32, kernel32, &.{}, &.{ "the memory is not to be trained", "last: handing over kdb; trained: no", "pieces taken: 0 of 4; the boot loader said 00080000", "FAIL: error.PieceRefused", "ZEL4-AMDGPU-END failures=1" } },
        }) |c| for (cpus) |cpu| {
            var logs: [2]std.Build.LazyPath = undefined;
            for ([_]std.Build.LazyPath{ c[2], c[3] }, [_][]const u8{ "ref", "zel4" }, &logs) |k, which, *log| {
                const run = b.addRunArtifact(qemu_check);
                run.setName(b.fmt("amdgpu {s} {s} {s}{s}", .{ c[0], cpu, which, if (kvm) " (kvm)" else "" }));
                for (c[5]) |expect| run.addArgs(&.{ "--expect", expect });
                run.addArgs(&.{ "--expect", halt, "--timeout", "120", "--linger-ms", "500" });
                log.* = run.addPrefixedOutputFileArg("--save=", b.fmt("amdgpu-{s}-{s}-{s}.log", .{ c[0], cpu, which }));
                run.addArgs(&.{ "--", "qemu-system-x86_64" });
                run.addArgs(&qemuArgs(cpu, kvm));
                run.addArgs(c[4]);
                if (c[1] == up.amdgpu_direct or c[1] == up.amdgpu_index or c[1] == up.amdgpu_train or c[1] == up.amdgpu_hand) {
                    // Behind a bridge, as a card is. Not shared: what is written is not kept
                    // in the file.
                    run.addArg("-object");
                    run.addPrefixedFileArg("memory-backend-file,id=card,share=off,size=128M,mem-path=", shared);
                    run.addArgs(&.{ "-device", "pcie-root-port,id=rp0,chassis=1,slot=1,addr=8.0", "-device", "ivshmem-plain,memdev=card,bus=rp0" });
                }
                run.addArg("-kernel");
                run.addFileArg(k);
                run.addArg("-initrd");
                run.addArtifactArg(c[1]);
                run.has_side_effects = true;
            }
            const diff = b.addRunArtifact(bootlog_diff);
            diff.setName(b.fmt("bootlog-diff amdgpu {s} {s}", .{ c[0], cpu }));
            diff.addArg(halt);
            for (logs) |log| diff.addFileArg(log);
            diff.has_side_effects = true;
            test_amdgpu.dependOn(&diff.step);
        };
    }

    // M16: user/vulkan on QEMU's virtio-gpu with Venus, for which QEMU gets the
    // renderer that was built for this.
    {
        const halt = "Kernel entry via";
        for ([_]struct { []const u8, *std.Build.Step.Compile, std.Build.LazyPath, std.Build.LazyPath, []const []const u8 }{
            .{ "plain", up.vulkan, ref_kernel32, kernel32, &.{} },
            .{ "skim", up.vulkan, ref_skim_kernel32, kernel_skim32, &.{} },
            .{ "smp", smp.vulkan, ref_smp_kernel32, kernel_smp32, &.{ "-smp", "4" } },
        }) |c| {
            var logs: [2]std.Build.LazyPath = undefined;
            for ([_]std.Build.LazyPath{ c[2], c[3] }, [_][]const u8{ "ref", "zel4" }, &logs) |k, which, *log| {
                const run = b.addRunArtifact(qemu_check);
                run.setName(b.fmt("vulkan {s} {s}{s}", .{ c[0], which, if (kvm) " (kvm)" else "" }));
                run.step.dependOn(venus_ready);
                run.setEnvironmentVariable("LD_LIBRARY_PATH", ".ref/virglrenderer/lib");
                run.setEnvironmentVariable("RENDER_SERVER_EXEC_PATH", virgl_server);
                run.addArgs(&.{ "--expect", "ZEL4-VULKAN-OK", "--expect", halt, "--timeout", "120", "--linger-ms", "500" });
                log.* = run.addPrefixedOutputFileArg("--save=", b.fmt("vulkan-{s}-{s}.log", .{ c[0], which }));
                const shown = b.addRunArtifact(shown_check);
                shown.setName(b.fmt("shown-check {s} {s}", .{ c[0], which }));
                shown.addFileArg(log.*);
                for (0..2) |n| shown.addFileArg(run.addPrefixedOutputFileArg("--vnc=", b.fmt("{s}-{s}-{d}.ppm", .{ c[0], which, n })));
                shown.has_side_effects = true;
                test_venus.dependOn(&shown.step);
                run.addArgs(&.{ "--", "qemu-system-x86_64" });
                run.addArgs(&qemuArgs(qemu_cpu, kvm));
                run.addArgs(c[4]);
                run.addArgs(&.{ "-display", "egl-headless", "-vga", "none", "-device", "virtio-gpu-gl-pci,id=gpu,max_outputs=2,venus=on,blob=on,hostmem=256M" });
                run.addArg("-kernel");
                run.addFileArg(k);
                run.addArg("-initrd");
                run.addArtifactArg(c[1]);
                run.has_side_effects = true;
                const gpus = b.addRunArtifact(gpu_check);
                gpus.setName(b.fmt("gpu-check {s} {s}", .{ c[0], which }));
                gpus.addFileArg(log.*);
                gpus.addArg("/sys/class/drm");
                gpus.has_side_effects = true;
                test_venus.dependOn(&gpus.step);
            }
            const diff = b.addRunArtifact(bootlog_diff);
            diff.setName(b.fmt("bootlog-diff vulkan {s}", .{c[0]}));
            diff.addArg(halt);
            diff.addFileArg(logs[0]);
            diff.addFileArg(logs[1]);
            diff.has_side_effects = true;
            test_venus.dependOn(&diff.step);
        }
    }

    // M17: the triangle example of a graphics library, zig-nographicsapi, whose backend for
    // zeL4 is user/nographicsapi. The library is beside this repository, not in it: it is only
    // looked for by this step, which also compiles the example's shaders.
    const test_nographicsapi = b.step("test-nographicsapi", "The triangle example of zig-nographicsapi (user/nographicsapi) on the host's GPU, on both kernels (M17)");
    {
        const library = b.option([]const u8, "nographicsapi", "Path to zig-nographicsapi (default: ../zig-nographicsapi)") orelse "../zig-nographicsapi";
        const example = b.pathJoin(&.{ library, "examples/triangle/triangle.slang" });
        const there = b.addSystemCommand(&.{ "sh", "-c", "for f; do [ -f \"$f\" ] || { echo \"no $f: this step needs zig-nographicsapi (-Dnographicsapi=)\" >&2; exit 1; }; done; command -v slangc >/dev/null || { echo 'no slangc: this step needs it for the shaders of zig-nographicsapi' >&2; exit 1; }", "sh", b.pathJoin(&.{ library, "src/NoGraphicsAPI.zig" }), example });
        there.setName("zig-nographicsapi is there");
        there.has_side_effects = true;

        // Its API with our backend in the place of its own.
        const files = b.addWriteFiles();
        files.step.dependOn(&there.step);
        const api = files.addCopyFile(.{ .cwd_relative = b.pathJoin(&.{ library, "src/NoGraphicsAPI.zig" }) }, "NoGraphicsAPI.zig");
        _ = files.addCopyFile(b.path("user/nographicsapi/vulkan.zig"), "vulkan.zig");
        _ = files.add("metal.zig", "");
        var shaders: [2]std.Build.LazyPath = undefined;
        for ([_][3][]const u8{ .{ "vertexMain", "vertex", "triangle.vert.spv" }, .{ "fragmentMain", "fragment", "triangle.frag.spv" } }, &shaders) |c, *made| {
            // As the library's build does it, but for descriptor heaps, which these don't use.
            const run = b.addSystemCommand(&.{ "slangc", "-entry", c[0], "-stage", c[1], "-target", "spirv", "-profile", "spirv_1_5", "-emit-spirv-directly", "-fvk-use-c-layout", "-fvk-use-entrypoint-name", "-matrix-layout-row-major" });
            run.setName(b.fmt("slangc {s}", .{c[2]}));
            run.step.dependOn(&there.step);
            run.addFileArg(.{ .cwd_relative = example });
            run.addArg("-o");
            made.* = run.addOutputFileArg(c[2]);
        }

        const halt = "Kernel entry via";
        for ([_]struct { []const u8, *std.Build.Step.Compile, std.Build.LazyPath, std.Build.LazyPath, []const []const u8 }{
            .{ "plain", up.vulkan, ref_kernel32, kernel32, &.{} },
            .{ "skim", up.vulkan, ref_skim_kernel32, kernel_skim32, &.{} },
            .{ "smp", smp.vulkan, ref_smp_kernel32, kernel_smp32, &.{ "-smp", "4" } },
        }) |c| {
            // With the modules of user/vulkan for this configuration.
            const task = userImageOnly(b, b.fmt("nographicsapi-roottask-{s}", .{c[0]}), "user/nographicsapi/main.zig", user_target, optimize);
            const with = &c[1].root_module.import_table;
            for ([_][]const u8{ "sel4", "rt", "mem", "acpi", "pci", "dma", "virtio" }) |name| task.root_module.addImport(name, with.get(name).?);
            const window = b.createModule(.{ .root_source_file = b.path("user/nographicsapi/window.zig") });
            for ([_][]const u8{ "virtio", "venus", "dma" }) |name| window.addImport(name, with.get(name).?);
            const graphics = b.createModule(.{ .root_source_file = api });
            graphics.addImport("venus", with.get("venus").?);
            graphics.addImport("window", window);
            task.root_module.addImport("window", window);
            task.root_module.addImport("NoGraphicsAPI", graphics);
            task.root_module.addImport("triangle", b.createModule(.{ .root_source_file = b.path("user/vulkan/triangle.zig") }));
            task.root_module.addAnonymousImport("triangle.vert.spv", .{ .root_source_file = shaders[0] });
            task.root_module.addAnonymousImport("triangle.frag.spv", .{ .root_source_file = shaders[1] });

            var logs: [2]std.Build.LazyPath = undefined;
            for ([_]std.Build.LazyPath{ c[2], c[3] }, [_][]const u8{ "ref", "zel4" }, &logs) |k, which, *log| {
                const run = b.addRunArtifact(qemu_check);
                run.setName(b.fmt("nographicsapi {s} {s}{s}", .{ c[0], which, if (kvm) " (kvm)" else "" }));
                run.step.dependOn(venus_ready);
                run.setEnvironmentVariable("LD_LIBRARY_PATH", ".ref/virglrenderer/lib");
                run.setEnvironmentVariable("RENDER_SERVER_EXEC_PATH", virgl_server);
                run.addArgs(&.{ "--expect", "ZEL4-NOGRAPHICSAPI-OK", "--expect", halt, "--timeout", "120", "--linger-ms", "500" });
                log.* = run.addPrefixedOutputFileArg("--save=", b.fmt("nographicsapi-{s}-{s}.log", .{ c[0], which }));
                const shown = b.addRunArtifact(shown_check);
                shown.setName(b.fmt("shown-check nographicsapi {s} {s}", .{ c[0], which }));
                shown.addArg("--example");
                shown.addFileArg(log.*);
                shown.addFileArg(run.addPrefixedOutputFileArg("--vnc=", b.fmt("nographicsapi-{s}-{s}.ppm", .{ c[0], which })));
                shown.has_side_effects = true;
                test_nographicsapi.dependOn(&shown.step);
                run.addArgs(&.{ "--", "qemu-system-x86_64" });
                run.addArgs(&qemuArgs(qemu_cpu, kvm));
                run.addArgs(c[4]);
                run.addArgs(&.{ "-display", "egl-headless", "-vga", "none", "-device", "virtio-gpu-gl-pci,id=gpu,venus=on,blob=on,hostmem=256M" });
                run.addArg("-kernel");
                run.addFileArg(k);
                run.addArg("-initrd");
                run.addArtifactArg(task);
                run.has_side_effects = true;
            }
            const diff = b.addRunArtifact(bootlog_diff);
            diff.setName(b.fmt("bootlog-diff nographicsapi {s}", .{c[0]}));
            diff.addArg(halt);
            diff.addFileArg(logs[0]);
            diff.addFileArg(logs[1]);
            diff.has_side_effects = true;
            test_nographicsapi.dependOn(&diff.step);
        }
    }

    const test_bootlog_iommu = b.step("test-bootlog-iommu", "Compare zeL4's IOMMU kernel with the IOMMU reference, boot log to halt (M9)");
    {
        const dmar = b.addExecutable(.{
            .name = "dmar",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tools/dmar/main.zig"),
                .target = host,
                .optimize = .Debug,
            }),
        });
        const halt = "Kernel entry via";
        const vtd: []const []const u8 = &.{ "-device", "intel-iommu,intremap=off" };
        const Case = struct {
            name: []const u8,
            task: *std.Build.Step.Compile,
            args: []const []const u8 = &.{},
            cpu: ?[]const u8 = null,
            table: ?[]const u8 = null,
            end: []const u8 = halt,
        };
        var cases: std.ArrayList(Case) = .empty;
        for ([_]*std.Build.Step.Compile{ iommu.stub, iommu.bidump, iommu.tests, iommu.hello, iommu.caps, iommu.alloc, iommu.spawn, iommu.devices, iommu.kwindow }) |task| {
            cases.append(b.allocator, .{ .name = "none", .task = task }) catch @panic("OOM");
            cases.append(b.allocator, .{ .name = "vtd", .task = task, .args = vtd }) catch @panic("OOM");
        }
        for (cpus[1..], [_][]const u8{ "vtd-rome", "vtd-skylake-client", "vtd-skylake-server" }) |cpu, name|
            cases.append(b.allocator, .{ .name = name, .task = iommu.bidump, .args = vtd, .cpu = cpu }) catch @panic("OOM");
        cases.appendSlice(b.allocator, &.{
            .{ .name = "disabled", .task = iommu.bidump, .args = vtd ++ .{ "-append", "disable_iommu" } },
            // zeL4 uses AMD's, the reference does not know it: the same only
            // when zeL4 is told not to (see test-amd-iommu).
            .{ .name = "amd-disabled", .task = iommu.bidump, .args = &.{ "-device", "amd-iommu", "-append", "disable_iommu" } },
            .{ .name = "vtd-aw39", .task = iommu.bidump, .args = &.{ "-device", "intel-iommu,intremap=off,aw-bits=39" } },
            .{ .name = "vtd-caching", .task = iommu.bidump, .args = &.{ "-device", "intel-iommu,intremap=off,caching-mode=on" }, .end = "A Caching Mode of 1 is unsupported" },
            .{ .name = "rmrr-large", .task = iommu.bidump, .args = vtd, .table = "large", .end = "free memory management initialization failed" },
        }) catch @panic("OOM");
        for ([_][]const u8{ "one", "shared", "many", "bridge", "behind", "above", "drhd-above", "unknown", "atsr" }) |table|
            cases.append(b.allocator, .{ .name = b.fmt("dmar-{s}", .{table}), .task = iommu.bidump, .args = vtd, .table = table }) catch @panic("OOM");

        cases.appendSlice(b.allocator, &.{
            .{ .name = "vtd-aw39", .task = iommu.tests, .args = &.{ "-device", "intel-iommu,intremap=off,aw-bits=39" } },
            .{ .name = "dmar-one", .task = iommu.tests, .args = vtd, .table = "one" },
            .{ .name = "dmar-shared", .task = iommu.tests, .args = vtd, .table = "shared" },
            .{ .name = "vtd", .task = iommu.dma.?, .args = vtd ++ edu_devices },
            .{ .name = "vtd-aw39", .task = iommu.dma.?, .args = &(.{ "-device", "intel-iommu,intremap=off,aw-bits=39" } ++ edu_devices) },
            .{ .name = "vtd-edu", .task = iommu.devices, .args = vtd ++ edu_devices ++ msix_devices },
            .{ .name = "vtd-bridges", .task = iommu.devices, .args = vtd ++ pci_devices },
            .{ .name = "vtd", .task = iommu.hda.?, .args = vtd ++ hda_devices },
            .{ .name = "vtd-aw39", .task = iommu.hda.?, .args = &(.{ "-device", "intel-iommu,intremap=off,aw-bits=39" } ++ hda_devices) },
        }) catch @panic("OOM");

        for (cases.items) |c| {
            const table_file: ?std.Build.LazyPath = if (c.table) |table| file: {
                const run = b.addRunArtifact(dmar);
                run.addArg(table);
                break :file run.addOutputFileArg(b.fmt("{s}.dmar", .{table}));
            } else null;
            var logs: [2]std.Build.LazyPath = undefined;
            for ([_]std.Build.LazyPath{ ref_iommu_kernel32, kernel_iommu32 }, 0..) |k, i| {
                const run = b.addRunArtifact(qemu_check);
                run.setName(b.fmt("{s} {s} log {s}", .{ c.task.name, c.name, if (i == 0) "reference" else "zeL4" }));
                run.addArgs(&.{ "--expect", c.end, "--timeout", "120", "--linger-ms", "500" });
                logs[i] = run.addPrefixedOutputFileArg("--save=", b.fmt("{s}-{s}-{s}.log", .{ c.task.name, c.name, if (i == 0) "ref" else "zel4" }));
                run.addArgs(&.{ "--", "qemu-system-x86_64" });
                run.addArgs(&qemuArgs(c.cpu orelse qemu_cpu, kvm));
                run.addArgs(c.args);
                if (table_file) |f| {
                    run.addArg("-acpitable");
                    run.addPrefixedFileArg("sig=DMAR,data=", f);
                }
                run.addArg("-kernel");
                run.addFileArg(k);
                run.addArg("-initrd");
                run.addArtifactArg(c.task);
                run.has_side_effects = true;
            }
            const diff = b.addRunArtifact(bootlog_diff);
            diff.setName(b.fmt("bootlog-diff iommu {s} {s}", .{ c.name, c.task.name }));
            diff.addArg(c.end);
            diff.addFileArg(logs[0]);
            diff.addFileArg(logs[1]);
            diff.has_side_effects = true;
            test_bootlog_iommu.dependOn(&diff.step);
        }
    }

    // M9: AMD-Vi (PLAN.md, M9 step 5). The reference does not support it, so
    // zeL4 with QEMU's amd-iommu is compared with zeL4 with intel-iommu, which
    // test-bootlog-iommu compares with the reference. Without dma-remap QEMU
    // lets every device through.
    const test_amd_iommu = b.step("test-amd-iommu", "zeL4's IOMMU kernel prints the same with QEMU's amd-iommu as with intel-iommu, and refuses what it does not support (M9)");
    const amd_iommu_args: []const []const u8 = &.{ "-device", "amd-iommu,dma-remap=on,intremap=off" };
    {
        const ivrs = b.addExecutable(.{
            .name = "ivrs",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tools/ivrs/main.zig"),
                .target = host,
                .optimize = .Debug,
            }),
        });
        const dmar = b.addExecutable(.{
            .name = "dmar",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tools/dmar/main.zig"),
                .target = host,
                .optimize = .Debug,
            }),
        });
        const end = "Kernel entry via";
        const Case = struct { task: *std.Build.Step.Compile, cpu: []const u8 = "", cpu_name: []const u8 = "", table: ?[]const u8 = null };
        var cases: std.ArrayList(Case) = .empty;
        for ([_]*std.Build.Step.Compile{ iommu.hello, iommu.tests, iommu.dma.?, iommu.dma_clear.?, iommu.hda.? }) |task| {
            cases.append(b.allocator, .{ .task = task, .cpu = qemu_cpu }) catch @panic("OOM");
        }
        for (cpus[1..], [_][]const u8{ "rome", "skylake-client", "skylake-server" }) |cpu, name| {
            for ([_]*std.Build.Step.Compile{ iommu.tests, iommu.dma.? }) |task|
                cases.append(b.allocator, .{ .task = task, .cpu = cpu, .cpu_name = name }) catch @panic("OOM");
        }
        // The same reserved regions, in each kind of table.
        for ([_][]const u8{ "one", "shared" }) |table|
            cases.append(b.allocator, .{ .task = iommu.tests, .cpu = qemu_cpu, .table = table }) catch @panic("OOM");

        for (cases.items) |c| {
            const name = b.fmt("{s}{s}{s}{s}{s}", .{ c.task.name, if (c.cpu_name.len == 0) "" else "-", c.cpu_name, if (c.table == null) "" else "-", c.table orelse "" });
            var logs: [2]std.Build.LazyPath = undefined;
            for ([_][]const u8{ "intel", "amd" }, 0..) |kind, i| {
                const run = b.addRunArtifact(qemu_check);
                run.setName(b.fmt("{s} log {s}-iommu", .{ name, kind }));
                run.addArgs(&.{ "--expect", end, "--timeout", "120", "--linger-ms", "500" });
                logs[i] = run.addPrefixedOutputFileArg("--save=", b.fmt("{s}-{s}-iommu.log", .{ name, kind }));
                run.addArgs(&.{ "--", "qemu-system-x86_64" });
                run.addArgs(&qemuArgs(c.cpu, kvm));
                run.addArgs(&edu_devices);
                run.addArgs(&hda_devices);
                run.addArgs(if (i == 0) &.{ "-device", "intel-iommu,intremap=off" } else amd_iommu_args);
                if (c.table) |table| {
                    const gen = b.addRunArtifact(if (i == 0) dmar else ivrs);
                    gen.addArg(table);
                    const out = gen.addOutputFileArg(b.fmt("{s}-{s}.bin", .{ table, kind }));
                    run.addArg("-acpitable");
                    run.addPrefixedFileArg(if (i == 0) "sig=DMAR,data=" else "sig=IVRS,data=", out);
                }
                run.addArg("-kernel");
                run.addFileArg(kernel_iommu32);
                run.addArg("-initrd");
                run.addArtifactArg(c.task);
                run.has_side_effects = true;
            }
            const diff = b.addRunArtifact(bootlog_diff);
            diff.setName(b.fmt("bootlog-diff amd-iommu {s}", .{name}));
            diff.addArgs(&.{ "--iommus", end });
            diff.addFileArg(logs[0]);
            diff.addFileArg(logs[1]);
            diff.has_side_effects = true;
            test_amd_iommu.dependOn(&diff.step);
        }

        // The IOMMU's registers (16 KiB at 0xfed80000) are not user space's:
        // the index shows that no untyped before this one has a part of them.
        test_amd_iommu.dependOn(qemuCheck(b, qemu_check, qemu_cpu, kvm, kernel_iommu32, iommu.bidump, &.{ "ACPI: 1 AMD IOMMUs detected", "untyped 22: paddr=0xfed84000 sizeBits=14 device", "ZEL4-BI-END" }, amd_iommu_args));
        // With performance counters they take 512 KiB, up to the APIC's.
        for ([_][]const u8{ "counters", "counters-11" }) |name| {
            const gen = b.addRunArtifact(ivrs);
            gen.addArg(name);
            const out = gen.addOutputFileArg(b.fmt("{s}.ivrs", .{name}));
            const run = b.addRunArtifact(qemu_check);
            run.setName(b.fmt("qemu-check ivrs {s}", .{name}));
            run.addArgs(&.{ "--expect", "ACPI: 1 AMD IOMMUs detected", "--expect", "untyped 22: paddr=0xfee01000 sizeBits=12 device", "--expect", "ZEL4-BI-END", "--timeout", "120", "--", "qemu-system-x86_64" });
            run.addArgs(&qemuArgs(qemu_cpu, kvm));
            run.addArgs(amd_iommu_args);
            run.addArg("-acpitable");
            run.addPrefixedFileArg("sig=IVRS,data=", out);
            run.addArg("-kernel");
            run.addFileArg(kernel_iommu32);
            run.addArg("-initrd");
            run.addArtifactArg(iommu.bidump);
            run.has_side_effects = true;
            test_amd_iommu.dependOn(&run.step);
        }
        // Tables the kernel refuses; it then runs without an IOMMU.
        for ([_][2][]const u8{
            .{ "many", "Too many IVMD entries, disabling" },
            .{ "all", "IVMD type 0x20 flags 0x7 not supported, disabling" },
            .{ "range", "IVMD type 0x22 flags 0x7 not supported, disabling" },
            .{ "exclusion", "IVMD type 0x21 flags 0x8 not supported, disabling" },
            .{ "above", "IVMD region above 4GiB, disabling" },
            .{ "wraps", "IVMD region above 4GiB, disabling" },
            .{ "segment", "IVHD at 0xfed00000 not supported, disabling" },
            .{ "iommu-above", "IVHD at 0x1fed80000 not supported, disabling" },
            .{ "iommus", "too many IOMMUs, disabling" },
            .{ "empty-block", "malformed IVRS, disabling" },
            .{ "long-block", "malformed IVRS, disabling" },
            .{ "short-ivhd", "malformed IVHD, disabling" },
            .{ "unknown", "Unknown IVRS block type: 30" },
        }) |c| {
            const gen = b.addRunArtifact(ivrs);
            gen.addArg(c[0]);
            const out = gen.addOutputFileArg(b.fmt("{s}.ivrs", .{c[0]}));
            const run = b.addRunArtifact(qemu_check);
            run.setName(b.fmt("qemu-check ivrs {s}", .{c[0]}));
            run.addArgs(&.{ "--expect", c[1], "--expect", "ZEL4-BI-END", "--timeout", "120", "--", "qemu-system-x86_64" });
            run.addArgs(&qemuArgs(qemu_cpu, kvm));
            run.addArgs(amd_iommu_args);
            run.addArg("-acpitable");
            run.addPrefixedFileArg("sig=IVRS,data=", out);
            run.addArg("-kernel");
            run.addFileArg(kernel_iommu32);
            run.addArg("-initrd");
            run.addArtifactArg(iommu.bidump);
            run.has_side_effects = true;
            test_amd_iommu.dependOn(&run.step);
        }
    }

    // M9: checks that the IOMMU reference fails, on zeL4 alone (PLAN.md, M9
    // step 4).
    const test_clear_iommu = b.step("test-clear-iommu", "zeL4's IOMMU kernel: a device reaches nothing through I/O page tables unmapped and mapped again, where the reference leaves entries (M9)");
    for ([_][]const u8{ "", ",aw-bits=39" }) |aw| {
        const vtd = b.fmt("intel-iommu,intremap=off{s}", .{aw});
        test_clear_iommu.dependOn(qemuCheck(b, qemu_check, qemu_cpu, kvm, kernel_iommu32, iommu.dma_clear.?, &.{"ZEL4-DMA-CLEAR-OK"}, &(edu_devices ++ [_][]const u8{ "-device", vtd })));
    }
    for (cpus) |cpu| {
        test_amd_iommu.dependOn(qemuCheck(b, qemu_check, cpu, kvm, kernel_iommu32, iommu.dma_clear.?, &.{"ZEL4-DMA-CLEAR-OK"}, &(edu_devices ++ amd_iommu_args[0..2].*)));
        // M13: DMA memory. Not compared with intel-iommu: the IOMMU is one more
        // PCI function, and QEMU's reports leave a bridge's bus out.
        test_amd_iommu.dependOn(qemuCheck(b, qemu_check, cpu, kvm, kernel_iommu32, iommu.devices, &.{ "ZEL4-DEVICES-OK", "ZEL4-EDU-OK", "ZEL4-MSI-OK", "ZEL4-DMAMEM-OK", "ZEL4-MSIX-OK", "ZEL4-E1000E-OK" }, &(edu_devices ++ msix_devices ++ amd_iommu_args[0..2].*)));
        test_amd_iommu.dependOn(qemuCheck(b, qemu_check, cpu, kvm, kernel_iommu32, iommu.devices, &.{ "ZEL4-DEVICES-OK", "ZEL4-RESET-OK", "ZEL4-EDU-OK", "ZEL4-MSI-OK", "ZEL4-DMAMEM-OK", "ZEL4-MSIX-OK", "ZEL4-E1000E-OK" }, &(pci_devices ++ amd_iommu_args[0..2].*)));
    }

    // M8: checks that the SMP reference fails, on zeL4 alone (PLAN.md, M8
    // steps 7 and 8).
    const test_races_smp = b.step("test-races-smp", "zeL4's SMP kernel: races between cores that the reference has, -smp 2, 4 and 8 (M8)");
    for ([_][]const u8{ "2", "4", "8" }) |n| {
        test_races_smp.dependOn(qemuCheck(b, qemu_check, qemu_cpu, kvm, kernel_smp32, smp.races.?, &.{"ZEL4-RACES-OK"}, &.{ "-smp", n }));
        test_races_smp.dependOn(qemuCheck(b, qemu_check, qemu_cpu, kvm, kernel_smp_skim32, smp.races.?, &.{"ZEL4-RACES-OK"}, &.{ "-smp", n }));
    }

    // The IPC fastpath check that the reference fails, on zeL4 alone (PLAN.md,
    // "IPC fastpath").
    const test_fastpath = b.step("test-fastpath", "zeL4: an IPC keeps the registers written to a waiting thread, where the reference's fastpath loses some");
    for (cpus) |cpu| {
        test_fastpath.dependOn(qemuCheck(b, qemu_check, cpu, kvm, kernel32, up.regs, &.{"ZEL4-REGS-OK"}, &.{}));
        test_fastpath.dependOn(qemuCheck(b, qemu_check, cpu, kvm, kernel_smp32, smp.regs, &.{"ZEL4-REGS-OK"}, &.{ "-smp", "4" }));
        test_fastpath.dependOn(qemuCheck(b, qemu_check, cpu, kvm, kernel_iommu32, iommu.regs, &.{"ZEL4-REGS-OK"}, &.{}));
        test_fastpath.dependOn(qemuCheck(b, qemu_check, cpu, kvm, kernel_skim32, up.regs, &.{"ZEL4-REGS-OK"}, &.{}));
        test_fastpath.dependOn(qemuCheck(b, qemu_check, cpu, kvm, kernel_smp_skim32, smp.regs, &.{"ZEL4-REGS-OK"}, &.{ "-smp", "4" }));
    }

    // ---- IPC benchmark ------------------------------------------------------
    // user/ipcbench on zeL4 (ReleaseSafe without the fastpath, ReleaseSafe and
    // ReleaseFast) and on the reference kernel in three builds: the test
    // reference (debug build, fastpath on, as zeL4), and without
    // CONFIG_DEBUG_BUILD with the fastpath off and on (tools/ref/build.sh
    // bench, bench-fastpath). The root task is the same
    // ReleaseFast image on every kernel. The runs go one after another, and
    // ipcbench-report prints a table. Timing, not compared (PLAN.md, "IPC
    // benchmark").
    const ipcbench = userImage(b, "ipcbench-roottask", "user/ipcbench/main.zig", user_target, .ReleaseFast);
    ipcbench.root_module.addImport("sel4", libsel4.sel4);
    ipcbench.root_module.addImport("rt", rt_module);
    const ipcbench_report = b.addExecutable(.{
        .name = "ipcbench-report",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/ipcbench-report/main.zig"),
            .target = host,
            .optimize = .Debug,
        }),
    });
    // zeL4's kernels of the benchmark, also on the USB stick.
    const ZigBenchKernel = struct { label: []const u8, file: []const u8, kernel: *std.Build.Step.Compile };
    var zel4_bench: [5]ZigBenchKernel = undefined;
    const bench_ipc = b.step("bench-ipc", "Run the IPC benchmark on zeL4 and on the reference kernel (with and without its fastpath) and print a table");
    {
        const BenchKernel = struct { label: []const u8, file: []const u8, k32: std.Build.LazyPath };
        var kernels: [8]BenchKernel = undefined;
        kernels[0] = .{ .label = "reference debug", .file = "ref-debug", .k32 = ref_kernel32 };
        for ([_][]const u8{ "bench", "bench-fastpath" }, 1..) |variant, i| {
            const rb = ref_bench_builds[i - 1];
            const conv = b.addRunArtifact(elf32);
            conv.step.dependOn(&rb.step);
            conv.addFileArg(b.path(b.fmt(".ref/build-{s}/kernel.elf", .{variant})));
            kernels[i] = .{
                .label = if (i == 1) "reference release" else "reference release+fastpath",
                .file = b.fmt("ref-{s}", .{variant}),
                .k32 = conv.addOutputFileArg(b.fmt("ref-{s}-kernel32.elf", .{variant})),
            };
        }
        // zeL4 without its fastpath, to show what that saves.
        var slow_config = up.kconfig;
        slow_config.fastpath = false;
        const slow_options = b.addOptions();
        slow_config.addOptions(slow_options);
        var slow_parts = kernel_parts;
        slow_parts.options = slow_options;
        // And without the debug build's bookkeeping, as the reference's
        // release builds.
        const release_options = b.addOptions();
        zconfig.release.addOptions(release_options);
        const release_parts: KernelParts = .{
            .target = kernel_target,
            .options = release_options,
            .api = release.api,
            .bitfields = &release.bitfields,
        };
        const ZigKernel = struct { label: []const u8, file: []const u8, mode: std.builtin.OptimizeMode, parts: KernelParts };
        for ([_]ZigKernel{
            .{ .label = "zeL4 ReleaseSafe, no fastpath", .file = "zel4-slow", .mode = .ReleaseSafe, .parts = slow_parts },
            .{ .label = "zeL4 ReleaseSafe", .file = "zel4-ReleaseSafe", .mode = .ReleaseSafe, .parts = kernel_parts },
            .{ .label = "zeL4 ReleaseFast", .file = "zel4-ReleaseFast", .mode = .ReleaseFast, .parts = kernel_parts },
            .{ .label = "zeL4 ReleaseSafe, no debug", .file = "zel4-nodebug-ReleaseSafe", .mode = .ReleaseSafe, .parts = release_parts },
            .{ .label = "zeL4 ReleaseFast, no debug", .file = "zel4-nodebug-ReleaseFast", .mode = .ReleaseFast, .parts = release_parts },
        }, 3..) |zk, i| {
            const zig_kernel = zel4Kernel(b, b.fmt("{s}-kernel", .{zk.file}), zk.mode, zk.parts);
            zel4_bench[i - 3] = .{ .label = zk.label, .file = zk.file, .kernel = zig_kernel };
            const conv = b.addRunArtifact(elf32);
            conv.addArtifactArg(zig_kernel);
            kernels[i] = .{ .label = zk.label, .file = zk.file, .k32 = conv.addOutputFileArg(b.fmt("{s}-kernel32.elf", .{zk.file})) };
        }
        const report = b.addRunArtifact(ipcbench_report);
        report.has_side_effects = true;
        var prev: ?*std.Build.Step = null;
        for (kernels) |kd| {
            const run = b.addRunArtifact(qemu_check);
            run.setName(b.fmt("ipcbench {s}", .{kd.label}));
            run.addArgs(&.{ "--expect", "ZEL4-IPCBENCH-OK", "--timeout", "600" });
            const log = run.addPrefixedOutputFileArg("--save=", b.fmt("ipcbench-{s}.log", .{kd.file}));
            run.addArgs(&.{ "--", "qemu-system-x86_64" });
            run.addArgs(&qemuArgs(qemu_cpu, kvm));
            run.addArg("-kernel");
            run.addFileArg(kd.k32);
            run.addArg("-initrd");
            run.addArtifactArg(ipcbench);
            run.has_side_effects = true;
            // One at a time: runs in parallel would disturb each other.
            if (prev) |p| run.step.dependOn(p);
            prev = &run.step;
            report.addPrefixedFileArg(b.fmt("{s}=", .{kd.label}), log);
        }
        bench_ipc.dependOn(&report.step);
    }

    // ---- sel4test (M6) ------------------------------------------------------
    // seL4's own test suite, fetched and built by tools/ref/sel4test-*.sh into
    // .ref/sel4test with the reference kernel's exact config, run on both
    // kernels and compared test by test. Opt-in: it needs a network fetch the
    // first time, and sel4test's userland is C built with the host compiler.
    const sel4test_diff = b.addExecutable(.{
        .name = "sel4test-diff",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/sel4test-diff/main.zig"),
            .target = host,
            .optimize = .Debug,
        }),
    });
    const test_sel4test = b.step("test-sel4test", "Run sel4test on the reference kernel and zeL4 and compare the results");
    const sel4test_fetch = b.addSystemCommand(&.{ "sh", "tools/ref/sel4test-fetch.sh", sel4_src, ".ref/sel4test" });
    sel4test_fetch.has_side_effects = true;
    const build_st = b.addSystemCommand(&.{ "sh", "tools/ref/sel4test-build.sh", ".ref/sel4test", ".ref" });
    build_st.has_side_effects = true;
    build_st.step.dependOn(&sel4test_fetch.step);
    // Its config check reads the reference build's gen_config.json.
    build_st.step.dependOn(&ref_build.step);
    const sel4test_image = ".ref/sel4test/build/images/sel4test-driver-image-x86_64-pc99";
    {
        var logs: [2]std.Build.LazyPath = undefined;
        for ([_]std.Build.LazyPath{ ref_kernel32, kernel32 }, 0..) |k, i| {
            const run = b.addRunArtifact(qemu_check);
            run.setName(b.fmt("sel4test {s}", .{if (i == 0) "reference" else "zeL4"}));
            run.step.dependOn(&build_st.step);
            // The suite takes about 30 s under KVM; the emulator is slower.
            run.addArgs(&.{ "--expect", "Test suite ", "--timeout", if (kvm) "300" else "1800", "--linger-ms", "1000" });
            logs[i] = run.addPrefixedOutputFileArg("--save=", b.fmt("sel4test-{s}.log", .{if (i == 0) "ref" else "zel4"}));
            run.addArgs(&.{ "--", "qemu-system-x86_64" });
            // As sel4test's own simulate script: the `pc` machine with 3 GiB.
            // FRAMEEXPORTS0001 needs a 1 GiB frame, which q35's memory
            // layout (and smaller memory) does not leave to the test.
            var args = qemuArgs(qemu_cpu, kvm);
            args[1] = "pc";
            args[5] = "3G";
            run.addArgs(&args);
            run.addArg("-kernel");
            run.addFileArg(k);
            run.addArgs(&.{ "-initrd", sel4test_image });
            run.has_side_effects = true;
        }
        const diff = b.addRunArtifact(sel4test_diff);
        diff.addFileArg(logs[0]);
        diff.addFileArg(logs[1]);
        diff.has_side_effects = true;
        test_sel4test.dependOn(&diff.step);
    }

    // The SKIM window: the same sel4test image (its user code does not
    // depend on the option) on the SKIM-window reference and zeL4's
    // SKIM-window kernel.
    const test_sel4test_skim = b.step("test-sel4test-skim", "Run sel4test on the SKIM-window reference and zeL4's SKIM-window kernel and compare the results");
    {
        var logs: [2]std.Build.LazyPath = undefined;
        for ([_]std.Build.LazyPath{ ref_skim_kernel32, kernel_skim32 }, 0..) |k, i| {
            const run = b.addRunArtifact(qemu_check);
            run.setName(b.fmt("sel4test skim {s}", .{if (i == 0) "reference" else "zeL4"}));
            run.step.dependOn(&build_st.step);
            run.addArgs(&.{ "--expect", "Test suite ", "--timeout", if (kvm) "300" else "1800", "--linger-ms", "1000" });
            logs[i] = run.addPrefixedOutputFileArg("--save=", b.fmt("sel4test-skim-{s}.log", .{if (i == 0) "ref" else "zel4"}));
            run.addArgs(&.{ "--", "qemu-system-x86_64" });
            var args = qemuArgs(qemu_cpu, kvm);
            args[1] = "pc";
            args[5] = "3G";
            run.addArgs(&args);
            run.addArg("-kernel");
            run.addFileArg(k);
            run.addArgs(&.{ "-initrd", sel4test_image });
            run.has_side_effects = true;
        }
        const diff = b.addRunArtifact(sel4test_diff);
        diff.addFileArg(logs[0]);
        diff.addFileArg(logs[1]);
        diff.has_side_effects = true;
        test_sel4test_skim.dependOn(&diff.step);
    }

    // The same for the SMP configuration on four cores (M8).
    const test_sel4test_smp = b.step("test-sel4test-smp", "Run sel4test on the SMP reference and zeL4's SMP kernel, four cores, and compare the results (M8)");
    const build_st_smp = b.addSystemCommand(&.{ "sh", "tools/ref/sel4test-build.sh", ".ref/sel4test", ".ref", "smp" });
    build_st_smp.has_side_effects = true;
    build_st_smp.step.dependOn(&ref_smp_build.step);
    // Both builds install into the same .ref/venv.
    build_st_smp.step.dependOn(&build_st.step);
    {
        var logs: [2]std.Build.LazyPath = undefined;
        for ([_]std.Build.LazyPath{ ref_smp_kernel32, kernel_smp32 }, 0..) |k, i| {
            const run = b.addRunArtifact(qemu_check);
            run.setName(b.fmt("sel4test smp {s}", .{if (i == 0) "reference" else "zeL4"}));
            run.step.dependOn(&build_st_smp.step);
            run.addArgs(&.{ "--expect", "Test suite ", "--timeout", if (kvm) "300" else "1800", "--linger-ms", "1000" });
            logs[i] = run.addPrefixedOutputFileArg("--save=", b.fmt("sel4test-smp-{s}.log", .{if (i == 0) "ref" else "zel4"}));
            run.addArgs(&.{ "--", "qemu-system-x86_64" });
            var args = qemuArgs(qemu_cpu, kvm);
            args[1] = "pc";
            args[5] = "3G";
            run.addArgs(&args);
            run.addArgs(&.{ "-smp", "4", "-kernel" });
            run.addFileArg(k);
            run.addArgs(&.{ "-initrd", ".ref/sel4test/build-smp/images/sel4test-driver-image-x86_64-pc99" });
            run.has_side_effects = true;
        }
        const diff = b.addRunArtifact(sel4test_diff);
        diff.setName("sel4test-diff smp");
        diff.addFileArg(logs[0]);
        diff.addFileArg(logs[1]);
        diff.has_side_effects = true;
        test_sel4test_smp.dependOn(&diff.step);
    }
    // test-sel4test-skim also has the SMP configuration's sel4test image on
    // the SMP kernels with the SKIM window, four cores.
    {
        var logs: [2]std.Build.LazyPath = undefined;
        for ([_]std.Build.LazyPath{ ref_smp_skim_kernel32, kernel_smp_skim32 }, 0..) |k, i| {
            const run = b.addRunArtifact(qemu_check);
            run.setName(b.fmt("sel4test smp skim {s}", .{if (i == 0) "reference" else "zeL4"}));
            run.step.dependOn(&build_st_smp.step);
            run.addArgs(&.{ "--expect", "Test suite ", "--timeout", if (kvm) "300" else "1800", "--linger-ms", "1000" });
            logs[i] = run.addPrefixedOutputFileArg("--save=", b.fmt("sel4test-smp-skim-{s}.log", .{if (i == 0) "ref" else "zel4"}));
            run.addArgs(&.{ "--", "qemu-system-x86_64" });
            var args = qemuArgs(qemu_cpu, kvm);
            args[1] = "pc";
            args[5] = "3G";
            run.addArgs(&args);
            run.addArgs(&.{ "-smp", "4", "-kernel" });
            run.addFileArg(k);
            run.addArgs(&.{ "-initrd", ".ref/sel4test/build-smp/images/sel4test-driver-image-x86_64-pc99" });
            run.has_side_effects = true;
        }
        const diff = b.addRunArtifact(sel4test_diff);
        diff.setName("sel4test-diff smp skim");
        diff.addFileArg(logs[0]);
        diff.addFileArg(logs[1]);
        diff.has_side_effects = true;
        test_sel4test_skim.dependOn(&diff.step);
    }

    // The same for the IOMMU configuration, with QEMU's intel-iommu (M9): the
    // IOPT tests. intel-iommu needs the q35 machine, on which
    // FRAMEEXPORTS0001 fails on both kernels (see above); so does IOPT0008,
    // which takes four levels of I/O page tables for granted where the
    // kernels use three (PLAN.md, M9 step 3).
    const test_sel4test_iommu = b.step("test-sel4test-iommu", "Run sel4test on the IOMMU reference and zeL4's IOMMU kernel, with QEMU's intel-iommu, and compare the results (M9)");
    const build_st_iommu = b.addSystemCommand(&.{ "sh", "tools/ref/sel4test-build.sh", ".ref/sel4test", ".ref", "iommu" });
    build_st_iommu.has_side_effects = true;
    build_st_iommu.step.dependOn(&ref_iommu_build.step);
    // All the builds install into the same .ref/venv.
    build_st_iommu.step.dependOn(&build_st_smp.step);
    {
        var logs: [3]std.Build.LazyPath = undefined;
        for ([_]std.Build.LazyPath{ ref_iommu_kernel32, kernel_iommu32, kernel_iommu32 }, [_][]const u8{ "reference", "zeL4", "zeL4 amd-iommu" }, [_][]const u8{ "ref", "zel4", "zel4-amd" }, 0..) |k, kernel_name, file, i| {
            const run = b.addRunArtifact(qemu_check);
            run.setName(b.fmt("sel4test iommu {s}", .{kernel_name}));
            run.step.dependOn(&build_st_iommu.step);
            run.addArgs(&.{ "--expect", "Test suite ", "--timeout", if (kvm) "300" else "1800", "--linger-ms", "1000" });
            logs[i] = run.addPrefixedOutputFileArg("--save=", b.fmt("sel4test-iommu-{s}.log", .{file}));
            run.addArgs(&.{ "--", "qemu-system-x86_64" });
            var args = qemuArgs(qemu_cpu, kvm);
            args[5] = "3G";
            run.addArgs(&args);
            run.addArgs(if (i == 2) amd_iommu_args else &.{ "-device", "intel-iommu,intremap=off" });
            run.addArg("-kernel");
            run.addFileArg(k);
            run.addArgs(&.{ "-initrd", ".ref/sel4test/build-iommu/images/sel4test-driver-image-x86_64-pc99" });
            run.has_side_effects = true;
        }
        // zeL4 with AMD's IOMMU against the same reference run.
        for (logs[1..], [_][]const u8{ "sel4test-diff iommu", "sel4test-diff iommu amd-iommu" }) |log, diff_name| {
            const diff = b.addRunArtifact(sel4test_diff);
            diff.setName(diff_name);
            for ([_][]const u8{ "IOPT0001", "IOPT0002", "IOPT0004", "IOPT0008", "IOPT0009", "IOPT0011" }) |name|
                diff.addArgs(&.{ "--require", name });
            // Asks for a table's entries to be kept while it is unmapped.
            diff.addArgs(&.{ "--differs", "IOPT0011" });
            diff.addFileArg(logs[0]);
            diff.addFileArg(log);
            diff.has_side_effects = true;
            test_sel4test_iommu.dependOn(&diff.step);
        }
    }

    // M11: the PCI functions user/devices finds are QEMU's, by its monitor
    // (tools/pci-check), and both kernels print the same: on the machine the
    // other steps use, and on one with a device behind each kind of bridge.
    // There a process also gets the registers of QEMU's edu (step 4), and
    // another edu, behind the PCI bridge, and an e1000e interrupt (M12).
    const test_pci = b.step("test-pci", "Compare the PCI functions user/devices lists with QEMU's, on both kernels (M11)");
    for ([_]struct { name: []const u8, args: []const []const u8, least: []const u8, markers: []const []const u8 }{
        .{ .name = "plain", .args = &.{}, .least = "5", .markers = &.{} },
        .{ .name = "bridges", .args = &pci_devices, .least = "17", .markers = &.{ "ZEL4-RESET-OK", "ZEL4-EDU-OK", "ZEL4-MSI-OK", "ZEL4-DMAMEM-OK", "ZEL4-MSIX-OK", "ZEL4-E1000E-OK" } },
    }) |c| {
        const end_marker = "Kernel entry via";
        var logs: [2]std.Build.LazyPath = undefined;
        for ([_]std.Build.LazyPath{ ref_kernel32, kernel32 }, [_][]const u8{ "ref", "zel4" }, 0..) |k, kind, i| {
            const run = b.addRunArtifact(qemu_check);
            run.setName(b.fmt("pci {s} {s}", .{ c.name, kind }));
            for (c.markers) |marker| run.addArgs(&.{ "--expect", marker });
            run.addArgs(&.{ "--expect", "ZEL4-DEVICES-OK", "--expect", end_marker, "--timeout", "120", "--linger-ms", "500", "--monitor", "info pci" });
            logs[i] = run.addPrefixedOutputFileArg("--save=", b.fmt("pci-{s}-{s}.log", .{ c.name, kind }));
            const monitor = run.addPrefixedOutputFileArg("--monitor-save=", b.fmt("pci-{s}-{s}.monitor", .{ c.name, kind }));
            run.addArgs(&.{ "--", "qemu-system-x86_64" });
            run.addArgs(&qemuArgs(qemu_cpu, kvm));
            run.addArgs(c.args);
            run.addArg("-kernel");
            run.addFileArg(k);
            run.addArg("-initrd");
            run.addArtifactArg(up.devices);
            run.has_side_effects = true;
            test_pci.dependOn(pciCheck(b, pci_check, b.fmt("{s} {s}", .{ c.name, kind }), logs[i], monitor, c.least));
        }
        const diff = b.addRunArtifact(bootlog_diff);
        diff.setName(b.fmt("bootlog-diff pci {s}", .{c.name}));
        diff.addArg(end_marker);
        diff.addFileArg(logs[0]);
        diff.addFileArg(logs[1]);
        diff.has_side_effects = true;
        test_pci.dependOn(&diff.step);
    }

    // ---- GRUB/UEFI boot (M7) ------------------------------------------------
    // The same checks with the kernels booted by GRUB 2 (Multiboot 2) under
    // OVMF instead of QEMU's -kernel (Multiboot 1). GRUB takes the ELF64
    // images. The reference here is the patched build (tools/ref/patches;
    // PLAN.md, M7 step 2a). Each run gets its own ESP directory, which QEMU
    // serves to the firmware as a read-only FAT drive.
    const ovmf = b.option([]const u8, "ovmf", "OVMF firmware code image for the GRUB/UEFI steps") orelse "/usr/share/qemu/edk2-x86_64-code.fd";
    const ref_patched_build = b.addSystemCommand(&.{ "sh", "tools/ref/build.sh", sel4_src, ".ref", "patched" });
    ref_patched_build.has_side_effects = true;
    // Both runs of build.sh set up the same .ref/venv.
    ref_patched_build.step.dependOn(&ref_build.step);
    b.step("ref-patched", "Build the patched reference kernel used by the GRUB/UEFI steps").dependOn(&ref_patched_build.step);
    const grub = Grub{
        .efi = grubEfi(b),
        .ovmf = ovmf,
        .ref_kernel = b.path(".ref/build-patched/kernel.elf"),
        .ref_dep = &ref_patched_build.step,
        .zel4_kernel = kernel.getEmittedBin(),
    };

    const test_kernel_grub = b.step("test-kernel-grub", "Boot zeL4 through GRUB/UEFI with each root task on each baseline CPU model");
    for (cpus) |cpu| for (checks) |c| {
        test_kernel_grub.dependOn(grubRun(b, qemu_check, grub, false, cpu, kvm, c.task.getEmittedBin(), null, c.task.name, c.zel4_markers, null, null).step);
    };
    const test_ref_cpus_grub = b.step("test-ref-cpus-grub", "Boot the patched reference through GRUB/UEFI with each root task on each baseline CPU model");
    for (cpus) |cpu| for (checks) |c| {
        test_ref_cpus_grub.dependOn(grubRun(b, qemu_check, grub, true, cpu, kvm, c.task.getEmittedBin(), null, c.task.name, c.markers, null, null).step);
    };

    const test_bootlog_grub = b.step("test-bootlog-grub", "Compare zeL4's output with the patched reference's through GRUB/UEFI, boot log to halt");
    for (checks) |c| {
        const end_marker = "Kernel entry via";
        var logs: [2]std.Build.LazyPath = undefined;
        for ([_]bool{ true, false }, 0..) |is_ref, i| {
            // The halt report's last line has no newline: give it time to arrive.
            logs[i] = grubRun(b, qemu_check, grub, is_ref, qemu_cpu, kvm, c.task.getEmittedBin(), null, c.task.name, &.{end_marker}, .{
                .name = b.fmt("grub-{s}-{s}.log", .{ c.task.name, if (is_ref) "ref" else "zel4" }),
                .linger_ms = "500",
            }, null).log.?;
        }
        const diff = b.addRunArtifact(bootlog_diff);
        diff.setName(b.fmt("bootlog-diff grub {s}", .{c.task.name}));
        diff.addArg(end_marker);
        diff.addFileArg(logs[0]);
        diff.addFileArg(logs[1]);
        diff.has_side_effects = true;
        test_bootlog_grub.dependOn(&diff.step);
    }

    // M11: test-pci's machine with bridges, set up by other firmware (OVMF
    // puts 64-bit BARs above 4 GiB).
    const test_pci_grub = b.step("test-pci-grub", "test-pci through GRUB/UEFI (M11)");
    {
        const end_marker = "Kernel entry via";
        var grub_pci = grub;
        grub_pci.qemu_extra = &pci_devices;
        var logs: [2]std.Build.LazyPath = undefined;
        for ([_]bool{ true, false }, [_][]const u8{ "ref", "zel4" }, 0..) |is_ref, kind, i| {
            const r = grubRun(b, qemu_check, grub_pci, is_ref, qemu_cpu, kvm, up.devices.getEmittedBin(), null, up.devices.name, &.{ "ZEL4-DEVICES-OK", "ZEL4-RESET-OK", "ZEL4-EDU-OK", "ZEL4-MSI-OK", "ZEL4-DMAMEM-OK", "ZEL4-MSIX-OK", "ZEL4-E1000E-OK", end_marker }, .{
                .name = b.fmt("grub-pci-{s}.log", .{kind}),
                .linger_ms = "500",
                .monitor_name = b.fmt("grub-pci-{s}.monitor", .{kind}),
            }, null);
            logs[i] = r.log.?;
            test_pci_grub.dependOn(pciCheck(b, pci_check, b.fmt("grub {s}", .{kind}), r.log.?, r.monitor.?, "18"));
        }
        const diff = b.addRunArtifact(bootlog_diff);
        diff.setName("bootlog-diff grub pci");
        diff.addArg(end_marker);
        diff.addFileArg(logs[0]);
        diff.addFileArg(logs[1]);
        diff.has_side_effects = true;
        test_pci_grub.dependOn(&diff.step);
    }

    // sel4test for the GRUB runs: a copy patched to find its timer through
    // the RSDP in the bootinfo (tools/ref/sel4test-patches; PLAN.md, M7).
    const sel4test_patch = b.addSystemCommand(&.{ "sh", "tools/ref/sel4test-patch.sh", ".ref/sel4test", ".ref/sel4test-patched" });
    sel4test_patch.has_side_effects = true;
    sel4test_patch.step.dependOn(&sel4test_fetch.step);
    const build_st_patched = b.addSystemCommand(&.{ "sh", "tools/ref/sel4test-build.sh", ".ref/sel4test-patched", ".ref" });
    build_st_patched.has_side_effects = true;
    build_st_patched.step.dependOn(&sel4test_patch.step);
    // Both builds install into the same .ref/venv.
    build_st_patched.step.dependOn(&build_st.step);
    const sel4test_patched_image = ".ref/sel4test-patched/build/images/sel4test-driver-image-x86_64-pc99";
    b.step("sel4test-patched", "Build the patched sel4test used by test-sel4test-grub").dependOn(&build_st_patched.step);

    const test_sel4test_grub = b.step("test-sel4test-grub", "Run the patched sel4test through GRUB/UEFI on the patched reference and zeL4 and compare the results");
    var sel4test_grub_logs: [2]std.Build.LazyPath = undefined;
    {
        const logs = &sel4test_grub_logs;
        for ([_]bool{ true, false }, 0..) |is_ref, i| {
            const r = grubRun(b, qemu_check, grub, is_ref, qemu_cpu, kvm, b.path(sel4test_patched_image), &build_st_patched.step, "sel4test", &.{"Test suite "}, .{
                .name = b.fmt("grub-sel4test-{s}.log", .{if (is_ref) "ref" else "zel4"}),
                .linger_ms = "1000",
            }, null);
            logs[i] = r.log.?;
        }
        const diff = b.addRunArtifact(sel4test_diff);
        diff.setName("sel4test-diff grub");
        diff.addFileArg(logs[0]);
        diff.addFileArg(logs[1]);
        diff.has_side_effects = true;
        test_sel4test_grub.dependOn(&diff.step);
    }
    // The SMP configuration through GRUB (M8): each root task with four and
    // eight CPUs, and sel4test with four, against the patched SMP reference.
    const ref_patched_smp_build = b.addSystemCommand(&.{ "sh", "tools/ref/build.sh", sel4_src, ".ref", "patched-smp" });
    ref_patched_smp_build.has_side_effects = true;
    ref_patched_smp_build.step.dependOn(&ref_build.step);
    b.step("ref-patched-smp", "Build the patched reference kernel in the SMP configuration, for the GRUB/UEFI steps (M8)").dependOn(&ref_patched_smp_build.step);
    var grub_smp = grub;
    grub_smp.ref_kernel = b.path(".ref/build-patched-smp/kernel.elf");
    grub_smp.ref_dep = &ref_patched_smp_build.step;
    grub_smp.zel4_kernel = kernel_smp.getEmittedBin();
    const test_bootlog_smp_grub = b.step("test-bootlog-smp-grub", "Compare zeL4's SMP kernel with the patched SMP reference through GRUB/UEFI, boot log to halt, -smp 4 and 8 (M8)");
    for ([_][]const u8{ "4", "8" }) |n| {
        grub_smp.qemu_extra = b.allocator.dupe([]const u8, &.{ "-smp", n }) catch @panic("OOM");
        for ([_]*std.Build.Step.Compile{ smp.stub, smp.bidump, smp.tests, smp.hello, smp.caps, smp.alloc, smp.spawn, smp.devices, smp.kwindow }) |task| {
            const end_marker = "Kernel entry via";
            var logs: [2]std.Build.LazyPath = undefined;
            for ([_]bool{ true, false }, 0..) |is_ref, i| {
                logs[i] = grubRun(b, qemu_check, grub_smp, is_ref, qemu_cpu, kvm, task.getEmittedBin(), null, task.name, &.{end_marker}, .{
                    .name = b.fmt("grub-{s}-smp{s}-{s}.log", .{ task.name, n, if (is_ref) "ref" else "zel4" }),
                    .linger_ms = "500",
                }, null).log.?;
            }
            const diff = b.addRunArtifact(bootlog_diff);
            diff.setName(b.fmt("bootlog-diff grub smp{s} {s}", .{ n, task.name }));
            diff.addArg(end_marker);
            diff.addFileArg(logs[0]);
            diff.addFileArg(logs[1]);
            diff.has_side_effects = true;
            test_bootlog_smp_grub.dependOn(&diff.step);
        }
    }
    const test_sel4test_smp_grub = b.step("test-sel4test-smp-grub", "Run the patched sel4test through GRUB/UEFI on the patched SMP reference and zeL4's SMP kernel, four cores, and compare the results (M8)");
    // Also on the PIT (see test-sel4test-pit-grub), as on the test machine.
    const test_sel4test_smp_pit_grub = b.step("test-sel4test-smp-pit-grub", "test-sel4test-smp-grub with QEMU's HPET off (the PIT) (M8)");
    const sel4test_patched_smp_image = ".ref/sel4test-patched/build-smp/images/sel4test-driver-image-x86_64-pc99";
    const build_st_patched_smp = b.addSystemCommand(&.{ "sh", "tools/ref/sel4test-build.sh", ".ref/sel4test-patched", ".ref", "smp" });
    build_st_patched_smp.has_side_effects = true;
    build_st_patched_smp.step.dependOn(&ref_smp_build.step);
    build_st_patched_smp.step.dependOn(&build_st_patched.step);
    build_st_patched_smp.step.dependOn(&build_st_smp.step);
    var sel4test_smp_grub_ref_log: std.Build.LazyPath = undefined;
    for ([_]bool{ false, true }) |pit| {
        const name = if (pit) "smp-pit" else "smp";
        grub_smp.qemu_extra = if (pit) &.{ "-machine", "hpet=off", "-smp", "4" } else &.{ "-smp", "4" };
        var logs: [2]std.Build.LazyPath = undefined;
        for ([_]bool{ true, false }, 0..) |is_ref, i| {
            logs[i] = grubRun(b, qemu_check, grub_smp, is_ref, qemu_cpu, kvm, b.path(sel4test_patched_smp_image), &build_st_patched_smp.step, "sel4test", &.{"Test suite "}, .{
                .name = b.fmt("grub-sel4test-{s}-{s}.log", .{ name, if (is_ref) "ref" else "zel4" }),
                .linger_ms = "1000",
            }, null).log.?;
        }
        if (!pit) sel4test_smp_grub_ref_log = logs[0];
        const diff = b.addRunArtifact(sel4test_diff);
        diff.setName(b.fmt("sel4test-diff grub {s}", .{name}));
        diff.addFileArg(logs[0]);
        diff.addFileArg(logs[1]);
        diff.has_side_effects = true;
        (if (pit) test_sel4test_smp_pit_grub else test_sel4test_smp_grub).dependOn(&diff.step);
    }

    // sel4test with its timer on the PIT, as on the test machine, whose
    // HPET is 32-bit (tools/ref/sel4test-patches/0002; PLAN.md, M7 step 6):
    // QEMU's HPET is always 64-bit, so the runs turn it off, and with no
    // HPET in the ACPI tables sel4test uses the PIT. Both kernels' results
    // must agree.
    const test_sel4test_pit_grub = b.step("test-sel4test-pit-grub", "Run the patched sel4test through GRUB/UEFI with QEMU's HPET off (the PIT) on the patched reference and zeL4 and compare the results");
    {
        var grub_pit = grub;
        grub_pit.qemu_extra = &.{ "-machine", "hpet=off" };
        var logs: [2]std.Build.LazyPath = undefined;
        for ([_]bool{ true, false }, 0..) |is_ref, i| {
            const r = grubRun(b, qemu_check, grub_pit, is_ref, qemu_cpu, kvm, b.path(sel4test_patched_image), &build_st_patched.step, "sel4test", &.{"Test suite "}, .{
                .name = b.fmt("grub-sel4test-pit-{s}.log", .{if (is_ref) "ref" else "zel4"}),
                .linger_ms = "1000",
            }, null);
            logs[i] = r.log.?;
        }
        const diff = b.addRunArtifact(sel4test_diff);
        diff.setName("sel4test-diff grub pit");
        diff.addFileArg(logs[0]);
        diff.addFileArg(logs[1]);
        diff.has_side_effects = true;
        test_sel4test_pit_grub.dependOn(&diff.step);
    }

    // The framebuffer console (PLAN.md, M7 step 4): with fb_console on both
    // kernels, the serial output must still equal the reference's, and
    // zeL4's screen at the end must be its serial output as the console
    // draws it, in OVMF's default mode (800x600, 24 bpp: 1x glyphs), a large
    // one (1920x1080, 32 bpp: 2x glyphs) and a tall one (1280x2048, 32 bpp,
    // 128 rows: stub's whole output, with the lines kept from before the
    // console started and the tabs of the memory map, fits without wrapping;
    // QEMU's VGA offers the mode to OVMF through xres/yres).
    const fbcon_check = b.addExecutable(.{
        .name = "fbcon-check",
        .root_module = fbcon_check_mod,
    });
    const test_fbcon_grub = b.step("test-fbcon-grub", "zeL4's framebuffer console through GRUB/UEFI: serial output as the reference's, screen as the serial log");
    const fb_modes = [_]struct { name: []const u8, gfx: []const u8, qemu: []const []const u8 }{
        .{ .name = "default", .gfx = "", .qemu = &.{} },
        .{ .name = "1920x1080x32", .gfx = "set gfxpayload=1920x1080x32", .qemu = &.{} },
        .{ .name = "1280x2048x32", .gfx = "set gfxpayload=1280x2048x32", .qemu = &.{ "-vga", "none", "-device", "VGA,xres=1280,yres=2048,vgamem_mb=32" } },
    };
    var zel4_fb_logs: [fb_modes.len][checks.len]std.Build.LazyPath = undefined;
    for (fb_modes, 0..) |mode, mi| for (checks, 0..) |c, ci| {
        const end_marker = "Kernel entry via";
        var logs: [2]std.Build.LazyPath = undefined;
        var screen: std.Build.LazyPath = undefined;
        for ([_]bool{ true, false }, 0..) |is_ref, i| {
            const kname = if (is_ref) "ref" else "zel4";
            const r = grubRun(b, qemu_check, grub, is_ref, qemu_cpu, kvm, c.task.getEmittedBin(), null, c.task.name, &.{end_marker}, .{
                .name = b.fmt("grub-fb-{s}-{s}-{s}.log", .{ mode.name, c.task.name, kname }),
                .linger_ms = "500",
            }, .{
                .gfx = mode.gfx,
                .qemu = mode.qemu,
                .screendump = if (is_ref) null else b.fmt("grub-fb-{s}-{s}.ppm", .{ mode.name, c.task.name }),
            });
            logs[i] = r.log.?;
            if (!is_ref) screen = r.screen.?;
        }
        zel4_fb_logs[mi][ci] = logs[1];
        const diff = b.addRunArtifact(bootlog_diff);
        diff.setName(b.fmt("bootlog-diff fb {s} {s}", .{ mode.name, c.task.name }));
        diff.addArg(end_marker);
        diff.addFileArg(logs[0]);
        diff.addFileArg(logs[1]);
        diff.has_side_effects = true;
        test_fbcon_grub.dependOn(&diff.step);
        const check = b.addRunArtifact(fbcon_check);
        check.setName(b.fmt("fbcon-check {s} {s}", .{ mode.name, c.task.name }));
        check.addFileArg(logs[1]);
        check.addFileArg(screen);
        check.has_side_effects = true;
        test_fbcon_grub.dependOn(&check.step);
    };
    // sel4test on zeL4 with the console on, in the default mode: its output
    // goes through SysDebugPutChar (LibSel4PlatSupportUseDebugPutChar), so
    // it is drawn too, and its results must still equal the reference's.
    {
        const r = grubRun(b, qemu_check, grub, false, qemu_cpu, kvm, b.path(sel4test_patched_image), &build_st_patched.step, "sel4test", &.{"Test suite "}, .{
            .name = "grub-fb-sel4test-zel4.log",
            .linger_ms = "1000",
        }, .{ .gfx = "", .qemu = &.{}, .screendump = "grub-fb-sel4test.ppm" });
        const diff = b.addRunArtifact(sel4test_diff);
        diff.setName("sel4test-diff fb");
        diff.addFileArg(sel4test_grub_logs[0]);
        diff.addFileArg(r.log.?);
        diff.has_side_effects = true;
        test_fbcon_grub.dependOn(&diff.step);
        const check = b.addRunArtifact(fbcon_check);
        check.setName("fbcon-check sel4test");
        check.addFileArg(r.log.?);
        check.addFileArg(r.screen.?);
        check.has_side_effects = true;
        test_fbcon_grub.dependOn(&check.step);
    }

    // The reference with the same console, a C copy of zeL4's
    // (tools/ref/fb-patches; .ref/build-patched-fb), for the test machine:
    // in the same modes, its serial output must equal zeL4's and its screen
    // its serial log; and sel4test's results must equal the reference's.
    // The other GRUB steps keep .ref/build-patched.
    const ref_fb_build = b.addSystemCommand(&.{ "sh", "tools/ref/build.sh", sel4_src, ".ref", "patched-fb" });
    ref_fb_build.has_side_effects = true;
    ref_fb_build.step.dependOn(&ref_build.step);
    b.step("ref-patched-fb", "Build the reference with the framebuffer console (tools/ref/fb-patches), for the test machine").dependOn(&ref_fb_build.step);
    var grub_fb = grub;
    grub_fb.ref_kernel = b.path(".ref/build-patched-fb/kernel.elf");
    grub_fb.ref_dep = &ref_fb_build.step;
    // Both consoles with their own mapping (fb_console_remap), the path a
    // framebuffer above 4 GiB takes (PLAN.md, M7): QEMU puts every
    // framebuffer below 4 GiB, so the option forces it. In the 2x and tall
    // modes (VGA, 2 MiB-aligned) and with ramfb (OVMF's framebuffer in RAM,
    // not 2 MiB-aligned), each root task: serial output equal between the
    // kernels, each screen equal to its serial log.
    const test_fbcon_remap_grub = b.step("test-fbcon-remap-grub", "Both framebuffer consoles with their own mapping (fb_console_remap) through GRUB/UEFI: serial output equal, screens as the serial logs");
    {
        const remap_modes = [_]struct { name: []const u8, gfx: []const u8, qemu: []const []const u8 }{
            .{ .name = fb_modes[1].name, .gfx = fb_modes[1].gfx, .qemu = fb_modes[1].qemu },
            .{ .name = fb_modes[2].name, .gfx = fb_modes[2].gfx, .qemu = fb_modes[2].qemu },
            .{ .name = "ramfb", .gfx = "", .qemu = &.{ "-vga", "none", "-device", "ramfb" } },
        };
        for (remap_modes) |mode| for (checks) |c| {
            const end_marker = "Kernel entry via";
            var logs: [2]std.Build.LazyPath = undefined;
            for ([_]bool{ true, false }, 0..) |is_ref, i| {
                const kname = if (is_ref) "ref" else "zel4";
                const r = grubRun(b, qemu_check, grub_fb, is_ref, qemu_cpu, kvm, c.task.getEmittedBin(), null, c.task.name, &.{end_marker}, .{
                    .name = b.fmt("grub-fbremap-{s}-{s}-{s}.log", .{ mode.name, c.task.name, kname }),
                    .linger_ms = "500",
                }, .{
                    .gfx = mode.gfx,
                    .qemu = mode.qemu,
                    .screendump = b.fmt("grub-fbremap-{s}-{s}-{s}.ppm", .{ mode.name, c.task.name, kname }),
                    .cmdline = " fb_console_remap",
                });
                logs[i] = r.log.?;
                const check = b.addRunArtifact(fbcon_check);
                check.setName(b.fmt("fbcon-check remap {s} {s} {s}", .{ mode.name, c.task.name, kname }));
                check.addFileArg(r.log.?);
                check.addFileArg(r.screen.?);
                check.has_side_effects = true;
                test_fbcon_remap_grub.dependOn(&check.step);
            }
            const diff = b.addRunArtifact(bootlog_diff);
            diff.setName(b.fmt("bootlog-diff remap {s} {s}", .{ mode.name, c.task.name }));
            diff.addArg(end_marker);
            diff.addFileArg(logs[0]);
            diff.addFileArg(logs[1]);
            diff.has_side_effects = true;
            test_fbcon_remap_grub.dependOn(&diff.step);
        };
    }
    const test_fbcon_ref_grub = b.step("test-fbcon-ref-grub", "The reference's framebuffer console through GRUB/UEFI: serial output as zeL4's, screen as the serial log");
    for (fb_modes, 0..) |mode, mi| for (checks, 0..) |c, ci| {
        const end_marker = "Kernel entry via";
        const r = grubRun(b, qemu_check, grub_fb, true, qemu_cpu, kvm, c.task.getEmittedBin(), null, c.task.name, &.{end_marker}, .{
            .name = b.fmt("grub-fbref-{s}-{s}.log", .{ mode.name, c.task.name }),
            .linger_ms = "500",
        }, .{ .gfx = mode.gfx, .qemu = mode.qemu, .screendump = b.fmt("grub-fbref-{s}-{s}.ppm", .{ mode.name, c.task.name }) });
        const diff = b.addRunArtifact(bootlog_diff);
        diff.setName(b.fmt("bootlog-diff fbref {s} {s}", .{ mode.name, c.task.name }));
        diff.addArg(end_marker);
        diff.addFileArg(r.log.?);
        diff.addFileArg(zel4_fb_logs[mi][ci]);
        diff.has_side_effects = true;
        test_fbcon_ref_grub.dependOn(&diff.step);
        const check = b.addRunArtifact(fbcon_check);
        check.setName(b.fmt("fbcon-check fbref {s} {s}", .{ mode.name, c.task.name }));
        check.addFileArg(r.log.?);
        check.addFileArg(r.screen.?);
        check.has_side_effects = true;
        test_fbcon_ref_grub.dependOn(&check.step);
    };
    {
        const r = grubRun(b, qemu_check, grub_fb, true, qemu_cpu, kvm, b.path(sel4test_patched_image), &build_st_patched.step, "sel4test", &.{"Test suite "}, .{
            .name = "grub-fbref-sel4test.log",
            .linger_ms = "1000",
        }, .{ .gfx = "", .qemu = &.{}, .screendump = "grub-fbref-sel4test.ppm" });
        const diff = b.addRunArtifact(sel4test_diff);
        diff.setName("sel4test-diff fbref");
        diff.addFileArg(sel4test_grub_logs[0]);
        diff.addFileArg(r.log.?);
        diff.has_side_effects = true;
        test_fbcon_ref_grub.dependOn(&diff.step);
        const check = b.addRunArtifact(fbcon_check);
        check.setName("fbcon-check fbref sel4test");
        check.addFileArg(r.log.?);
        check.addFileArg(r.screen.?);
        check.has_side_effects = true;
        test_fbcon_ref_grub.dependOn(&check.step);
    }

    // ---- USB stick (M7 step 5) ---------------------------------------------
    // `zig build usb` writes the boot partition tree for the test machine to
    // zig-out/usb: GRUB and a menu of kernels and root tasks, all with the
    // framebuffer console. It is copied to a FAT32 stick by hand. `test-usb` boots that tree in QEMU, choosing each entry
    // through an optional boot/zel4/test.cfg that only the test adds.
    // The menu has zeL4's SKIM-window kernel (for Intel parts that report
    // Meltdown) with tests, kwindow and the patched sel4test (built on first
    // use, which fetches it), and the IPC benchmark on two SKIM-window kernels
    // without the debug build, at the top level. With `-Dusb-all` the
    // entries of the runs already done come after them: zeL4's IOMMU configuration with each
    // root task (M9 step 6; the reference does not know the test machine's
    // IOMMU), zeL4 and each root task and the patched
    // sel4test, the same for the reference kernel with the framebuffer
    // console (.ref/build-patched-fb), whose screens can then be compared
    // with zeL4's on the test machine, and a submenu "4 cores" with the same
    // for the SMP configuration (M8 step 9) and zeL4's alone with the checks
    // the reference fails (races). Last comes a submenu with the IPC
    // benchmark on all the kernels of bench-ipc; the reference's have the
    // framebuffer console.
    const usb_all = b.option(bool, "usb-all", "USB stick: the entries of the hardware runs (M7, M8, M9) and the whole IPC benchmark, not only zeL4 without the debug build") orelse false;
    const ref_fb_smp_build = b.addSystemCommand(&.{ "sh", "tools/ref/build.sh", sel4_src, ".ref", "patched-fb-smp" });
    ref_fb_smp_build.has_side_effects = true;
    ref_fb_smp_build.step.dependOn(&ref_build.step);
    b.step("ref-patched-fb-smp", "Build the reference with the framebuffer console in the SMP configuration, for the test machine (M8)").dependOn(&ref_fb_smp_build.step);
    const UsbTask = struct { title: []const u8, rt: std.Build.LazyPath, markers: []const []const u8, ref_markers: ?[]const []const u8 };
    const sel4test_markers: []const []const u8 = &.{"Test suite "};
    const all_usb_groups = [_]struct { smp: bool, iommu: bool = false, suffix: []const u8, kernel: std.Build.LazyPath, ref: ?std.Build.LazyPath, tasks: []const UsbTask }{
        .{ .smp = false, .iommu = true, .suffix = "-iommu", .kernel = kernel_iommu.getEmittedBin(), .ref = null, .tasks = &.{
            .{ .title = "stub", .rt = iommu.stub.getEmittedBin(), .markers = checks[0].zel4_markers, .ref_markers = null },
            .{ .title = "bidump", .rt = iommu.bidump.getEmittedBin(), .markers = checks[1].zel4_markers, .ref_markers = null },
            .{ .title = "tests", .rt = iommu.tests.getEmittedBin(), .markers = checks[2].zel4_markers, .ref_markers = null },
            .{ .title = "hello", .rt = iommu.hello.getEmittedBin(), .markers = checks[3].zel4_markers, .ref_markers = null },
            .{ .title = "hda", .rt = iommu.hda.?.getEmittedBin(), .markers = &.{"ZEL4-HDA-OK"}, .ref_markers = null },
        } },
        .{ .smp = false, .suffix = "", .kernel = grub.zel4_kernel, .ref = grub_fb.ref_kernel, .tasks = &.{
            .{ .title = "stub", .rt = stub.getEmittedBin(), .markers = checks[0].zel4_markers, .ref_markers = checks[0].markers },
            .{ .title = "bidump", .rt = bidump.getEmittedBin(), .markers = checks[1].zel4_markers, .ref_markers = checks[1].markers },
            .{ .title = "tests", .rt = tests.getEmittedBin(), .markers = checks[2].zel4_markers, .ref_markers = checks[2].markers },
            .{ .title = "hello", .rt = hello.getEmittedBin(), .markers = checks[3].zel4_markers, .ref_markers = checks[3].markers },
            .{ .title = "sel4test", .rt = b.path(sel4test_patched_image), .markers = sel4test_markers, .ref_markers = sel4test_markers },
        } },
        .{ .smp = true, .suffix = "-smp", .kernel = kernel_smp.getEmittedBin(), .ref = b.path(".ref/build-patched-fb-smp/kernel.elf"), .tasks = &.{
            .{ .title = "stub", .rt = smp.stub.getEmittedBin(), .markers = checks[0].zel4_markers, .ref_markers = checks[0].markers },
            .{ .title = "bidump", .rt = smp.bidump.getEmittedBin(), .markers = checks[1].zel4_markers, .ref_markers = checks[1].markers },
            .{ .title = "tests", .rt = smp.tests.getEmittedBin(), .markers = checks[2].zel4_markers, .ref_markers = checks[2].markers },
            .{ .title = "hello", .rt = smp.hello.getEmittedBin(), .markers = checks[3].zel4_markers, .ref_markers = checks[3].markers },
            .{ .title = "sel4test", .rt = b.path(sel4test_patched_smp_image), .markers = sel4test_markers, .ref_markers = sel4test_markers },
            .{ .title = "races", .rt = smp.races.?.getEmittedBin(), .markers = &.{"ZEL4-RACES-OK"}, .ref_markers = null },
        } },
    };
    const usb_groups: []const @TypeOf(all_usb_groups[0]) = if (usb_all) &all_usb_groups else all_usb_groups[0..0];
    // `select` is the entry's GRUB menu path.
    const UsbEntry = struct { kernel: []const u8, title: []const u8, smp: bool, iommu: bool, suffix: []const u8, select: []const u8, markers: []const []const u8 };
    var usb_entries: std.ArrayList(UsbEntry) = .empty;
    const usb_tree = b.addWriteFiles();
    if (usb_all) for ([_]*std.Build.Step{ &build_st_patched.step, &build_st_patched_smp.step, &ref_fb_build.step, &ref_fb_smp_build.step }) |s| usb_tree.step.dependOn(s);
    _ = usb_tree.addCopyFile(grub.efi, "EFI/BOOT/BOOTX64.EFI");
    // Of what is in amdgpu-skim.
    usb_tree.step.dependOn(&amd_firmware_fetch.step);
    _ = usb_tree.addCopyFile(b.path(".ref/amd-firmware/LICENSE.amdgpu"), "boot/zel4/LICENSE.amdgpu");
    {
        var cfg: std.ArrayList(u8) = .empty;
        cfg.appendSlice(b.allocator, usb_cfg_head) catch @panic("OOM");
        var top_level: usize = 0;
        // The SKIM window's kernel (Intel parts that report Meltdown, such
        // as the i5-6300U): first, at the top level, in both menus.
        _ = usb_tree.addCopyFile(kernel_skim.getEmittedBin(), "boot/zel4/kernel-skim");
        usb_tree.step.dependOn(&build_st_patched.step);
        for ([_]struct { title: []const u8, rt: std.Build.LazyPath, markers: []const []const u8 }{
            .{ .title = "init", .rt = up.init_stick.getEmittedBin(), .markers = &.{ "services for keyboard: 2", "it reads: stop\r\n  at ", "lines: 2, the last one ", "after the first crashed: yes; after the second hung: yes", "Take a photo now", "init: failures of services: 2", "ZEL4-INIT-OK" } },
            .{ .title = "keyboard", .rt = up.keyboard_paged.getEmittedBin(), .markers = &.{ "reports too short: 0;", "the line: right; held: told again 11 times", "its driver replaced: yes; keys let go then: 1; lines after that: 1, with 9 characters", "USB controllers: 2, started: 2, ports with a device: 3, keyboards: 3", "ZEL4-KEYBOARD-OK" } },
            .{ .title = "devices", .rt = up.devices_paged.getEmittedBin(), .markers = &.{"ZEL4-DEVICES-OK"} },
            .{ .title = "amdgpu", .rt = up.amdgpu_paged.getEmittedBin(), .markers = &.{"ZEL4-AMDGPU-OK"} },
            .{ .title = "tests", .rt = tests.getEmittedBin(), .markers = checks[2].zel4_markers },
            .{ .title = "kwindow", .rt = kwindow_task.getEmittedBin(), .markers = kwin_skim_markers },
            .{ .title = "sel4test", .rt = b.path(sel4test_patched_image), .markers = sel4test_markers },
        }) |t| {
            _ = usb_tree.addCopyFile(t.rt, b.fmt("boot/zel4/{s}-skim", .{t.title}));
            cfg.appendSlice(b.allocator, b.fmt(
                \\menuentry "zeL4 SKIM: {s}" {{
                \\    multiboot2 /boot/zel4/kernel-skim console_port=0x3f8 debug_port=0x3f8 fb_console
                \\    module2 /boot/zel4/{s}-skim
                \\    boot
                \\}}
                \\
            , .{ t.title, t.title })) catch @panic("OOM");
            usb_entries.append(b.allocator, .{ .kernel = "zeL4", .title = t.title, .smp = false, .iommu = false, .suffix = "-skim", .select = b.fmt("{d}", .{top_level}), .markers = t.markers }) catch @panic("OOM");
            top_level += 1;
        }
        // And the SMP configuration's, four cores, with races too.
        _ = usb_tree.addCopyFile(kernel_smp_skim.getEmittedBin(), "boot/zel4/kernel-smp-skim");
        usb_tree.step.dependOn(&build_st_patched_smp.step);
        for ([_]struct { title: []const u8, rt: std.Build.LazyPath, markers: []const []const u8 }{
            .{ .title = "tests", .rt = smp.tests.getEmittedBin(), .markers = checks[2].zel4_markers },
            .{ .title = "kwindow", .rt = smp.kwindow.getEmittedBin(), .markers = kwin_skim_markers },
            .{ .title = "races", .rt = smp.races.?.getEmittedBin(), .markers = &.{"ZEL4-RACES-OK"} },
            .{ .title = "sel4test", .rt = b.path(sel4test_patched_smp_image), .markers = sel4test_markers },
        }) |t| {
            _ = usb_tree.addCopyFile(t.rt, b.fmt("boot/zel4/{s}-smp-skim", .{t.title}));
            cfg.appendSlice(b.allocator, b.fmt(
                \\menuentry "zeL4 SKIM 4 cores: {s}" {{
                \\    multiboot2 /boot/zel4/kernel-smp-skim console_port=0x3f8 debug_port=0x3f8 fb_console
                \\    module2 /boot/zel4/{s}-smp-skim
                \\    boot
                \\}}
                \\
            , .{ t.title, t.title })) catch @panic("OOM");
            usb_entries.append(b.allocator, .{ .kernel = "zeL4", .title = t.title, .smp = true, .iommu = false, .suffix = "-smp-skim", .select = b.fmt("{d}", .{top_level}), .markers = t.markers }) catch @panic("OOM");
            top_level += 1;
        }
        for (usb_groups) |g| {
            const submenu_title: ?[]const u8 = if (g.smp) "4 cores" else null;
            _ = usb_tree.addCopyFile(g.kernel, b.fmt("boot/zel4/kernel{s}", .{g.suffix}));
            if (g.ref) |ref| _ = usb_tree.addCopyFile(ref, b.fmt("boot/zel4/kernel-ref{s}", .{g.suffix}));
            for (g.tasks) |t| _ = usb_tree.addCopyFile(t.rt, b.fmt("boot/zel4/{s}{s}", .{ t.title, g.suffix }));
            const label = if (g.smp) " 4 cores" else if (g.iommu) " IOMMU" else "";
            const submenu = top_level;
            if (submenu_title) |title| cfg.appendSlice(b.allocator, b.fmt("submenu \"{s}\" {{\n", .{title})) catch @panic("OOM");
            var index: usize = if (submenu_title != null) 0 else top_level;
            for ([_]bool{ false, true }) |is_ref| for (g.tasks) |t| {
                const markers = if (is_ref) t.ref_markers orelse continue else t.markers;
                const kname = if (is_ref) "reference" else "zeL4";
                cfg.appendSlice(b.allocator, b.fmt(
                    \\menuentry "{s}{s}: {s}" {{
                    \\    multiboot2 /boot/zel4/kernel{s}{s} console_port=0x3f8 debug_port=0x3f8 fb_console
                    \\    module2 /boot/zel4/{s}{s}
                    \\    boot
                    \\}}
                    \\
                , .{ kname, label, t.title, if (is_ref) "-ref" else "", g.suffix, t.title, g.suffix })) catch @panic("OOM");
                usb_entries.append(b.allocator, .{
                    .kernel = kname,
                    .title = t.title,
                    .smp = g.smp,
                    .iommu = g.iommu,
                    .suffix = g.suffix,
                    .select = if (submenu_title != null) b.fmt("{d}>{d}", .{ submenu, index }) else b.fmt("{d}", .{index}),
                    .markers = markers,
                }) catch @panic("OOM");
                index += 1;
            };
            if (submenu_title != null) cfg.appendSlice(b.allocator, "}\n") catch @panic("OOM");
            top_level = if (submenu_title != null) top_level + 1 else index;
        }
        // The IPC benchmark: one root task, several kernels.
        _ = usb_tree.addCopyFile(ipcbench.getEmittedBin(), "boot/zel4/ipcbench");
        // The SKIM window's kernels without the debug build, at the top
        // level; with -Dusb-all also all the kernels of bench-ipc, in a
        // submenu.
        for ([_]struct { mode: std.builtin.OptimizeMode, name: []const u8 }{ .{ .mode = .ReleaseFast, .name = "ReleaseFast" }, .{ .mode = .ReleaseSafe, .name = "ReleaseSafe" } }) |bm| {
            const mode = bm.mode;
            var skim_release = zconfig.release;
            skim_release.kernel_skim_window = true;
            const opts = b.addOptions();
            skim_release.addOptions(opts);
            const file = b.fmt("zel4-skim-nodebug-{s}", .{bm.name});
            const k = zel4Kernel(b, b.fmt("{s}-kernel", .{file}), mode, .{
                .skim = true,
                .target = kernel_target,
                .options = opts,
                .api = release.api,
                .bitfields = &release.bitfields,
            });
            _ = usb_tree.addCopyFile(k.getEmittedBin(), b.fmt("boot/zel4/bench-{s}", .{file}));
            cfg.appendSlice(b.allocator, b.fmt(
                \\menuentry "zeL4 SKIM {s}, no debug: IPC benchmark" {{
                \\    multiboot2 /boot/zel4/bench-{s} console_port=0x3f8 debug_port=0x3f8 fb_console
                \\    module2 /boot/zel4/ipcbench
                \\    boot
                \\}}
                \\
            , .{ bm.name, file })) catch @panic("OOM");
            usb_entries.append(b.allocator, .{ .kernel = file, .title = "ipcbench", .smp = false, .iommu = false, .suffix = "", .select = b.fmt("{d}", .{top_level}), .markers = &.{"ZEL4-IPCBENCH-OK"} }) catch @panic("OOM");
            top_level += 1;
        }
        if (usb_all) cfg.appendSlice(b.allocator, "submenu \"IPC benchmark\" {\n") catch @panic("OOM");
        const BenchEntry = struct { label: []const u8, file: []const u8, kernel: std.Build.LazyPath, markers: []const []const u8 };
        var bench_buf: [8]BenchEntry = undefined;
        var bench_n: usize = 0;
        const bench_markers: []const []const u8 = &.{"ZEL4-IPCBENCH-OK"};
        // With the fastpath first; the debug builds' halt report shows it
        // was taken (the others have no halt report).
        const zel4_order: []const usize = if (usb_all) &.{ 1, 2, 4, 3, 0 } else &.{};
        for (zel4_order) |from| {
            const zk = zel4_bench[from];
            bench_buf[bench_n] = .{
                .label = zk.label,
                .file = zk.file,
                .kernel = zk.kernel.getEmittedBin(),
                .markers = if (from == 0 or 3 <= from) bench_markers else &.{ "ZEL4-IPCBENCH-OK", "ZEL4-FASTPATH-OK" },
            };
            bench_n += 1;
        }
        if (usb_all) for ([_]struct { label: []const u8, file: []const u8, variant: []const u8 }{
            .{ .label = "reference release+fastpath", .file = "ref-bench-fastpath", .variant = "patched-fb-bench-fastpath" },
            .{ .label = "reference release", .file = "ref-bench", .variant = "patched-fb-bench" },
            .{ .label = "reference debug", .file = "ref-debug", .variant = "patched-fb" },
        }) |r| {
            if (std.mem.eql(u8, r.variant, "patched-fb")) {
                usb_tree.step.dependOn(&ref_fb_build.step);
            } else {
                const rb = b.addSystemCommand(&.{ "sh", "tools/ref/build.sh", sel4_src, ".ref", r.variant });
                rb.has_side_effects = true;
                rb.step.dependOn(&ref_build.step); // which makes the Python venv
                usb_tree.step.dependOn(&rb.step);
            }
            bench_buf[bench_n] = .{ .label = r.label, .file = r.file, .kernel = b.path(b.fmt(".ref/build-{s}/kernel.elf", .{r.variant})), .markers = bench_markers };
            bench_n += 1;
        };
        for (bench_buf[0..bench_n], 0..) |e, i| {
            _ = usb_tree.addCopyFile(e.kernel, b.fmt("boot/zel4/bench-{s}", .{e.file}));
            cfg.appendSlice(b.allocator, b.fmt(
                \\menuentry "{s}" {{
                \\    multiboot2 /boot/zel4/bench-{s} console_port=0x3f8 debug_port=0x3f8 fb_console
                \\    module2 /boot/zel4/ipcbench
                \\    boot
                \\}}
                \\
            , .{ e.label, e.file })) catch @panic("OOM");
            usb_entries.append(b.allocator, .{
                .kernel = e.file,
                .title = "ipcbench",
                .smp = false,
                .iommu = false,
                .suffix = "",
                .select = if (usb_all) b.fmt("{d}>{d}", .{ top_level, i }) else b.fmt("{d}", .{top_level + i}),
                .markers = e.markers,
            }) catch @panic("OOM");
        }
        if (usb_all) cfg.appendSlice(b.allocator, "}\n") catch @panic("OOM");
        _ = usb_tree.add("boot/zel4/grub.cfg", cfg.items);
    }
    const usb = b.step("usb", "Write the USB stick's boot partition tree (zeL4's SKIM-window kernel with init, keyboard, devices, amdgpu, tests, kwindow and sel4test, and the IPC benchmark on it without the debug build; framebuffer console) to zig-out/usb");
    usb.dependOn(&b.addInstallDirectory(.{ .source_dir = usb_tree.getDirectory(), .install_dir = .prefix, .install_subdir = "usb" }).step);

    const test_usb = b.step("test-usb", "Boot the USB stick tree in QEMU, each menu entry: markers, the screen, and sel4test's results against the reference's");
    for (usb_entries.items) |e| {
        const sel4test = std.mem.eql(u8, e.title, "sel4test");
        const ipc_bench = std.mem.eql(u8, e.title, "ipcbench");
        const suffix = e.suffix;
        const esp = b.addWriteFiles();
        _ = esp.addCopyDirectory(usb_tree.getDirectory(), "", .{});
        _ = esp.add("boot/zel4/test.cfg", b.fmt("set default=\"{s}\"\nset timeout=0\n", .{e.select}));
        const run = b.addRunArtifact(qemu_check);
        run.setName(b.fmt("usb {s} {s}{s} {s}{s}", .{ e.kernel, e.title, suffix, qemu_cpu, if (kvm) " (kvm)" else "" }));
        for (e.markers) |mk| run.addArgs(&.{ "--expect", mk });
        run.addArgs(&.{ "--timeout", if (ipc_bench) "600" else if (sel4test) (if (kvm) "300" else "1800") else (if (kvm) "120" else "300"), "--linger-ms", "1000" });
        const log = run.addPrefixedOutputFileArg("--save=", b.fmt("usb-{s}-{s}{s}.log", .{ e.kernel, e.title, suffix }));
        const screen = run.addPrefixedOutputFileArg("--screendump=", b.fmt("usb-{s}-{s}{s}.ppm", .{ e.kernel, e.title, suffix }));
        // They ask for lines.
        const typed = std.mem.eql(u8, e.title, "keyboard") or std.mem.eql(u8, e.title, "init");
        if (typed) {
            run.addArgs(&.{ "--keys", if (std.mem.eql(u8, e.title, "init")) "stopwatch" else "line" });
            _ = run.addPrefixedOutputFileArg("--keys-save=", b.fmt("usb-{s}-{s}{s}-keys.txt", .{ e.kernel, e.title, suffix }));
        }
        run.addArgs(&.{ "--", "qemu-system-x86_64" });
        var args = qemuArgs(qemu_cpu, kvm);
        if (sel4test) {
            args[1] = "pc";
            args[5] = "3G";
        }
        run.addArgs(&args);
        run.addArgs(&.{ "-drive", b.fmt("if=pflash,format=raw,readonly=on,file={s}", .{grub.ovmf}) });
        run.addArg("-drive");
        run.addPrefixedDirectoryArg("if=none,id=esp,format=raw,readonly=on,file=fat:", esp.getDirectory());
        run.addArgs(&.{ "-device", "virtio-blk-pci,drive=esp", "-net", "none" });
        // OVMF starts the controller, for the keyboard, and leaves it on.
        if (typed) run.addArgs(&.{
            "-device", "qemu-xhci,id=x0",         "-device", "usb-kbd,bus=x0.0",        "-device", "qemu-xhci,id=x1",
            // The one that is pressed is the last of three, as behind a wireless receiver.
            "-device", "usb-kbd,bus=x1.0,port=1", "-device", "usb-kbd,bus=x1.0,port=2",
        });
        // The test machine's 12 CPUs and APIC IDs, 0 to 5 and 8 to 13; the
        // kernels take the first four.
        if (e.smp) run.addArgs(&.{ "-smp", "12,sockets=2,cores=3,threads=2" });
        if (e.iommu) {
            run.addArgs(amd_iommu_args);
            run.addArgs(&hda_devices);
        }
        run.has_side_effects = true;
        const check = b.addRunArtifact(fbcon_check);
        check.setName(b.fmt("fbcon-check usb {s} {s}{s}", .{ e.kernel, e.title, suffix }));
        check.addFileArg(log);
        check.addFileArg(screen);
        check.has_side_effects = true;
        test_usb.dependOn(&check.step);
        if (sel4test) {
            const diff = b.addRunArtifact(sel4test_diff);
            diff.setName(b.fmt("sel4test-diff usb {s}{s}", .{ e.kernel, suffix }));
            diff.addFileArg(if (e.smp) sel4test_smp_grub_ref_log else sel4test_grub_logs[0]);
            diff.addFileArg(log);
            diff.has_side_effects = true;
            test_usb.dependOn(&diff.step);
        }
    }

    const test_grub = b.step("test-grub", "All the GRUB/UEFI steps");
    test_grub.dependOn(test_kernel_grub);
    test_grub.dependOn(test_ref_cpus_grub);
    test_grub.dependOn(test_bootlog_grub);
    test_grub.dependOn(test_pci_grub);
    test_grub.dependOn(test_sel4test_grub);
    test_grub.dependOn(test_sel4test_pit_grub);
    test_grub.dependOn(test_bootlog_smp_grub);
    test_grub.dependOn(test_sel4test_smp_grub);
    test_grub.dependOn(test_sel4test_smp_pit_grub);
    test_grub.dependOn(test_fbcon_grub);
    test_grub.dependOn(test_fbcon_ref_grub);
    test_grub.dependOn(test_fbcon_remap_grub);
    test_grub.dependOn(test_usb);

    const test_libsel4 = b.step("test-libsel4", "Check libsel4's types and constants against the reference build's headers");
    for (gen_checks) |gk| {
        const tc = b.addTranslateC(.{
            .root_source_file = b.path("libsel4/shim/types.h"),
            .target = host,
            .optimize = .Debug,
        });
        tc.step.dependOn(gk.ref_step);
        for ([_][]const u8{
            "gen_config",                       "libsel4/autoconf",
            "libsel4/gen_config",               "libsel4/include",
            "libsel4/sel4_arch_include/x86_64", "libsel4/arch_include/x86",
        }) |dir| tc.addIncludePath(b.path(b.fmt("{s}/{s}", .{ gk.ref, dir })));
        for ([_][]const u8{ "include", "arch_include/x86", "sel4_arch_include/x86_64", "sel4_plat_include/pc99", "mode_include/64" }) |dir|
            tc.addIncludePath(.{ .cwd_relative = b.fmt("{s}/libsel4/{s}", .{ sel4_src, dir }) });
        const t = b.addTest(.{
            .name = b.fmt("libsel4{s}", .{gk.suffix}),
            .root_module = b.createModule(.{
                .root_source_file = b.path("libsel4/check.zig"),
                .target = host,
                .optimize = .Debug,
                .imports = &.{
                    .{ .name = "libsel4_c", .module = tc.createModule() },
                    .{ .name = "sel4_types", .module = gk.c.libsel4.types },
                    .{ .name = "sel4_sys", .module = gk.c.libsel4.sys },
                },
            }),
        });
        // Upstream's syscall and function headers, for the check that
        // sys.zig has every function they define (libsel4/check.zig).
        for ([_][]const u8{
            "sel4_arch_include/x86_64/sel4/sel4_arch/syscalls.h",
            "sel4_arch_include/x86_64/sel4/sel4_arch/syscalls_syscall.h",
            "arch_include/x86/sel4/arch/syscalls.h",
            "include/sel4/syscalls.h",
            "include/sel4/syscalls_master.h",
            "include/sel4/functions.h",
        }, 0..) |h, i| t.root_module.addAnonymousImport(b.fmt("sys_header{d}", .{i}), .{
            .root_source_file = .{ .cwd_relative = b.fmt("{s}/libsel4/{s}", .{ sel4_src, h }) },
        });
        test_libsel4.dependOn(&b.addRunArtifact(t).step);

        // Code generation for the user target (Zig analyses lazily, and no
        // image need use every function): an object exporting the address
        // of every non-inline, non-generic function of the four modules.
        const codegen_src = b.addWriteFiles().add("libsel4_codegen.zig",
            \\const sel4 = @import("sel4");
            \\fn isCode(comptime T: type, comptime name: []const u8) bool {
            \\    const info = @typeInfo(@TypeOf(@field(T, name)));
            \\    if (info != .@"fn") return false;
            \\    return !info.@"fn".is_generic and info.@"fn".attrs.@"callconv" != .@"inline";
            \\}
            \\fn count(comptime T: type) usize {
            \\    var n: usize = 0;
            \\    for (@typeInfo(T).@"struct".decl_names) |name| {
            \\        if (isCode(T, name)) n += 1;
            \\    }
            \\    return n;
            \\}
            \\fn table(comptime T: type) [count(T)]*const anyopaque {
            \\    @setEvalBranchQuota(1_000_000);
            \\    var out: [count(T)]*const anyopaque = undefined;
            \\    var i: usize = 0;
            \\    for (@typeInfo(T).@"struct".decl_names) |name| {
            \\        if (isCode(T, name)) {
            \\            out[i] = @ptrCast(&@field(T, name));
            \\            i += 1;
            \\        }
            \\    }
            \\    return out;
            \\}
            \\export const libsel4_types_fns = table(sel4.types);
            \\export const libsel4_sys_fns = table(sel4.sys);
            \\export const libsel4_client_fns = table(sel4.client);
            \\fn capsCount() usize {
            \\    var n: usize = 0;
            \\    for (@typeInfo(sel4.caps).@"struct".decl_names) |name| {
            \\        const v = @field(sel4.caps, name);
            \\        if (@TypeOf(v) != type or @typeInfo(v) != .@"enum") continue;
            \\        for (@typeInfo(v).@"enum".decl_names) |m| {
            \\            if (isCode(v, m)) n += 1;
            \\        }
            \\    }
            \\    return n;
            \\}
            \\fn capsTable() [capsCount()]*const anyopaque {
            \\    @setEvalBranchQuota(1_000_000);
            \\    var out: [capsCount()]*const anyopaque = undefined;
            \\    var i: usize = 0;
            \\    for (@typeInfo(sel4.caps).@"struct".decl_names) |name| {
            \\        const v = @field(sel4.caps, name);
            \\        if (@TypeOf(v) != type or @typeInfo(v) != .@"enum") continue;
            \\        for (@typeInfo(v).@"enum".decl_names) |m| {
            \\            if (isCode(v, m)) {
            \\                out[i] = @ptrCast(&@field(v, m));
            \\                i += 1;
            \\            }
            \\        }
            \\    }
            \\    return out;
            \\}
            \\export const libsel4_caps_methods = capsTable();
            \\export const libsel4_caps_fns = table(sel4.caps);
            \\
        );
        const obj = b.addObject(.{
            .name = b.fmt("libsel4-codegen{s}", .{gk.suffix}),
            .root_module = b.createModule(.{
                .root_source_file = codegen_src,
                .target = user_target,
                .optimize = optimize,
                .red_zone = false,
                .pic = false,
                .imports = &.{.{ .name = "sel4", .module = gk.c.libsel4.sel4 }},
            }),
            .use_llvm = true,
        });
        // Depending on the emitted object makes the step generate code.
        const codegen = b.addInstallFile(obj.getEmittedBin(), b.fmt("libsel4-codegen{s}.o", .{gk.suffix}));
        b.getInstallStep().dependOn(&codegen.step);
        test_libsel4.dependOn(&codegen.step);
    }

    // libsel4 client stubs against the reference build's sel4_client.h.
    const test_stubs = b.step("test-stubs", "Check the generated libsel4 stubs against upstream's sel4_client.h");
    for (gen_checks) |gk| {
        const run = idlgenRun(b, idlgen, gk.c.defines);
        _ = run.addPrefixedOutputFileArg("-o", "api.zig");
        const stubs_zig = run.addPrefixedOutputFileArg("--stubs=", "sel4_client.zig");
        const tc = b.addTranslateC(.{
            .root_source_file = b.path("tools/idlgen/shim/client.h"),
            .target = host,
            .optimize = .Debug,
        });
        tc.step.dependOn(gk.ref_step);
        const sel4_src_lib = b.fmt("{s}/libsel4", .{sel4_src});
        for ([_][]const u8{
            "gen_config",                       "libsel4/autoconf",
            "libsel4/gen_config",               "libsel4/include",
            "libsel4/sel4_arch_include/x86_64", "libsel4/arch_include/x86",
        }) |dir| tc.addIncludePath(b.path(b.fmt("{s}/{s}", .{ gk.ref, dir })));
        for ([_][]const u8{ "include", "arch_include/x86", "sel4_arch_include/x86_64", "sel4_plat_include/pc99", "mode_include/64" }) |dir|
            tc.addIncludePath(.{ .cwd_relative = b.fmt("{s}/{s}", .{ sel4_src_lib, dir }) });
        // translate-c renders C's ((seL4_Word *)&regs->rflags)[i] in the
        // TCB register loops as indexing a single-item pointer, which Zig
        // rejects; make those many-item pointers. Nothing else is changed.
        const fix = b.addSystemCommand(&.{ "sed", "-E", "s/\\(&(regs\\.\\*\\.[a-z0-9_]+)\\)\\[/@as([*c]seL4_Word, @ptrCast(\\&\\1))[/g" });
        fix.addFileArg(tc.getOutput());
        const client_c = fix.captureStdOut(.{ .basename = "client.zig" });
        const types_mod = gk.c.libsel4.types;
        const mock_mod = b.createModule(.{
            .root_source_file = b.path("tools/idlgen/stubs_mock.zig"),
            .imports = &.{.{ .name = "sel4_types", .module = types_mod }},
        });
        const stubs_mod = b.createModule(.{
            .root_source_file = stubs_zig,
            .imports = &.{
                .{ .name = "api", .module = gk.c.api },
                .{ .name = "sel4_types", .module = types_mod },
                .{ .name = "sel4_sys", .module = mock_mod },
            },
        });
        const t = b.addTest(.{
            .name = b.fmt("stubs{s}", .{gk.suffix}),
            .root_module = b.createModule(.{
                .root_source_file = b.path("tools/idlgen/stubs_test.zig"),
                .target = host,
                .optimize = .Debug,
                .imports = &.{
                    .{ .name = "client_c", .module = b.createModule(.{ .root_source_file = client_c }) },
                    .{ .name = "stubs", .module = stubs_mod },
                    .{ .name = "sel4_sys", .module = mock_mod },
                    .{ .name = "sel4_types", .module = types_mod },
                },
            }),
        });
        t.root_module.addAnonymousImport("sel4_client_h", .{ .root_source_file = b.path(b.fmt("{s}/libsel4/include/interfaces/sel4_client.h", .{gk.ref})) });
        t.step.dependOn(gk.ref_step);
        test_stubs.dependOn(&b.addRunArtifact(t).step);

        // The typed layer's methods against these stubs (M10).
        const typed_run = idlgenRun(b, idlgen, gk.c.defines);
        _ = typed_run.addPrefixedOutputFileArg("-o", "api.zig");
        const typed_zig = typed_run.addPrefixedOutputFileArg("--typed=", "sel4_caps.zig");
        const core_mod = b.createModule(.{
            .root_source_file = b.path("libsel4/caps.zig"),
            .imports = &.{
                .{ .name = "sel4_cast", .module = b.createModule(.{ .root_source_file = b.path("libsel4/cast.zig") }) },
                .{ .name = "sel4_types", .module = types_mod },
                .{ .name = "sel4_sys", .module = mock_mod },
            },
        });
        const typed_mod = b.createModule(.{
            .root_source_file = typed_zig,
            .imports = &.{
                .{ .name = "sel4_types", .module = types_mod },
                .{ .name = "sel4_client", .module = stubs_mod },
                .{ .name = "sel4_caps_core", .module = core_mod },
            },
        });
        const tt = b.addTest(.{
            .name = b.fmt("typed{s}", .{gk.suffix}),
            .root_module = b.createModule(.{
                .root_source_file = b.path("tools/idlgen/typed_test.zig"),
                .target = host,
                .optimize = .Debug,
                .imports = &.{
                    .{ .name = "stubs", .module = stubs_mod },
                    .{ .name = "typed", .module = typed_mod },
                    .{ .name = "core", .module = core_mod },
                    .{ .name = "sel4_sys", .module = mock_mod },
                    .{ .name = "sel4_types", .module = types_mod },
                },
            }),
        });
        test_stubs.dependOn(&b.addRunArtifact(tt).step);
    }

    const test_gen = b.step("test-gen", "Check all generators and the config against the reference build");
    test_gen.dependOn(test_bfgen);
    test_gen.dependOn(test_idlgen);
    test_gen.dependOn(test_stubs);
    test_gen.dependOn(test_libsel4);
    test_gen.dependOn(test_config);

    // ---- host unit tests --------------------------------------------------
    const test_step = b.step("test", "Run host-side unit tests and compile all generated code");
    const elf32_tests = b.addTest(.{ .root_module = elf32.root_module });
    test_step.dependOn(&b.addRunArtifact(elf32_tests).step);
    const bfgen_tests = b.addTest(.{ .root_module = bfgen.root_module });
    test_step.dependOn(&b.addRunArtifact(bfgen_tests).step);
    const idlgen_tests = b.addTest(.{ .root_module = idlgen.root_module });
    test_step.dependOn(&b.addRunArtifact(idlgen_tests).step);
    const bootlog_tests = b.addTest(.{ .root_module = bootlog_diff.root_module });
    test_step.dependOn(&b.addRunArtifact(bootlog_tests).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = sel4test_diff.root_module })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = fbcon_check_mod })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = venus_check_mod })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = gpu_check_mod })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = shown_check_mod })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = amd_parts_mod })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = qemu_check.root_module })).step);
    // libsel4's numeric conversions (sel4.cast).
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("libsel4/cast.zig"),
        .target = host,
        .optimize = optimize,
    }) })).step);
    // M10: the ELF reader of user/proc, on its own images and the child's.
    {
        const proc_test_mod = b.createModule(.{
            .root_source_file = b.path("user/proc/host_test.zig"),
            .target = host,
            .optimize = optimize,
        });
        proc_test_mod.addAnonymousImport("spawn_child_elf", .{ .root_source_file = up.spawn_child.getEmittedBin() });
        test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = proc_test_mod })).step);
    }
    // M11: the ACPI tables of user/acpi.
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("user/acpi/acpi.zig"),
        .target = host,
        .optimize = optimize,
    }) })).step);
    // M11: PCI configuration space, user/pci.
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("user/pci/pci.zig"),
        .target = host,
        .optimize = optimize,
    }) })).step);
    // M12: interrupt vectors, user/irq.
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("user/irq/vectors.zig"),
        .target = host,
        .optimize = optimize,
        .imports = &.{.{ .name = "pci", .module = b.createModule(.{ .root_source_file = b.path("user/pci/pci.zig") }) }},
    }) })).step);
    // M13: where DMA buffers go, user/dma.
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("user/dma/pages.zig"),
        .target = host,
        .optimize = optimize,
    }) })).step);
    // M14: virtio devices, user/virtio, and what is on user/disk's disk.
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("user/virtio/host_test.zig"),
        .target = host,
        .optimize = optimize,
        .imports = &.{.{ .name = "pci", .module = b.createModule(.{ .root_source_file = b.path("user/pci/pci.zig") }) }},
    }) })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("user/disk/pattern.zig"),
        .target = host,
        .optimize = optimize,
    }) })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("user/nvme/nvme.zig"),
        .target = host,
        .optimize = optimize,
    }) })).step);
    // M22: partitions and FAT file systems, on a disk that is written for it, and damaged.
    {
        const sectors_module = b.createModule(.{ .root_source_file = b.path("user/gpt/sectors.zig"), .target = host, .optimize = optimize });
        const content_module = b.createModule(.{ .root_source_file = b.path("user/fat/content.zig"), .target = host, .optimize = optimize });
        const check_mod = b.createModule(.{
            .root_source_file = b.path("tools/fat-check/main.zig"),
            .target = host,
            .optimize = optimize,
            .imports = &.{ .{ .name = "sectors", .module = sectors_module }, .{ .name = "content", .module = content_module } },
        });
        for ([_][]const u8{ "gpt", "fat" }) |name| {
            const module = b.createModule(.{
                .root_source_file = b.path(b.fmt("user/{s}/{s}.zig", .{ name, name })),
                .target = host,
                .optimize = optimize,
                .imports = &.{.{ .name = "sectors", .module = sectors_module }},
            });
            check_mod.addImport(name, module);
            test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = module })).step);
        }
        test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = sectors_module })).step);
        test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = content_module })).step);
        const check = b.addExecutable(.{ .name = "fat-check", .root_module = check_mod });
        b.installArtifact(check);
        const run = b.addRunArtifact(check);
        run.addFileArg(files_image);
        run.addArg("1000");
        run.expectExitCode(0);
        test_step.dependOn(&run.step);
    }
    for ([_][]const u8{ "user/e1000e/e1000e.zig", "user/net/talk.zig", "user/venus/venus.zig", "user/vulkan/triangle.zig", "user/nographicsapi/picture.zig", "user/amdgpu/host.zig", "user/xhci/xhci.zig", "user/init/output.zig", "user/init/failures.zig", "user/time/alarms.zig" }) |path| {
        const module = b.createModule(.{ .root_source_file = b.path(path), .target = host, .optimize = optimize });
        if (std.mem.eql(u8, path, "user/amdgpu/host.zig")) amdPrograms(b, module);
        test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = module })).step);
    }
    // M20: what user/keyboard's client does with keys.
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("user/keyboard/line.zig"),
        .target = host,
        .optimize = optimize,
        .imports = &.{.{ .name = "xhci", .module = b.createModule(.{ .root_source_file = b.path("user/xhci/xhci.zig"), .target = host, .optimize = optimize }) }},
    }) })).step);
    // M15: what is on user/gpu's screen, and the tool that looks at it.
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("user/gpu/picture.zig"),
        .target = host,
        .optimize = optimize,
    }) })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = screenCheck(b, fbcon_check_mod, host) })).step);
    // Its terminal, and what that writes.
    for ([_][]const u8{ "terminal", "lines" }) |name| {
        const module = b.createModule(.{ .root_source_file = b.path(b.fmt("user/gpu/{s}.zig", .{name})), .target = host, .optimize = optimize });
        module.addAnonymousImport("font", .{ .root_source_file = b.path("kernel/plat/pc99/font.zig") });
        test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = module })).step);
    }
    // The bookkeeping of user/mem (M10, M11).
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("user/mem/host_test.zig"),
        .target = host,
        .optimize = optimize,
        .imports = &.{.{ .name = "sel4_cast", .module = b.createModule(.{ .root_source_file = b.path("libsel4/cast.zig") }) }},
    }) })).step);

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

    // ---- comparison rule (AGENTS.md) ----------------------------------------
    // Ordering comparisons only with < and <=, in the sources and in what the
    // generators emit.
    const cmpcheck = b.addExecutable(.{
        .name = "cmpcheck",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/cmpcheck/main.zig"),
            .target = host,
            .optimize = .Debug,
        }),
    });
    const cmpcheck_run = b.addRunArtifact(cmpcheck);
    cmpcheck_run.setName("cmpcheck");
    // The source directories are not tracked as inputs, so always run.
    cmpcheck_run.has_side_effects = true;
    for ([_][]const u8{ "build.zig", "build", "kernel", "libsel4", "user", "tools" }) |p| cmpcheck_run.addArg(p);
    for ([_]*const Configured{ &up, &smp, &iommu }) |c| {
        for (c.bitfield_zig) |p| cmpcheck_run.addFileArg(p);
        cmpcheck_run.addFileArg(c.api_zig);
        cmpcheck_run.addFileArg(c.client_zig);
    }
    // qemu-check must stop a guest that never stops printing, before and
    // after it has seen the marker.
    for ([_]struct { marker: []const u8, exit: u8 }{ .{ .marker = "never", .exit = 1 }, .{ .marker = "x", .exit = 0 } }) |c| {
        const run = b.addRunArtifact(qemu_check);
        run.setName(b.fmt("qemu-check endless output, {s}", .{if (c.exit == 0) "marker seen" else "marker not seen"}));
        run.addArgs(&.{ "--expect", c.marker, "--timeout", "1", "--linger-ms", "200", "--", "sh", "-c", "while :; do echo x; done" });
        run.expectExitCode(c.exit);
        _ = run.captureStdErr(.{});
        test_step.dependOn(&run.step);
    }
    const check_style = b.step("check-style", "Check that ordering comparisons use only < and <=");
    check_style.dependOn(&cmpcheck_run.step);
    test_step.dependOn(check_style);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = cmpcheck.root_module })).step);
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

/// A freestanding x86-64-v3 root task image linked at the fixed user layout.
fn userImage(b: *std.Build, name: []const u8, src: []const u8, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Step.Compile {
    const exe = userImageOnly(b, name, src, target, optimize);
    b.installArtifact(exe);
    return exe;
}

/// What user/amdgpu takes for a card in QEMU.
const AmdPretend = enum { no, direct, index, train, hand };

/// The programs that user/amdgpu has the card run (M19), compiled for that by Zig's own LLVM, always the same way.
fn amdPrograms(b: *std.Build, module: *std.Build.Module) void {
    const card = b.resolveTargetQuery(.{ .cpu_arch = .amdgcn, .os_tag = .amdhsa, .cpu_model = .{ .explicit = &std.Target.amdgcn.cpu.gfx1034 } });
    for ([_][]const u8{ "first", "numbers", "mix", "picture" }) |name| {
        const assembly = std.mem.eql(u8, name, "first");
        const program = b.createModule(.{
            .root_source_file = if (assembly) null else b.path(b.fmt("user/amdgpu/programs/{s}.zig", .{name})),
            .target = card,
            .optimize = .ReleaseFast,
            .strip = true,
        });
        if (assembly) program.addAssemblyFile(b.path(b.fmt("user/amdgpu/programs/{s}.s", .{name})));
        const object = b.addObject(.{ .name = name, .root_module = program, .use_llvm = true });
        module.addAnonymousImport(b.fmt("{s}_program", .{name}), .{ .root_source_file = object.getEmittedBin() });
    }
}

/// One that `zig build` alone does not build.
fn userImageOnly(b: *std.Build, name: []const u8, src: []const u8, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Step.Compile {
    const exe = b.addExecutable(.{
        .name = name,
        .root_module = b.createModule(.{
            .root_source_file = b.path(src),
            .target = target,
            .optimize = optimize,
            .red_zone = false,
            .pic = false,
        }),
        // Freestanding images use the LLVM backend: its assembler handles the
        // inline asm kernel and runtime code needs.
        .use_llvm = true,
    });
    exe.entry = .{ .symbol_name = "_start" };
    exe.setLinkerScript(b.path("user/user.ld"));
    return exe;
}

/// libsel4's modules for one configuration.
const Libsel4 = struct {
    types: *std.Build.Module,
    sys: *std.Build.Module,
    client: *std.Build.Module,
    sel4: *std.Build.Module,
    /// libsel4/cast.zig alone, for modules such as user/mem that sel4 is not given to.
    cast: *std.Build.Module,
};

/// One kernel configuration's generated code, libsel4, root task runtime
/// and root tasks.
const Configured = struct {
    kconfig: zconfig.Config,
    defines: []const []const u8,
    bitfield_zig: [zconfig.bitfields.len]std.Build.LazyPath,
    bitfields: [zconfig.bitfields.len]*std.Build.Module,
    api_zig: std.Build.LazyPath,
    api: *std.Build.Module,
    client_zig: std.Build.LazyPath,
    libsel4: Libsel4,
    rt: *std.Build.Module,
    stub: *std.Build.Step.Compile,
    bidump: *std.Build.Step.Compile,
    hello: *std.Build.Step.Compile,
    tests: *std.Build.Step.Compile,
    /// M10: the typed libsel4 layer's root task.
    caps: *std.Build.Step.Compile,
    /// M10: the allocators' root task.
    alloc: *std.Build.Step.Compile,
    /// M10: the processes' root task, and the child it embeds.
    spawn: *std.Build.Step.Compile,
    spawn_child: *std.Build.Step.Compile,
    /// M11: the root task that finds the machine's devices.
    devices: *std.Build.Step.Compile,
    devices_paged: *std.Build.Step.Compile,
    amdgpu: *std.Build.Step.Compile,
    amdgpu_paged: *std.Build.Step.Compile,
    amdgpu_direct: *std.Build.Step.Compile,
    amdgpu_index: *std.Build.Step.Compile,
    amdgpu_train: *std.Build.Step.Compile,
    amdgpu_hand: *std.Build.Step.Compile,
    /// M20: the root task for a USB keyboard; paged for a real machine's screen.
    keyboard: *std.Build.Step.Compile,
    keyboard_paged: *std.Build.Step.Compile,
    /// M21: the root task that starts services and programs.
    init: *std.Build.Step.Compile,
    init_stick: *std.Build.Step.Compile,
    /// M14: the root task that drives a disk.
    disk: *std.Build.Step.Compile,
    /// M14: the root task with a driver for each of two network cards.
    net: *std.Build.Step.Compile,
    /// M15: the root task that drives a display.
    gpu: *std.Build.Step.Compile,
    gpu_text: *std.Build.Step.Compile,
    /// M16: the root task that sends the host's GPU Vulkan commands.
    vulkan: *std.Build.Step.Compile,
    /// What of the kernel a user address space maps (the SKIM window).
    kwindow: *std.Build.Step.Compile,
    regs: *std.Build.Step.Compile,
    /// SMP configuration only.
    races: ?*std.Build.Step.Compile,
    /// IOMMU configuration only.
    dma: ?*std.Build.Step.Compile,
    dma_clear: ?*std.Build.Step.Compile,
    hda: ?*std.Build.Step.Compile,
};

/// Generate the code for a configuration and build its libsel4 and root
/// tasks; `suffix` goes on the root task names ("" for the default).
/// A configuration's generated code: what the kernel needs from it, and
/// the libsel4 stubs.
const Generated = struct {
    defines: []const []const u8,
    bitfield_zig: [zconfig.bitfields.len]std.Build.LazyPath,
    bitfields: [zconfig.bitfields.len]*std.Build.Module,
    api_zig: std.Build.LazyPath,
    api: *std.Build.Module,
    client_zig: std.Build.LazyPath,
    /// The typed layer's invocations (M10), over the stubs.
    typed_zig: std.Build.LazyPath,
};

fn generate(b: *std.Build, bfgen: *std.Build.Step.Compile, idlgen: *std.Build.Step.Compile, kconfig: zconfig.Config) Generated {
    // Bitfield types from spec/*.bf. These modules are what kernel and
    // libsel4 code import; building them needs nothing from the reference
    // build.
    var g: Generated = undefined;
    g.defines = kconfig.defines(b.allocator) catch @panic("OOM");
    for (zconfig.bitfields, 0..) |bf, i| {
        const run = bfgenRun(b, bfgen, g.defines, bf);
        g.bitfield_zig[i] = run.addPrefixedOutputFileArg("-o", b.fmt("{s}.zig", .{bf.name}));
        g.bitfields[i] = b.createModule(.{ .root_source_file = g.bitfield_zig[i] });
    }
    // Syscall numbers and invocation labels from spec/libsel4 XML.
    const idl_run = idlgenRun(b, idlgen, g.defines);
    g.api_zig = idl_run.addPrefixedOutputFileArg("-o", "api.zig");
    g.api = b.createModule(.{ .root_source_file = g.api_zig });
    // libsel4 client stubs (sel4_client.h in Zig), from the same XML.
    g.client_zig = idl_run.addPrefixedOutputFileArg("--stubs=", "sel4_client.zig");
    g.typed_zig = idl_run.addPrefixedOutputFileArg("--typed=", "sel4_caps.zig");
    return g;
}

fn configure(
    b: *std.Build,
    bfgen: *std.Build.Step.Compile,
    idlgen: *std.Build.Step.Compile,
    kconfig: zconfig.Config,
    user_target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    suffix: []const u8,
) Configured {
    const gen = generate(b, bfgen, idlgen, kconfig);
    const defines = gen.defines;
    const bitfield_zig = gen.bitfield_zig;
    const bitfield_modules = gen.bitfields;
    const api_zig = gen.api_zig;
    const api_module = gen.api;
    const client_zig = gen.client_zig;
    const shared_types_index = comptime for (zconfig.bitfields, 0..) |bf, i| {
        if (std.mem.eql(u8, bf.name, "shared_types")) break i;
    } else unreachable;

    // ---- libsel4 (M5) ----
    // Modules: sel4_types (libsel4/types.zig), sel4_sys (libsel4/sys.zig),
    // sel4_client (the generated stubs) and sel4 (libsel4/sel4.zig, the
    // root: types, sys, client, caps, cast, api), and sel4_config (the configuration,
    // for types.zig). A user image takes
    // `exe.root_module.addImport("sel4", libsel4.sel4)`. The modules take
    // the target of the image that imports them.
    // test-libsel4 checks types.zig against the reference build's headers
    // (libsel4/check.zig) and runs the IPC buffer accessors on the host.
    // `zig build` compiles every libsel4 function for user_target.
    const config_options = b.addOptions();
    kconfig.addOptions(config_options);
    const arch_types_index = comptime for (zconfig.bitfields, 0..) |bf, i| {
        if (std.mem.eql(u8, bf.name, "sel4_arch_types")) break i;
    } else unreachable;
    // Numeric conversions (sel4.cast; libsel4/cast.zig).
    const cast_m = b.createModule(.{ .root_source_file = b.path("libsel4/cast.zig") });
    const types_m = b.createModule(.{
        .root_source_file = b.path("libsel4/types.zig"),
        .imports = &.{
            .{ .name = "shared_types", .module = bitfield_modules[shared_types_index] },
            .{ .name = "sel4_arch_types", .module = bitfield_modules[arch_types_index] },
            .{ .name = "sel4_config", .module = config_options.createModule() },
        },
    });
    const sys_m = b.createModule(.{
        .root_source_file = b.path("libsel4/sys.zig"),
        .imports = &.{
            .{ .name = "sel4_cast", .module = cast_m },
            .{ .name = "sel4_types", .module = types_m },
            .{ .name = "api", .module = api_module },
        },
    });
    const client_m = b.createModule(.{
        .root_source_file = client_zig,
        .imports = &.{
            .{ .name = "api", .module = api_module },
            .{ .name = "sel4_types", .module = types_m },
            .{ .name = "sel4_sys", .module = sys_m },
        },
    });
    // The typed layer (M10): the hand-written core and the generated
    // invocations, which re-export the core (sel4.caps).
    const caps_core_m = b.createModule(.{
        .root_source_file = b.path("libsel4/caps.zig"),
        .imports = &.{
            .{ .name = "sel4_cast", .module = cast_m },
            .{ .name = "sel4_types", .module = types_m },
            .{ .name = "sel4_sys", .module = sys_m },
        },
    });
    const caps_m = b.createModule(.{
        .root_source_file = gen.typed_zig,
        .imports = &.{
            .{ .name = "sel4_types", .module = types_m },
            .{ .name = "sel4_client", .module = client_m },
            .{ .name = "sel4_caps_core", .module = caps_core_m },
        },
    });
    const sel4_m = b.createModule(.{
        .root_source_file = b.path("libsel4/sel4.zig"),
        .imports = &.{
            .{ .name = "sel4_cast", .module = cast_m },
            .{ .name = "sel4_types", .module = types_m },
            .{ .name = "sel4_sys", .module = sys_m },
            .{ .name = "sel4_client", .module = client_m },
            .{ .name = "sel4_caps", .module = caps_m },
            .{ .name = "api", .module = api_module },
        },
    });
    const libsel4: Libsel4 = .{ .types = types_m, .sys = sys_m, .client = client_m, .sel4 = sel4_m, .cast = cast_m };

    // ---- root task images ----
    // stub: prints a marker and halts. bidump: prints the bootinfo frame and
    // checks its state survives preemption.
    const stub = userImage(b, b.fmt("stub-roottask{s}", .{suffix}), "user/stub/main.zig", user_target, optimize);
    const bidump = userImage(b, b.fmt("bidump-roottask{s}", .{suffix}), "user/bidump/main.zig", user_target, optimize);
    // rt: the root task runtime (entry, TLS, output, threads) over libsel4.
    const rt_module = b.createModule(.{
        .root_source_file = b.path("user/rt/rt.zig"),
        .imports = &.{.{ .name = "sel4", .module = libsel4.sel4 }},
    });
    // hello: M5's check, a libsel4 root task that spawns a thread and does
    // IPC with it.
    const hello = userImage(b, b.fmt("hello-roottask{s}", .{suffix}), "user/hello/main.zig", user_target, optimize);
    hello.root_module.addImport("sel4", libsel4.sel4);
    hello.root_module.addImport("rt", rt_module);
    // caps: M10 step 1, a root task on the typed layer (sel4.caps).
    const caps_task = userImage(b, b.fmt("caps-roottask{s}", .{suffix}), "user/caps/main.zig", user_target, optimize);
    caps_task.root_module.addImport("sel4", libsel4.sel4);
    caps_task.root_module.addImport("rt", rt_module);
    // alloc: M10 step 2, the allocators of user/mem on both kernels.
    const mem_module = b.createModule(.{
        .root_source_file = b.path("user/mem/mem.zig"),
        .imports = &.{
            .{ .name = "sel4", .module = libsel4.sel4 },
            .{ .name = "sel4_cast", .module = libsel4.cast },
        },
    });
    const alloc_task = userImage(b, b.fmt("alloc-roottask{s}", .{suffix}), "user/alloc/main.zig", user_target, optimize);
    alloc_task.root_module.addImport("sel4", libsel4.sel4);
    alloc_task.root_module.addImport("rt", rt_module);
    alloc_task.root_module.addImport("mem", mem_module);
    // spawn: M10 step 3, processes (user/proc) loaded from the child's
    // image, which it embeds (stripped: only its loadable segments matter).
    const proc_module = b.createModule(.{
        .root_source_file = b.path("user/proc/proc.zig"),
        .imports = &.{
            .{ .name = "sel4", .module = libsel4.sel4 },
            .{ .name = "mem", .module = mem_module },
            .{ .name = "rt", .module = rt_module },
        },
    });
    const spawn_child = userImage(b, b.fmt("spawn-child{s}", .{suffix}), "user/spawn/child.zig", user_target, optimize);
    spawn_child.root_module.strip = true;
    spawn_child.root_module.addImport("sel4", libsel4.sel4);
    spawn_child.root_module.addImport("rt", rt_module);
    const spawn_task = userImage(b, b.fmt("spawn-roottask{s}", .{suffix}), "user/spawn/main.zig", user_target, optimize);
    spawn_task.root_module.addImport("sel4", libsel4.sel4);
    spawn_task.root_module.addImport("rt", rt_module);
    spawn_task.root_module.addImport("mem", mem_module);
    spawn_task.root_module.addImport("proc", proc_module);
    spawn_task.root_module.addAnonymousImport("spawn_child_elf", .{ .root_source_file = spawn_child.getEmittedBin() });
    // devices: M11, device memory by physical address, ACPI tables and PCI.
    const devices_task = userImage(b, b.fmt("devices-roottask{s}", .{suffix}), "user/devices/main.zig", user_target, optimize);
    devices_task.root_module.addImport("sel4", libsel4.sel4);
    devices_task.root_module.addImport("rt", rt_module);
    devices_task.root_module.addImport("mem", mem_module);
    devices_task.root_module.addImport("acpi", b.createModule(.{ .root_source_file = b.path("user/acpi/acpi.zig") }));
    const pci_module = b.createModule(.{ .root_source_file = b.path("user/pci/pci.zig") });
    devices_task.root_module.addImport("pci", pci_module);
    devices_task.root_module.addImport("irq", b.createModule(.{
        .root_source_file = b.path("user/irq/irq.zig"),
        .imports = &.{
            .{ .name = "sel4", .module = libsel4.sel4 },
            .{ .name = "mem", .module = mem_module },
            .{ .name = "pci", .module = pci_module },
            .{ .name = "acpi", .module = devices_task.root_module.import_table.get("acpi").? },
        },
    }));
    devices_task.root_module.addImport("dma", b.createModule(.{
        .root_source_file = b.path("user/dma/dma.zig"),
        .imports = &.{
            .{ .name = "sel4", .module = libsel4.sel4 },
            .{ .name = "mem", .module = mem_module },
            .{ .name = "pci", .module = pci_module },
        },
    }));
    devices_task.root_module.addImport("proc", proc_module);
    const edu_child = userImage(b, b.fmt("edu-child{s}", .{suffix}), "user/devices/edu.zig", user_target, optimize);
    edu_child.root_module.strip = true;
    edu_child.root_module.addImport("sel4", libsel4.sel4);
    edu_child.root_module.addImport("rt", rt_module);
    devices_task.root_module.addAnonymousImport("edu_child_elf", .{ .root_source_file = edu_child.getEmittedBin() });
    const e1000e_child = userImage(b, b.fmt("e1000e-child{s}", .{suffix}), "user/devices/e1000e.zig", user_target, optimize);
    e1000e_child.root_module.strip = true;
    e1000e_child.root_module.addImport("sel4", libsel4.sel4);
    e1000e_child.root_module.addImport("rt", rt_module);
    devices_task.root_module.addAnonymousImport("e1000e_child_elf", .{ .root_source_file = e1000e_child.getEmittedBin() });
    // disk: M14, drivers for disks. For QEMU only: it takes over the disk.
    // host: M21, what those that give devices to processes need of the machine.
    const host_module = b.createModule(.{ .root_source_file = b.path("user/host/host.zig") });
    for ([_][]const u8{ "sel4", "mem", "acpi", "pci", "dma", "irq", "proc" }) |name| host_module.addImport(name, devices_task.root_module.import_table.get(name).?);
    const disk_task = userImage(b, b.fmt("disk-roottask{s}", .{suffix}), "user/disk/main.zig", user_target, optimize);
    for ([_][]const u8{ "sel4", "rt", "mem", "acpi", "pci", "dma" }) |name| disk_task.root_module.addImport(name, devices_task.root_module.import_table.get(name).?);
    const virtio_module = b.createModule(.{
        .root_source_file = b.path("user/virtio/virtio.zig"),
        .imports = &.{.{ .name = "pci", .module = pci_module }},
    });
    disk_task.root_module.addImport("host", host_module);
    disk_task.root_module.addImport("virtio", virtio_module);
    const nvme_module = b.createModule(.{ .root_source_file = b.path("user/nvme/nvme.zig") });
    disk_task.root_module.addImport("nvme", nvme_module);
    for ([_][]const u8{ "irq", "proc" }) |name| disk_task.root_module.addImport(name, devices_task.root_module.import_table.get(name).?);
    // The drivers in processes, and their client.
    for ([_][]const u8{ "driver", "nvme_driver", "client" }) |name| {
        const child = userImage(b, b.fmt("disk-{s}{s}", .{ name, suffix }), b.fmt("user/disk/{s}.zig", .{name}), user_target, optimize);
        child.root_module.strip = true;
        child.root_module.addImport("sel4", libsel4.sel4);
        child.root_module.addImport("rt", rt_module);
        if (std.mem.eql(u8, name, "driver")) child.root_module.addImport("virtio", virtio_module);
        if (std.mem.eql(u8, name, "nvme_driver")) child.root_module.addImport("nvme", nvme_module);
        disk_task.root_module.addAnonymousImport(b.fmt("disk_{s}_elf", .{name}), .{ .root_source_file = child.getEmittedBin() });
    }
    // net: M14, a network card's driver. For QEMU only, as disk.
    const net_task = userImage(b, b.fmt("net-roottask{s}", .{suffix}), "user/net/main.zig", user_target, optimize);
    for ([_][]const u8{ "sel4", "rt", "mem", "acpi", "pci", "dma", "irq", "proc" }) |name| net_task.root_module.addImport(name, devices_task.root_module.import_table.get(name).?);
    const e1000e_module = b.createModule(.{ .root_source_file = b.path("user/e1000e/e1000e.zig") });
    net_task.root_module.addImport("host", host_module);
    net_task.root_module.addImport("e1000e", e1000e_module);
    const net_driver = userImage(b, b.fmt("net-driver{s}", .{suffix}), "user/net/driver.zig", user_target, optimize);
    net_driver.root_module.strip = true;
    net_driver.root_module.addImport("sel4", libsel4.sel4);
    net_driver.root_module.addImport("rt", rt_module);
    net_driver.root_module.addImport("e1000e", e1000e_module);
    net_task.root_module.addAnonymousImport("net_driver_elf", .{ .root_source_file = net_driver.getEmittedBin() });
    // gpu: M15, a display. For QEMU only.
    // gpu_text: the same root task with a terminal for a client.
    const gpu_task = userImage(b, b.fmt("gpu-roottask{s}", .{suffix}), "user/gpu/main.zig", user_target, optimize);
    const gpu_text_task = userImage(b, b.fmt("gpu-text-roottask{s}", .{suffix}), "user/gpu/main.zig", user_target, optimize);
    for ([_][]const u8{ "sel4", "rt", "mem", "acpi", "pci", "dma", "irq", "proc" }) |name| gpu_task.root_module.addImport(name, devices_task.root_module.import_table.get(name).?);
    gpu_task.root_module.addImport("virtio", virtio_module);
    // Its driver in a process, and that one's client.
    for ([_][]const u8{ "driver", "client", "text" }) |name| {
        const child = userImage(b, b.fmt("gpu-{s}{s}", .{ name, suffix }), b.fmt("user/gpu/{s}.zig", .{name}), user_target, optimize);
        child.root_module.strip = true;
        child.root_module.addImport("sel4", libsel4.sel4);
        child.root_module.addImport("rt", rt_module);
        if (std.mem.eql(u8, name, "driver")) child.root_module.addImport("virtio", virtio_module);
        // The font of the kernel's console, BSD-2-Clause like the rest of this.
        if (std.mem.eql(u8, name, "text")) child.root_module.addAnonymousImport("font", .{ .root_source_file = b.path("kernel/plat/pc99/font.zig") });
        gpu_task.root_module.addAnonymousImport(b.fmt("gpu_{s}_elf", .{name}), .{ .root_source_file = child.getEmittedBin() });
    }
    for (gpu_task.root_module.import_table.keys(), gpu_task.root_module.import_table.values()) |name, module| gpu_text_task.root_module.addImport(name, module);
    for ([_]*std.Build.Step.Compile{ gpu_task, gpu_text_task }, [_]bool{ false, true }) |task, text| {
        const o = b.addOptions();
        o.addOption(bool, "text", text);
        task.root_module.addOptions("options", o);
    }
    // vulkan: M16, commands for the host's GPU. For QEMU only.
    const vulkan_task = userImage(b, b.fmt("vulkan-roottask{s}", .{suffix}), "user/vulkan/main.zig", user_target, optimize);
    for ([_][]const u8{ "sel4", "rt", "mem", "acpi", "pci", "dma" }) |name| vulkan_task.root_module.addImport(name, devices_task.root_module.import_table.get(name).?);
    vulkan_task.root_module.addImport("virtio", virtio_module);
    vulkan_task.root_module.addImport("venus", b.createModule(.{ .root_source_file = b.path("user/venus/venus.zig") }));
    // amdgpu: M18, AMD's cards. For a real machine, which QEMU can't stand in for.
    const amdgpu_task = userImage(b, b.fmt("amdgpu-roottask{s}", .{suffix}), "user/amdgpu/main.zig", user_target, optimize);
    // With AMD's firmware in it, for the USB stick only: `zig build` alone does not need that.
    const amdgpu_paged = userImageOnly(b, b.fmt("amdgpu-paged-roottask{s}", .{suffix}), "user/amdgpu/main.zig", user_target, optimize);
    // And four that take something else for a card, in QEMU.
    const amdgpu_tasks = [_]*std.Build.Step.Compile{
        amdgpu_task,
        amdgpu_paged,
        userImageOnly(b, b.fmt("amdgpu-direct-roottask{s}", .{suffix}), "user/amdgpu/main.zig", user_target, optimize),
        userImageOnly(b, b.fmt("amdgpu-index-roottask{s}", .{suffix}), "user/amdgpu/main.zig", user_target, optimize),
        userImageOnly(b, b.fmt("amdgpu-train-roottask{s}", .{suffix}), "user/amdgpu/main.zig", user_target, optimize),
        userImageOnly(b, b.fmt("amdgpu-hand-roottask{s}", .{suffix}), "user/amdgpu/main.zig", user_target, optimize),
    };
    for (amdgpu_tasks, [_]AmdPretend{ .no, .no, .direct, .index, .train, .hand }, 0..) |task, pretend, i| {
        for ([_][]const u8{ "sel4", "rt", "mem", "acpi", "pci" }) |name| task.root_module.addImport(name, devices_task.root_module.import_table.get(name).?);
        const o = b.addOptions();
        o.addOption(bool, "paged", i == 1);
        o.addOption(bool, "start", i == 1 or 4 <= i);
        o.addOption(AmdPretend, "pretend", pretend);
        task.root_module.addOptions("options", o);
        amdPrograms(b, task.root_module);
    }
    // keyboard: M20, USB, for QEMU and for real machines.
    const xhci_module = b.createModule(.{ .root_source_file = b.path("user/xhci/xhci.zig") });
    const keyboard_task = userImage(b, b.fmt("keyboard-roottask{s}", .{suffix}), "user/keyboard/main.zig", user_target, optimize);
    const keyboard_paged = userImage(b, b.fmt("keyboard-paged-roottask{s}", .{suffix}), "user/keyboard/main.zig", user_target, optimize);
    for ([_]*std.Build.Step.Compile{ keyboard_task, keyboard_paged }, [_]bool{ false, true }) |task, paged| {
        for ([_][]const u8{ "sel4", "rt", "mem", "acpi", "pci", "dma", "irq", "proc" }) |name| task.root_module.addImport(name, devices_task.root_module.import_table.get(name).?);
        task.root_module.addImport("host", host_module);
        task.root_module.addImport("xhci", xhci_module);
        const o = b.addOptions();
        o.addOption(bool, "paged", paged);
        task.root_module.addOptions("options", o);
    }
    // The time service (M21 step 3): what its clients know of it.
    const time_module = b.createModule(.{ .root_source_file = b.path("user/time/protocol.zig") });
    time_module.addImport("sel4", libsel4.sel4);
    // A controller's driver in a process, and who gets the keys.
    for ([_][]const u8{ "driver", "client" }) |name| {
        const child = userImage(b, b.fmt("keyboard-{s}{s}", .{ name, suffix }), b.fmt("user/keyboard/{s}.zig", .{name}), user_target, optimize);
        child.root_module.strip = true;
        child.root_module.addImport("sel4", libsel4.sel4);
        child.root_module.addImport("rt", rt_module);
        child.root_module.addImport("xhci", xhci_module);
        child.root_module.addImport("time", time_module);
        for ([_]*std.Build.Step.Compile{ keyboard_task, keyboard_paged }) |task| task.root_module.addAnonymousImport(b.fmt("keyboard_{s}_elf", .{name}), .{ .root_source_file = child.getEmittedBin() });
    }
    // The time service itself (M21 step 3).
    const time_service = userImage(b, b.fmt("time-service{s}", .{suffix}), "user/time/service.zig", user_target, optimize);
    time_service.root_module.strip = true;
    time_service.root_module.addImport("sel4", libsel4.sel4);
    time_service.root_module.addImport("rt", rt_module);
    // init: M21, the services and the programs that use them.
    const init_task = userImage(b, b.fmt("init-roottask{s}", .{suffix}), "user/init/main.zig", user_target, optimize);
    const init_stick = userImage(b, b.fmt("init-stick-roottask{s}", .{suffix}), "user/init/main.zig", user_target, optimize);
    {
        const usb_module = b.createModule(.{ .root_source_file = b.path("user/keyboard/controller.zig") });
        for ([_][]const u8{ "sel4", "rt", "pci", "dma", "irq", "proc" }) |name| {
            const module = devices_task.root_module.import_table.get(name).?;
            usb_module.addImport(name, module);
            init_task.root_module.addImport(name, module);
        }
        for ([_]*std.Build.Module{ usb_module, init_task.root_module }) |module| {
            module.addImport("host", host_module);
            module.addImport("xhci", xhci_module);
        }
        init_task.root_module.addImport("usb", usb_module);
        init_task.root_module.addAnonymousImport("keyboard_driver_elf", .{ .root_source_file = keyboard_task.root_module.import_table.get("keyboard_driver_elf").?.root_source_file.? });
        const clock_module = b.createModule(.{ .root_source_file = b.path("user/time/clock.zig") });
        for ([_][]const u8{ "sel4", "acpi", "irq", "proc" }) |name| clock_module.addImport(name, devices_task.root_module.import_table.get(name).?);
        clock_module.addImport("host", host_module);
        clock_module.addImport("time", time_module);
        const line_module = b.createModule(.{ .root_source_file = b.path("user/keyboard/line.zig") });
        line_module.addImport("xhci", xhci_module);
        init_task.root_module.addImport("clock", clock_module);
        init_task.root_module.addAnonymousImport("time_service_elf", .{ .root_source_file = time_service.getEmittedBin() });
        const disk_client = b.createModule(.{ .root_source_file = b.path("user/disk/service.zig") });
        disk_client.addImport("sel4", libsel4.sel4);
        const pattern_module = b.createModule(.{ .root_source_file = b.path("user/disk/pattern.zig") });
        // M22: the file service, and what its clients know of it.
        const content_module = b.createModule(.{ .root_source_file = b.path("user/fat/content.zig") });
        const files_client = b.createModule(.{ .root_source_file = b.path("user/files/client.zig") });
        files_client.addImport("sel4", libsel4.sel4);
        init_task.root_module.addImport("files", files_client);
        const files_service = userImage(b, b.fmt("files-service{s}", .{suffix}), "user/files/service.zig", user_target, optimize);
        files_service.root_module.strip = true;
        files_service.root_module.addImport("sel4", libsel4.sel4);
        files_service.root_module.addImport("rt", rt_module);
        files_service.root_module.addImport("disk", disk_client);
        const sectors_module = b.createModule(.{ .root_source_file = b.path("user/gpt/sectors.zig") });
        files_service.root_module.addImport("sectors", sectors_module);
        for ([_][]const u8{ "gpt", "fat" }) |name| {
            const module = b.createModule(.{ .root_source_file = b.path(b.fmt("user/{s}/{s}.zig", .{ name, name })) });
            module.addImport("sectors", sectors_module);
            files_service.root_module.addImport(name, module);
        }
        init_task.root_module.addAnonymousImport("files_service_elf", .{ .root_source_file = files_service.getEmittedBin() });
        for ([_][]const u8{ "lines", "sleepers", "watch", "gone", "trial", "asker", "sectors", "numbers", "stopwatch", "readers" }) |name| {
            const program = userImage(b, b.fmt("init-{s}{s}", .{ name, suffix }), b.fmt("user/init/{s}.zig", .{name}), user_target, optimize);
            program.root_module.strip = true;
            program.root_module.addImport("sel4", libsel4.sel4);
            program.root_module.addImport("rt", rt_module);
            program.root_module.addImport("time", time_module);
            program.root_module.addImport("line", line_module);
            program.root_module.addImport("disk", disk_client);
            program.root_module.addImport("pattern", pattern_module);
            program.root_module.addImport("files", files_client);
            program.root_module.addImport("content", content_module);
            init_task.root_module.addAnonymousImport(b.fmt("init_{s}_elf", .{name}), .{ .root_source_file = program.getEmittedBin() });
        }
        const disk_module = b.createModule(.{ .root_source_file = b.path("user/disk/device.zig") });
        for ([_][]const u8{ "sel4", "mem", "pci", "dma", "irq", "proc" }) |name| disk_module.addImport(name, devices_task.root_module.import_table.get(name).?);
        disk_module.addImport("host", host_module);
        disk_module.addImport("virtio", virtio_module);
        disk_module.addImport("nvme", nvme_module);
        init_task.root_module.addImport("disk", disk_module);
        for ([_][]const u8{ "disk_driver_elf", "disk_nvme_driver_elf" }) |name| init_task.root_module.addAnonymousImport(name, .{ .root_source_file = disk_task.root_module.import_table.get(name).?.root_source_file.? });
    }
    // The same for a real machine: no disk's driver in it.
    for (init_task.root_module.import_table.keys(), init_task.root_module.import_table.values()) |name, module| if (std.mem.indexOf(u8, name, "disk_") == null) init_stick.root_module.addImport(name, module);
    for ([_]*std.Build.Step.Compile{ init_task, init_stick }, [_]bool{ false, true }) |task, stick| {
        const o = b.addOptions();
        o.addOption(bool, "stick", stick);
        task.root_module.addOptions("options", o);
    }
    // The same for a real machine's screen, a page at a time.
    const devices_paged = userImage(b, b.fmt("devices-paged-roottask{s}", .{suffix}), "user/devices/main.zig", user_target, optimize);
    for (devices_task.root_module.import_table.keys(), devices_task.root_module.import_table.values()) |name, module| devices_paged.root_module.addImport(name, module);
    for ([_]*std.Build.Step.Compile{ devices_task, devices_paged }, [_]bool{ false, true }) |task, paged| {
        const o = b.addOptions();
        o.addOption(bool, "paged", paged);
        task.root_module.addOptions("options", o);
    }
    const kwindow = userImage(b, b.fmt("kwindow-roottask{s}", .{suffix}), "user/kwindow/main.zig", user_target, optimize);
    kwindow.root_module.addImport("sel4", libsel4.sel4);
    kwindow.root_module.addImport("rt", rt_module);
    // tests: the system call and invocation tests (M4, on libsel4 since M5),
    // compared between the kernels by test-bootlog. They use their own
    // instance of the generated stubs over rec_sys.zig, which records each
    // stub's reply so the tests can print all of it.
    const tests = userImage(b, b.fmt("tests-roottask{s}", .{suffix}), "user/tests/main.zig", user_target, optimize);
    // races: with the same modules, the checks only zeL4 passes (M8).
    const races = if (kconfig.max_num_nodes == 1) null else userImage(b, b.fmt("races-roottask{s}", .{suffix}), "user/tests/races.zig", user_target, optimize);
    // regs: likewise, the IPC fastpath check only zeL4 passes.
    const regs = userImage(b, b.fmt("regs-roottask{s}", .{suffix}), "user/tests/regs.zig", user_target, optimize);
    // dma: likewise, the checks with a device (M9); dma_clear: those only
    // zeL4 passes.
    const dma = if (!kconfig.iommu) null else userImage(b, b.fmt("dma-roottask{s}", .{suffix}), "user/tests/dma.zig", user_target, optimize);
    const dma_clear = if (!kconfig.iommu) null else userImage(b, b.fmt("dma-clear-roottask{s}", .{suffix}), "user/tests/dma_clear.zig", user_target, optimize);
    // The checks with a device real machines have (M9 step 6).
    const hda = if (!kconfig.iommu) null else userImage(b, b.fmt("hda-roottask{s}", .{suffix}), "user/tests/hda.zig", user_target, optimize);
    const rec_sys = b.createModule(.{
        .root_source_file = b.path("user/tests/rec_sys.zig"),
        .imports = &.{
            .{ .name = "sel4_types", .module = libsel4.types },
            .{ .name = "sel4_sys_real", .module = libsel4.sys },
        },
    });
    // A copy: one file cannot be the root of two modules in one image.
    const client_rec_zig = b.addWriteFiles().addCopyFile(client_zig, "sel4_client_rec.zig");
    const client_rec = b.createModule(.{
        .root_source_file = client_rec_zig,
        .imports = &.{
            .{ .name = "api", .module = api_module },
            .{ .name = "sel4_types", .module = libsel4.types },
            .{ .name = "sel4_sys", .module = rec_sys },
        },
    });
    for ([_]?*std.Build.Step.Compile{ tests, races, regs, dma, dma_clear, hda }) |task| if (task) |tk| {
        tk.root_module.addImport("api", api_module);
        tk.root_module.addImport("sel4", libsel4.sel4);
        tk.root_module.addImport("rt", rt_module);
        tk.root_module.addImport("rec_sys", rec_sys);
        tk.root_module.addImport("client_rec", client_rec);
    };

    return .{
        .kconfig = kconfig,
        .defines = defines,
        .bitfield_zig = bitfield_zig,
        .bitfields = bitfield_modules,
        .api_zig = api_zig,
        .api = api_module,
        .client_zig = client_zig,
        .libsel4 = libsel4,
        .rt = rt_module,
        .stub = stub,
        .bidump = bidump,
        .hello = hello,
        .tests = tests,
        .caps = caps_task,
        .alloc = alloc_task,
        .spawn = spawn_task,
        .spawn_child = spawn_child,
        .devices = devices_task,
        .devices_paged = devices_paged,
        .amdgpu = amdgpu_task,
        .amdgpu_paged = amdgpu_paged,
        .amdgpu_direct = amdgpu_tasks[2],
        .amdgpu_index = amdgpu_tasks[3],
        .amdgpu_train = amdgpu_tasks[4],
        .amdgpu_hand = amdgpu_tasks[5],
        .keyboard = keyboard_task,
        .keyboard_paged = keyboard_paged,
        .init = init_task,
        .init_stick = init_stick,
        .disk = disk_task,
        .net = net_task,
        .gpu = gpu_task,
        .gpu_text = gpu_text_task,
        .vulkan = vulkan_task,
        .kwindow = kwindow,
        .races = races,
        .dma = dma,
        .regs = regs,
        .dma_clear = dma_clear,
        .hda = hda,
    };
}

/// What the zeL4 kernel image is built from.
const KernelParts = struct {
    /// The SKIM window's linker layout (config.kernel_skim_window).
    skim: bool = false,
    /// With skim: SMP too (nodeSkimScratchOffset).
    skim_smp: bool = false,
    target: std.Build.ResolvedTarget,
    options: *std.Build.Step.Options,
    api: *std.Build.Module,
    bitfields: []const *std.Build.Module,
};

/// The zeL4 kernel image (ELF64), built at the given optimisation mode.
fn zel4Kernel(b: *std.Build, name: []const u8, optimize: std.builtin.OptimizeMode, parts: KernelParts) *std.Build.Step.Compile {
    const kernel_module = b.createModule(.{
        .root_source_file = b.path("kernel/kernel.zig"),
        .target = parts.target,
        .optimize = optimize,
        .code_model = .kernel,
        .red_zone = false,
        .pic = false,
        .imports = &.{
            .{ .name = "config", .module = parts.options.createModule() },
            .{ .name = "api", .module = parts.api },
        },
    });
    for (zconfig.bitfields, 0..) |bf, i| kernel_module.addImport(bf.name, parts.bitfields[i]);
    const kernel = b.addExecutable(.{
        .name = name,
        .root_module = kernel_module,
        .use_llvm = true,
    });
    kernel.entry = .{ .symbol_name = "_start" };
    if (parts.skim) {
        // The SKIM window's variant of the linker script: the window starts
        // and ends on 2 MiB boundaries (upstream's #ifdef
        // CONFIG_KERNEL_SKIM_WINDOW in linker.lds).
        const base = @embedFile("kernel/plat/pc99/linker.ld");
        const marked = "ALIGN(8K); /* SKIM: 2M */";
        const marked_end = "ALIGN(64); /* SKIM: 2M */";
        if (std.mem.count(u8, base, marked) != 1 or std.mem.count(u8, base, marked_end) != 1) @panic("linker.ld: SKIM markers");
        const s1 = std.mem.replaceOwned(u8, b.allocator, base, marked, "ALIGN(2M);") catch @panic("OOM");
        const s2 = std.mem.replaceOwned(u8, b.allocator, s1, marked_end, "ALIGN(2M);") catch @panic("OOM");
        // With SMP, upstream's offset from node_info to nodeSkimScratch,
        // which the return to user mode addresses through GS.
        const marked_smp = "/* SKIM-SMP: nodeSkimScratchOffset */";
        if (std.mem.count(u8, s2, marked_smp) != 1) @panic("linker.ld: SKIM-SMP marker");
        const s3 = if (parts.skim_smp) std.mem.replaceOwned(u8, b.allocator, s2, marked_smp, "nodeSkimScratchOffset = nodeSkimScratch - node_info;") catch @panic("OOM") else s2;
        kernel.setLinkerScript(b.addWriteFiles().add(if (parts.skim_smp) "linker-smp-skim.ld" else "linker-skim.ld", s3));
    } else kernel.setLinkerScript(b.path("kernel/plat/pc99/linker.ld"));
    return kernel;
}

/// The devices user/tests/dma.zig drives. Their DMA addresses are 28 bits
/// wide without dma_mask.
const edu_devices = [_][]const u8{
    "-device", "edu,addr=5.0,dma_mask=0xffffffffffff",
    "-device", "edu,addr=6.0,dma_mask=0xffffffffffff",
};
/// Behind edu_devices's two. No network, and no ROM to boot from one.
const msix_devices = [_][]const u8{
    "-device", "e1000e,addr=7.0,romfile=",
    "-device", "e1000e,addr=8.0,romfile=",
};
const hda_devices = [_][]const u8{
    "-audiodev", "none,id=silent",
    "-device",   "intel-hda,addr=7.0",
    "-device",   "hda-output,audiodev=silent",
};

/// test-pci's machine: two root ports in one device, one to a PCI bridge with
/// a device behind it, one to a switch with a device on each of two ports.
const pci_devices = [_][]const u8{
    "-device", "pcie-root-port,id=rp0,chassis=1,slot=1,addr=8.0,multifunction=on",
    "-device", "pcie-root-port,id=rp1,chassis=2,slot=2,addr=8.1",
    "-device", "pcie-pci-bridge,id=pci,bus=rp0",
    "-device", "edu,bus=pci,addr=3.0",
    "-device", "x3130-upstream,id=up,bus=rp1",
    "-device", "xio3130-downstream,id=down0,bus=up,chassis=3,slot=3,addr=0.0",
    "-device", "xio3130-downstream,id=down1,bus=up,chassis=4,slot=4,addr=1.0",
    "-device", "virtio-net-pci,bus=down0,netdev=net",
    "-netdev", "user,id=net,restrict=on",
    "-device", "qemu-xhci,bus=down1",
    "-device", "edu,addr=5.0,dma_mask=0xffffffffffff",
    "-device", "e1000e,addr=6.0,romfile=",
    "-device", "e1000e,addr=7.0,romfile=",
};

/// Check user/devices's list of PCI functions against QEMU's.
fn pciCheck(b: *std.Build, pci_check: *std.Build.Step.Compile, name: []const u8, log: std.Build.LazyPath, monitor: std.Build.LazyPath, least: []const u8) *std.Build.Step {
    const check = b.addRunArtifact(pci_check);
    check.setName(b.fmt("pci-check {s}", .{name}));
    check.addFileArg(log);
    check.addFileArg(monitor);
    check.addArg(least);
    check.has_side_effects = true;
    return &check.step;
}

/// tools/screen-check, with user/gpu's picture.
fn screenCheck(b: *std.Build, ppm: *std.Build.Module, host: std.Build.ResolvedTarget) *std.Build.Module {
    return b.createModule(.{
        .root_source_file = b.path("tools/screen-check/main.zig"),
        .target = host,
        .optimize = .Debug,
        .imports = &.{
            .{ .name = "picture", .module = b.createModule(.{ .root_source_file = b.path("user/gpu/picture.zig") }) },
            .{ .name = "lines", .module = b.createModule(.{ .root_source_file = b.path("user/gpu/lines.zig") }) },
            .{ .name = "ppm", .module = ppm },
        },
    });
}

/// QEMU's two disks, a virtio one and an NVMe one, both with what tools/diskimg writes. What
/// is written to them QEMU keeps for itself.
fn addDisks(run: *std.Build.Step.Run, image: std.Build.LazyPath, platform: bool) void {
    run.addArgs(&.{ "-device", "pcie-root-port,id=rp0,chassis=1,slot=1,addr=8.0" });
    run.addArg("-drive");
    run.addPrefixedFileArg("format=raw,if=none,id=disk0,snapshot=on,file=", image);
    run.addArgs(&.{ "-device", if (platform) "virtio-blk-pci,drive=disk0,bus=rp0,disable-legacy=on,iommu_platform=on" else "virtio-blk-pci,drive=disk0,bus=rp0" });
    // The same image on an NVMe disk, but for a sector that can't
    // be read (pattern.zig).
    run.addArg("-drive");
    run.addPrefixedFileArg("driver=raw,if=none,id=disk1,snapshot=on,file.driver=blkdebug,file.inject-error.0.event=none,file.inject-error.0.iotype=read,file.inject-error.0.sector=4003,file.inject-error.0.errno=5,file.image.driver=file,file.image.filename=", image);
    run.addArgs(&.{ "-device", "nvme,drive=disk1,serial=zel4" });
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
    markers: []const []const u8,
    /// More QEMU arguments (-smp).
    extra: []const []const u8,
) *std.Build.Step {
    const run = b.addRunArtifact(qemu_check);
    run.setName(b.fmt("qemu-check {s} {s}{s}{s}{s}", .{ roottask.name, cpu, if (kvm) " (kvm)" else "", if (extra.len == 0) "" else " ", if (extra.len == 0) "" else extra[extra.len - 1] }));
    for (markers) |mk| run.addArgs(&.{ "--expect", mk });
    run.addArgs(&.{ "--timeout", "120", "--", "qemu-system-x86_64" });
    run.addArgs(&qemuArgs(cpu, kvm));
    run.addArgs(extra);
    run.addArg("-kernel");
    run.addFileArg(kernel);
    run.addArg("-initrd");
    run.addArtifactArg(roottask);
    run.has_side_effects = true;
    return &run.step;
}

/// GRUB/UEFI boot inputs: GRUB's EFI image, the firmware, and the two kernels.
const Grub = struct {
    efi: std.Build.LazyPath,
    ovmf: []const u8,
    ref_kernel: std.Build.LazyPath,
    /// The step that builds ref_kernel (a path written by a script).
    ref_dep: *std.Build.Step,
    zel4_kernel: std.Build.LazyPath,
    /// More QEMU arguments for every run.
    qemu_extra: []const []const u8 = &.{},
};

/// GRUB as one standalone EFI image (BOOTX64.EFI) from the host's
/// grub-mkstandalone. Its embedded configuration finds the ESP and reads
/// /boot/zel4/grub.cfg there, so one image serves every ESP, the USB stick's
/// included.
fn grubEfi(b: *std.Build) std.Build.LazyPath {
    const cfg = b.addWriteFiles().add("grub-embedded.cfg",
        \\search --no-floppy --file --set=root /boot/zel4/grub.cfg
        \\configfile /boot/zel4/grub.cfg
        \\
    );
    const mk = b.addSystemCommand(&.{ "grub-mkstandalone", "-O", "x86_64-efi" });
    mk.setName("grub-mkstandalone");
    mk.addArg("--modules=multiboot2 fat part_gpt part_msdos serial normal configfile search search_fs_file efi_gop all_video");
    const efi = mk.addPrefixedOutputFileArg("--output=", "BOOTX64.EFI");
    mk.addPrefixedFileArg("boot/grub/grub.cfg=", cfg);
    return efi;
}

/// The ESP's /boot/zel4/grub.cfg: serial console, and the kernel with its
/// root task as the first Multiboot 2 module; `gfx` is a line of GRUB
/// commands run before it (such as a video mode), `extra_cmdline` is
/// appended to the kernel's command line. Under UEFI the kernel cannot
/// take its debug and console ports from the BIOS data area (PLAN.md, M7
/// step 1), so the command line gives them. GRUB needs a video driver loaded
/// or multiboot2 fails with "no suitable video mode".
/// The start of the USB stick's /boot/zel4/grub.cfg; the menu entries
/// follow. For a machine without a serial port: the menu is on the screen
/// (the serial port is added when GRUB finds one) and waits for a key.
/// `gfxpayload=auto` has GRUB set a graphics mode and pass it to the kernel,
/// which draws on it (with the console terminal, `keep` boots in GRUB's
/// text mode and the kernel gets no framebuffer tag). The console needs
/// `debug_port` set, since it shows what that port gets.
/// boot/zel4/test.cfg, which only test-usb adds, picks an entry.
const usb_cfg_head =
    \\insmod efi_gop
    \\insmod all_video
    \\if serial --unit=0 --speed=115200; then
    \\    terminal_input --append serial
    \\    terminal_output --append serial
    \\fi
    \\set default=0
    \\set timeout=-1
    \\set gfxpayload=auto
    \\if [ -f /boot/zel4/test.cfg ]; then
    \\    source /boot/zel4/test.cfg
    \\fi
    \\
;

fn grubCfg(b: *std.Build, extra_cmdline: []const u8, gfx: []const u8) []const u8 {
    return b.fmt(
        \\serial --unit=0 --speed=115200
        \\terminal_output serial
        \\terminal_input serial
        \\insmod efi_gop
        \\insmod all_video
        \\set timeout=0
        \\{s}
        \\menuentry zel4 {{
        \\    multiboot2 /boot/zel4/kernel console_port=0x3f8 debug_port=0x3f8{s}
        \\    module2 /boot/zel4/rt
        \\    boot
        \\}}
        \\
    , .{ gfx, extra_cmdline });
}

/// A headless QEMU run of one kernel (the patched reference or zeL4) with
/// one root task through GRUB under OVMF, passing on the markers. With a
/// log name, the output is saved there (names must differ between runs:
/// they share one output directory) and the log is returned.
fn grubRun(
    b: *std.Build,
    qemu_check: *std.Build.Step.Compile,
    grub: Grub,
    is_ref: bool,
    cpu: []const u8,
    kvm: bool,
    roottask: std.Build.LazyPath,
    // The step that makes roottask when it is a source path written by
    // another step (sel4test's image), so the ESP is laid out after it.
    roottask_dep: ?*std.Build.Step,
    task_name: []const u8,
    markers: []const []const u8,
    // monitor_name: the answer to "info pci" at the end is saved there.
    log: ?struct { name: []const u8, linger_ms: []const u8, monitor_name: ?[]const u8 = null },
    // The framebuffer console (fb_console) on, the screen in GRUB's `gfx`
    // mode, and with `screendump` the screen saved under that name at the end.
    fb: ?struct { gfx: []const u8, qemu: []const []const u8, screendump: ?[]const u8, cmdline: []const u8 = "" },
) struct { step: *std.Build.Step, log: ?std.Build.LazyPath, monitor: ?std.Build.LazyPath, screen: ?std.Build.LazyPath } {
    const esp = b.addWriteFiles();
    if (is_ref) esp.step.dependOn(grub.ref_dep);
    if (roottask_dep) |d| esp.step.dependOn(d);
    _ = esp.addCopyFile(grub.efi, "EFI/BOOT/BOOTX64.EFI");
    _ = esp.addCopyFile(if (is_ref) grub.ref_kernel else grub.zel4_kernel, "boot/zel4/kernel");
    _ = esp.addCopyFile(roottask, "boot/zel4/rt");
    _ = esp.add("boot/zel4/grub.cfg", if (fb) |f| grubCfg(b, b.fmt(" fb_console{s}", .{f.cmdline}), f.gfx) else grubCfg(b, "", ""));

    const run = b.addRunArtifact(qemu_check);
    run.setName(b.fmt("grub {s} {s} {s}{s}", .{ if (is_ref) "reference" else "zeL4", task_name, cpu, if (kvm) " (kvm)" else "" }));
    for (markers) |mk| run.addArgs(&.{ "--expect", mk });
    const sel4test = std.mem.eql(u8, task_name, "sel4test");
    // Firmware and GRUB add a few seconds under KVM, much more emulated;
    // sel4test takes about 30 s under KVM.
    run.addArgs(&.{ "--timeout", if (sel4test) (if (kvm) "300" else "1800") else (if (kvm) "120" else "300") });
    var saved: ?std.Build.LazyPath = null;
    var monitor: ?std.Build.LazyPath = null;
    if (log) |l| {
        run.addArgs(&.{ "--linger-ms", l.linger_ms });
        saved = run.addPrefixedOutputFileArg("--save=", l.name);
        if (l.monitor_name) |name| {
            run.addArgs(&.{ "--monitor", "info pci" });
            monitor = run.addPrefixedOutputFileArg("--monitor-save=", name);
        }
    }
    var screen: ?std.Build.LazyPath = null;
    if (fb) |f| if (f.screendump) |name| {
        screen = run.addPrefixedOutputFileArg("--screendump=", name);
    };
    run.addArgs(&.{ "--", "qemu-system-x86_64" });
    var args = qemuArgs(cpu, kvm);
    if (sel4test) {
        // As the -kernel sel4test runs: the `pc` machine with 3 GiB.
        args[1] = "pc";
        args[5] = "3G";
    }
    run.addArgs(&args);
    run.addArgs(&.{ "-drive", b.fmt("if=pflash,format=raw,readonly=on,file={s}", .{grub.ovmf}) });
    // Read-only, so the firmware cannot write into the build cache; the
    // default disk device refuses read-only drives, virtio-blk takes them.
    run.addArg("-drive");
    run.addPrefixedDirectoryArg("if=none,id=esp,format=raw,readonly=on,file=fat:", esp.getDirectory());
    run.addArgs(&.{ "-device", "virtio-blk-pci,drive=esp", "-net", "none" });
    run.addArgs(grub.qemu_extra);
    if (fb) |f| run.addArgs(f.qemu);
    run.has_side_effects = true;
    return .{ .step = &run.step, .log = saved, .monitor = monitor, .screen = screen };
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

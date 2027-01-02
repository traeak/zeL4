# AGENTS.md

Guidance for coding agents working on zeL4. `PLAN.md` is the project plan
and record (milestones, status, findings, limits); read it before starting.

## What zeL4 is

A Zig port of the seL4 microkernel (upstream: `../seL4` at `c98d70adf`),
its in-kernel drivers, `libsel4` and a Zig userspace, for modern x86_64
(AMD Zen 1 / Intel Skylake and later; baseline x86-64-v3 plus FSGSBASE,
SMEP, SMAP, XSAVEC). No C is compiled into zeL4. The upstream C kernel is
built only as a test reference, into `.ref/`.

Correctness is established by comparison with the reference kernel, not by
proof: the same root tasks run on both kernels under QEMU and their output
must match line for line.

## Toolchain

- Zig 0.17.1 (`~/.zigup/0.17.1`; std at `~/.zigup/0.17.1/lib/std`). APIs
  differ from older Zig; check the std source rather than memory. Known
  0.17 details: `@typeInfo` of a function has `param_types`, of a struct
  `field_names`/`field_types`; `std.meta.declarations` yields names;
  `std.zig.Ast.parse(gpa, src, .{})`.
- Freestanding images (kernel, root tasks) use the LLVM backend.
- QEMU (`qemu-system-x86_64`) with KVM on the dev host; `-Dkvm=false` uses
  the emulator.
- The reference build needs a Python venv; `tools/ref/build.sh` makes it.

## Layout

```
build.zig, build/config.zig   build and kernel configuration
spec/                         .bf and .xml inputs copied from upstream
tools/bfgen, tools/idlgen     generators (bitfields; syscalls, labels, libsel4 stubs, the typed layer's methods)
tools/qemu-check              headless QEMU run that passes on marker strings; saves screens (vnc.zig: read through VNC), and presses keys (keys.zig)
tools/bootlog-diff            compares zeL4's output with the reference's (--iommus: with zeL4's on another kind of IOMMU)
tools/fbcon-check             decodes a screenshot of zeL4's framebuffer console against the serial log
tools/pci-check               compares user/devices's list of PCI functions with QEMU's (test-pci)
tools/diskimg                 writes the image of the disk that user/disk drives in QEMU (test-disk), and (files.zig) one with partitions and files
tools/fat-check               reads that one with user/gpt and user/fat, and damages it; `fat-check list` shows what is in others' images
tools/screen-check            compares a screenshot of QEMU with the picture user/gpu draws (test-gpu)
tools/dmar                    writes ACPI DMAR tables for QEMU (test-bootlog-iommu)
tools/ivrs                    writes ACPI IVRS tables for QEMU (test-amd-iommu)
tools/sel4test-diff           compares sel4test results test by test
tools/ipcbench-report         tabulates the IPC benchmark's output
tools/venus-check             checks that a virglrenderer library has what M16 needs (test-venus)
tools/gpu-check               compares the GPUs user/vulkan lists with the host's, in /sys/class/drm (test-venus)
tools/amd-parts               lists the parts of the host's AMD cards from /sys, as user/amdgpu prints them (amd-parts), and writes what stands in for a card (test-amdgpu)
tools/shown-check             compares QEMU's screens, read through VNC, with the triangles user/vulkan read back (test-venus), and with that of user/nographicsapi (test-nographicsapi)
tools/amd-firmware            takes AMD's firmware files apart with user/amdgpu's reader and compares what it finds (test-amd-firmware)
tools/ref                     reference kernel and sel4test fetch and build scripts, virglrenderer's (QEMU's renderer, with Venus), and the one that fetches AMD's firmware;
                              patches/ for the patched reference (GPL-2.0-only),
                              fb-patches/ for its framebuffer console variant (GPL-2.0-only),
                              sel4test-patches/ for the patched sel4test (BSD-2-Clause)
tools/cmpcheck                enforces the comparison rule
kernel/                       the kernel, mirroring upstream src/ (GPL-2.0-only)
libsel4/                      Zig libsel4 (BSD-2-Clause); caps.zig is the core of the typed layer (sel4.caps), whose methods tools/idlgen generates; cast.zig the numeric conversions (sel4.cast: cast(u32, x))
user/                         root tasks: stub, bidump, tests (and races, regs, dma, dma_clear, hda), rt, hello, caps, mem (allocators, device memory), acpi (ACPI tables), pci (PCI functions), irq (interrupts from devices), dma (DMA memory), virtio (virtio devices, disks, and a GPU in 2D and for contexts with commands to the host's renderer), venus (writes and reads Vulkan commands for that), nvme (NVMe disks), gpt (a disk's partitions) and fat (FAT16 and FAT32, reading only), e1000e (a network card), gpu (a picture and text on QEMU's virtio-gpu; not for the USB stick), vulkan (Vulkan commands for the host's GPU, programs for it, and triangles; not for the USB stick), nographicsapi (a backend for the library zig-nographicsapi, by the same commands, and its triangle example; not for the USB stick, and needs the library), amdgpu (a driver for AMD's RDNA2 cards, for a real machine: so far it finds one, lists its parts, says what state it is in, and on the USB stick starts its security processor and has it load the firmware of the engines, of which one copies in the card's memory, also by page tables, and another takes commands from two queues and runs programs compiled from amdgpu/programs: two small ones, work for all of its units, and a picture on the screen), net (drives two of QEMU's network cards by a process each; not for the USB stick), keyboard (USB keyboards: a driver process for each of the machine's xHCI controllers, which asks the devices in its ports what they are, sets the keyboards up and sends their keys to a client, another process, which has lines typed; while a key is held its driver is replaced), xhci (USB controllers of that kind), disk (drives QEMU's disks, itself and by driver processes with a client; not for the USB stick), host (what those that give devices to processes need of the machine), init (the system's root task: starts services, each a process, and the programs that use them, by a table, and replaces a service that fails; the time service, the drivers of the USB controllers and of three disks, the file service, services that are there to fail, programs that sleep, that have lines typed, and that read the disks and files; the USB stick's, `init-stick-roottask`, has no disk driver in it, and one program, which shows the time with each line typed), files (the file service, a process that reads a FAT file system for its clients, each with a buffer and open files of its own; it asks a disk's driver, which lets it write nothing), time (the time service, a process with the PIT: says what time it is, and signals clients when it is time), alloc and devices (what the machine has, a device for a child process, and interrupts), proc (processes, ELF loading) and spawn (with the child it embeds), kwindow, ipcbench (BSD-2-Clause)
.ref/                         reference build output (gitignored)
```

## Commands

| Command | What it checks |
|---|---|
| `zig build` | builds everything; every kernel function is type-checked (`kernel/kernel.zig`) |
| `zig build test` | host unit tests (tools, libsel4's cast, user/mem, user/acpi, user/pci, user/irq, user/dma, user/virtio, user/nvme, user/gpt and user/fat (on a disk that `sfdisk` and `mkfs.fat` have a part in, also damaged), user/disk's image, user/e1000e, user/net's frames, user/gpu's picture, user/venus, user/vulkan's triangle, user/nographicsapi's picture, user/amdgpu, tools/amd-parts, user/xhci, user/keyboard's client, user/init's output and count of failures, user/time's alarms, user/proc's ELF reader), and `check-style` |
| `zig build check-style` | the comparison rule, in sources and generated code (`tools/cmpcheck`) |
| `zig build test-gen` | generators against the reference build (bfgen, idlgen, libsel4 stubs, config), and the typed libsel4 layer against the stubs |
| `zig build test-kernel` | each root task on zeL4, four CPU models |
| `zig build test-ref-cpus` | each root task on the reference kernel, four CPU models |
| `zig build test-ref-smp` | M8: each root task of the SMP configuration on the SMP reference kernel (`.ref/build-smp`, `zig build ref-smp`), four CPU models, `-smp` 2, 4 and 8; `devices` also with devices that interrupt each core (M12) |
| `zig build test-ref-iommu` | M9: each root task of the IOMMU configuration on the IOMMU reference kernel (`.ref/build-iommu`, `zig build ref-iommu`), four CPU models, with and without QEMU's `intel-iommu`; `devices` also on `test-pci`'s machine with bridges (M13) |
| `zig build test-bootlog-iommu` | M9: the IOMMU kernel's output equals the IOMMU reference's, boot to halt, without an IOMMU, with `intel-iommu`, and with extra DMAR tables (`tools/dmar`) |
| `zig build test-sel4test-iommu` | M9: `test-sel4test` for the IOMMU configuration, with QEMU's `intel-iommu`, and zeL4 with `amd-iommu` against the same reference run |
| `zig build test-amd-iommu` | M9: zeL4's output with QEMU's `amd-iommu` equals its output with `intel-iommu`, end of boot to halt, and IVRS tables (`tools/ivrs`) the kernel must refuse; and `devices` passes with it, also behind bridges (M13) |
| `zig build test-clear-iommu` | M9: a device reaches nothing through I/O page tables unmapped and mapped again, where the reference leaves entries (`user/tests/dma_clear.zig`), on zeL4 only |
| `zig build test-bootlog` | zeL4's output equals the reference's, boot to halt |
| `zig build test-ref-skim` | each root task on the SKIM-window references (`.ref/build-skim`, `zig build ref-skim`; SMP: `.ref/build-smp-skim`, `zig build ref-smp-skim`, `-smp` 2, 4 and 8), four CPU models, and (KVM) on QEMU's Skylake reporting Meltdown |
| `zig build test-kernel-skim` | the same on zeL4's SKIM-window kernels; and (KVM) the kernels without the window stop on that CPU, as upstream's do |
| `zig build test-bootlog-skim` | the SKIM-window kernels' output equals the SKIM-window references', boot to halt (SMP: `-smp` 1, 2, 4 and 8) |
| `zig build test-sel4test-skim` | `test-sel4test` and `test-sel4test-smp` on the SKIM-window kernels |
| `zig build test-bootlog-smp` | M8: the SMP kernel's output equals the SMP reference's, boot to halt, at `-smp` 1 (alone: `test-bootlog-smp1`), 2, 4 and 8; `devices` also with devices that interrupt each core (M12) |
| `zig build test-races-smp` | M8: races between cores that zeL4 fixes and the reference has (`user/tests/races.zig`), on zeL4 only, at `-smp` 2, 4 and 8 |
| `zig build test-fastpath` | an IPC keeps the registers written to a waiting thread, where the reference's fastpath loses some (`user/tests/regs.zig`), on zeL4 only, all four configurations (PLAN.md, "IPC fastpath") |
| `zig build test-sel4test-smp` | M8: `test-sel4test` for the SMP configuration on four cores |
| `zig build test-pci` | M11: the PCI functions `user/devices` lists are those QEMU has (`info pci`), on both kernels, on the plain machine and on one with bridges and a switch, where one process drives QEMU's `edu` and two, one after the other, an `e1000e`, by their interrupts, and the root task takes interrupts from one more of each (M12) and has that `edu` copy between DMA buffers, as the processes do, and resets a `virtio-net-pci` (M13) |
| `zig build test-disk` | M14: `user/disk` drives QEMU's `virtio-blk` and `nvme`, whose image `tools/diskimg` writes: both kernels print the same, in each configuration (the IOMMU one also behind `intel-iommu`, and zeL4 behind `amd-iommu`), four CPU models |
| `zig build test-net` | M14: `user/net` has two of QEMU's `e1000e`, on one hub, send each other frames, by a driver process each: both kernels print the same, in the configurations and on the CPU models of `test-disk` |
| `zig build test-gpu` | M15: `user/gpu` shows a picture on QEMU's `virtio-gpu`, which `tools/screen-check` compares with a screenshot, pixel for pixel; both kernels print the same, in the configurations and on the CPU models of `test-disk`; and its terminal's text, read back from the screenshot |
| `zig build test-keyboard` | M20: `user/keyboard` takes over QEMU's USB controllers, one and two of them and none, has them answer commands, asks the devices in their ports what they are, sets the keyboards up, by a driver process for each controller, whose client tells each key that `tools/qemu-check` presses, which has its own list of what has to come of it, and goes on with a line when another driver takes the place of the one with a key down; an IOMMU keeps a driver's transfer from where it may not write: both kernels print the same, in the configurations and on the CPU models of `test-disk` |
| `zig build test-init` | M21: `user/init` starts the time service, and a driver process for each of QEMU's USB controllers, one and two of them and none, and for its two disks, or none; then programs that sleep until different times, which wake in their order and none too early, with no interrupts while nobody waits, one to which lines are typed and for which a key is held, one that reads a disk on and on while its driver crashes and hangs, for QEMU's `virtio-blk` and `nvme`, one to which sectors' numbers are typed, and two that read files at once (M22) while the disk's driver and the file service crash and hang; services that crash, end or hang, at their start, with a call taken or while idle, among them the time service, the file service, and the drivers of the keyboard and the disks, are replaced, and their clients go on, or are told that one was given up; it prints what they all say, and takes everything back: both kernels print the same, in the configurations and on the CPU models of `test-disk` |
| `zig build test-amdgpu` | M18: `user/amdgpu` finds no card in QEMU, leaves another one of AMD's alone, and reads shared memory that stands in for a card, whose security processor never answers: both kernels print the same, in each configuration, four CPU models. What it does with a real card only the USB stick shows ("zeL4 SKIM: amdgpu"; PLAN.md, M18) |
| `zig build amd-parts` | not a check: the parts of this machine's AMD cards as Linux lists them, with the digest that `user/amdgpu` has to print there |
| `zig build test-amd-firmware` | M18: AMD's firmware files for the card of `user/amdgpu` (fetched into `.ref/amd-firmware` on first use; under AMD's licence, never in this repository) are taken apart as expected |
| `zig build test-venus` | M16 and M17, not one of the steps every change has to pass, only changes to what it tests: whether QEMU's renderer, built with Venus into `.ref/virglrenderer` (fetched on first use), can do what M16 needs, and `user/vulkan` gets answers from the host's GPU driver through it, lists the GPUs the host has (`tools/gpu-check`), and has one write memory that it sees too, by a command and by a program for the GPU, and draw triangles, whose pixels it checks and which it shows on two screens, copied and straight from the GPU's memory (`tools/shown-check`; the second is required with an AMD GPU only): both kernels print the same, on the plain, SMP and SKIM configurations, one CPU model; it needs a GPU with a Vulkan driver |
| `zig build test-nographicsapi` | M17, not one of the steps every change has to pass, only changes to what it tests: the triangle example of `zig-nographicsapi`, whose backend here is `user/nographicsapi`, on the host's GPU: each frame has to be the picture, and QEMU's screen to show the last one (`tools/shown-check`); both kernels print the same, on the configurations of `test-venus`. It needs what `test-venus` does, the library beside this repository (`-Dnographicsapi=`; none of its files are in this one), and `slangc` for its shaders |
| `zig build test-shaders` | M17, not one of the steps every change has to pass, only changes to `user/vulkan`'s programs for the GPU: the compiled ones in the repository (`.spv`) are what `slangc` (2026.20) makes of their sources (`.slang`) |
| `zig build test-sel4test` | sel4test's results on zeL4 equal the reference's, test by test (opt-in; fetches sel4test into `.ref/sel4test` on first use) |
| `zig build bench-ipc` | not a check: the IPC benchmark (`user/ipcbench`) on zeL4 (ReleaseSafe without and with the fastpath, ReleaseFast, and ReleaseSafe and ReleaseFast in the release configuration, without `CONFIG_DEBUG_BUILD`) and the reference (as tested, release, release with fastpath), as a table of TSC ticks (PLAN.md, "IPC benchmark") |
| `zig build usb` | writes the USB stick's boot partition tree (GRUB, and zeL4's SKIM-window kernel with `init`, `keyboard`, `devices` and `amdgpu` (a page of output at a time), `tests`, `kwindow` and the patched sel4test, its SMP one with those and `races`, and the IPC benchmark on its two kernels without `CONFIG_DEBUG_BUILD`; framebuffer console) to `zig-out/usb`; build it with `--release=safe`, after removing `zig-out/usb` (installing leaves old files). `-Dusb-all` (also for `test-usb`) has those first, then zeL4's IOMMU configuration with each root task and `hda`, zeL4 and the console reference (`.ref/build-patched-fb`), each with each root task and the patched sel4test, a submenu with the same for the SMP configuration (`.ref/build-patched-fb-smp`) and zeL4's `races`, and a submenu with the IPC benchmark on all the kernels of `bench-ipc` (the reference's with the console: `.ref/build-patched-fb-bench*`); use it when a change touches the console, SMP or the IOMMU |
| `zig build test-grub` | the kernel, reference and boot-log checks with both kernels booted by GRUB under OVMF (Multiboot 2), and sel4test, against the patched reference (`.ref/build-patched`) with the patched sel4test (`.ref/sel4test-patched`, fetched and built on first use), and with QEMU's HPET off, sel4test on the PIT (`test-sel4test-pit-grub`), and the framebuffer console (`test-fbcon-grub`: serial output unchanged, screen equal to the serial log; `test-fbcon-ref-grub`: the same for the reference with the console patch, against zeL4's serial output; `test-fbcon-remap-grub`: both consoles with the mapping a framebuffer above 4 GiB gets, forced by `fb_console_remap`), and `test-pci`'s machine with bridges (`test-pci-grub`), and the USB stick tree (`test-usb`: each menu entry), and the SMP configuration (`test-bootlog-smp-grub`, `test-sel4test-smp-grub`, and on the PIT `test-sel4test-smp-pit-grub`, against `.ref/build-patched-smp`); needs `grub-mkstandalone` and OVMF (`-Dovmf=`) |

A change is done when all of these (but `test-venus`, `test-nographicsapi` and `test-shaders`, see there) pass under KVM and under the emulator
(`-Dkvm=false`), in Debug and ReleaseSafe (`--release=safe`). `zig build ref`
builds the reference kernel; the reference-comparing steps build it on
demand.

## Rules

- **Comparisons:** write ordering comparisons only with `<` or `<=`, never
  `>` or `>=` (flip the operands: `a > b` becomes `b < a`). This covers
  code, comments and code emitted by generators. The one exception is
  kernel output text ported from upstream (`userError`/`printf` messages
  such as "start > end"), which must stay byte-identical. `check-style`
  enforces this: it rejects `>`/`>=` in code (via the parser) and in
  comments; string literals and backquoted text in comments are exempt.
- **Porting:** function for function, same names, order and control flow
  as upstream, so the Zig reads against the C. A function goes in the Zig
  file mirroring the upstream `.c` that defines it (`src/object/cnode.c` ->
  `kernel/object/cnode.zig`); header inlines go with their `.c`
  counterpart, structures-header inlines in `kernel/object/structures.zig`.
  Keep upstream's explanatory comments. Copy the upstream copyright lines
  into the file header.
- **Arithmetic on user values:** C wraps; safe-mode Zig panics. Use `+%`,
  `-%`, `*%` where C relies on wrapping, guard shifts, and never let a
  user-controlled value panic the kernel.
- **Kernel output** (`userError`, fault reports, scheduler dumps) must match
  the reference kernel byte for byte: format strings are translated to
  produce the same bytes (`%p` is `0x` plus minimal hex, or `0`).
- **Inline asm:** never use the `"m"` constraint (it passes a pointer's
  address); use registers. Multiple outputs work in 0.17.
- **Stacks** in `user/`: an initial thread has 64 KiB, or the `rt_stack_size` its root
  source file declares; below is a page that is not mapped, so running over is a
  fault. A root task that drives devices wants 1 MiB.
- **Processes** (`user/proc`) end with `Process.deinit`, which gives back their memory
  and slots; what should end with one is made with `Process.make`.
- **Output of processes** that `user/init` starts goes to it (`rt.sayTo`), and it alone prints;
  that overwrites the message registers, as any call does.
- **Time** (`user/time`): a client is signalled when it is time, where it waits for other things too. That
  is a hint: it looks at the time, or at what else may have come. Who waits for a time works it out first and sets the
  alarm for that (`wakeAt`), not the other way round: it may be held up in between. Woken before that, it sets it
  again: alarms are lost if the service fails, and all clients are signalled then. With a notification bound to a thread, `recv`
  sets the badge only, and the label is the last message's: look at the badge first. A client's
  notification has to outlive the service, as `init`'s do. A call needs a cap with the grant-reply right.
- **Services** (`user/init`): a client's call may be made twice, as `init` has it made again when the service that took it has failed,
  and also one that another service has taken meanwhile: each has to do no harm the second time. An answer may be `rt.process.gone_label`: there
  is no such service any more. `init` itself waits nowhere but at its endpoint, and never calls or sends to a service.
  A service that asks another one can't say that it is well while it waits: `init` blames the other one then, or its device, which a driver says it waits for (`rt.process.alive_label`).
- **Files** (`user/files`): what is open is gone with the service that had it. A client says in which place a file is opened, and from where it reads, and names the service's generation; `files.Client` opens it again if that is another one.
  The service looks at no buffer that a client can write: a path comes in the message.
- **Globals** that upstream leaves in zeroed BSS are zero-initialised
  explicitly, not `undefined`.
- **Generated code** comes from `spec/` through `tools/`; never edit
  `zig-out/gen/`. Generators are checked against upstream's generators'
  output (`test-gen`), including planted-bug checks.
- **Licences:** `kernel/` is GPL-2.0-only (derived from the kernel),
  except `kernel/plat/pc99/font.zig` (the Spleen font, BSD-2-Clause);
  `libsel4/`, `user/` and `tools/` are BSD-2-Clause, except
  `tools/ref/patches/` and `tools/ref/fb-patches/` (patches to the upstream
  kernel), which are GPL-2.0-only (the font header in the fb patch is
  Spleen's, BSD-2-Clause); `tools/ref/sel4test-patches/` (patches to sel4test and
  its libraries) is BSD-2-Clause, as they are. `user/nographicsapi/main.zig` and
  `vulkan.zig` have parts that follow `zig-nographicsapi` (MIT), with its notice.
  `user/xhci/ring.zig`, `xhci.zig` and `device.zig` follow FreeBSD's xHCI driver, `usb.zig` its USB stack, and `keys.zig` its USB keyboard's (BSD-2-Clause), with their notices.
  `user/amdgpu/discovery.zig`, `card.zig`, `firmware.zig`, `state.zig`, `psp.zig`, `sdma.zig`, `paging.zig`, `compute.zig`, `program.zig`, `work.zig` and `vbios.zig` follow Linux's `amdgpu` driver (MIT), with
  AMD's notice; look at each file's licence before using more of it. AMD's firmware may be copied
  as it is and with its licence only, and not taken apart: none of it in this repository. `zig build usb` puts it, with its licence, on the stick.
  Don't derive BSD code from GPL code.
- **SMP** is a second configuration (`-smp` names; four nodes). Code only it
  uses sits behind `config.enable_smp_support`; the files in `kernel.zig`'s
  `smp_files` are compiled for it alone. Where zeL4 fixes an upstream race, a
  comment starting `zeL4:` says so, and `PLAN.md` has the evidence.
- **IOMMU** is a third configuration (`-iommu` names; one core,
  `CONFIG_IOMMU`; M9). Code only it uses sits behind
  `config.iommu`; the files in `kernel.zig`'s `iommu_files` are compiled for
  it alone. The kernel supports Intel VT-d (a port) and AMD-Vi (new code,
  `kernel/plat/pc99/amd-vi.zig`, which the reference lacks: it is compared
  with zeL4 on VT-d); `user/tests/dma.zig` has QEMU's `edu` devices do DMA,
  and `user/tests/hda.zig` the HD Audio controllers real machines have.
  QEMU's `amd-iommu` blocks nothing without `dma-remap=on`.
- **SKIM window** (upstream's Meltdown mitigation) is a fourth configuration
  (`-skim` names; one core, `CONFIG_KERNEL_SKIM_WINDOW`; its root tasks
  are the one-core ones). Code only it uses sits behind
  `config.kernel_skim_window`; data the trap entry and exit touch under a
  user's CR3 goes in `statedata.SKIM_BSS`, which the window maps. With SMP
  it is a fifth configuration (`smp_skim`, `-smp-skim` names; four cores),
  in the same steps as the one-core one. PCID with it is not ported
  (compile errors). Intel parts that do not
  report `RDCL_NO` (Skylake and the like) need it: the other kernels stop
  there, as upstream's do. `user/kwindow` shows what a user address space
  maps.
- **Not ported** (fail loudly where reachable): MCS, VT-x, capDL
  snapshots, benchmarks, hardware breakpoints, the signal and exception
  fastpaths (the IPC fastpath is, in `kernel/fastpath/fastpath.zig`).

## Tests that compare with the reference

- Output must not depend on timing or on which kernel runs it: take
  objects from an untyped found by physical address (16 MiB or above; the
  lower untypeds differ between the kernels), don't print slot numbers
  taken from the bootinfo, order threads by priority and blocking (never by
  the timer), and let only one runnable thread print.
- Run a new test on the reference kernel first and on several CPU models
  and accelerators; anything that varies is a test bug.
- Plant a bug to show a new check can fail, then restore.
- `bootlog-diff` masks only what must differ (image-dependent addresses,
  `userError` function/line, the idle thread's IP); widening a mask needs a
  reason in `PLAN.md`.

## Workflow

- Commit only when asked; milestones are committed one at a time after the
  user agrees. Commit messages end with the attribution line the
  environment specifies.
- Record status, findings, differences from upstream and untested areas in
  `PLAN.md` under the milestone.
- Don't use `pkill -f` with a pattern that also matches the running shell.
- Zig build steps with side effects share an output directory: give their
  outputs distinct names. Its name does not depend on what is in the files, so
  two builds at once (Debug and ReleaseSafe) need a `--cache-dir` each.

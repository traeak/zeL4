# zeL4: porting seL4 to Zig

Source: `../seL4` at `c98d70adf` (version 17.0.0-dev). Toolchain: Zig 0.17.1.
Status: M0 to M6 done; M7 in progress, steps 1 to 5, the reference framebuffer console and step 6 on the Ryzen 5 3600 done; M8 (several cores) and M9
(IOMMU) done, also on that machine; the IPC fastpath ported (see Milestones).
M7 stays open for an Intel machine.

## What this is and is not

zeL4 is a Zig reimplementation of the seL4 kernel, its in-kernel drivers, and
`libsel4`, with a Zig userspace on top. The target is modern x86_64 PCs, AMD
Zen 1 and Intel Skylake (2015/2017) or later (see Hardware baseline), with GPUs
capable of running NoGraphicsAPI (`../zig-nographicsapi`).

All zeL4 code is Zig: kernel core, arch and platform code, in-kernel drivers,
code generators, `libsel4` and userspace. The few instruction sequences that
must be assembly (boot entry, trap entry and exit) live in Zig files as `asm`
blocks, not separate `.S` files. No C is compiled into zeL4. The upstream C
kernel is built separately from `../seL4`, only as a test reference.

It is not seL4 in one important sense: the formal proofs apply to the C source
and do not carry over. zeL4 is "seL4-compatible", checked by testing against
the C kernel, not verified.

## Size of the job

| Part | C/asm lines | Notes |
|---|---|---|
| Generic kernel (`kernel`, `object`, `api`, `machine`, `model`, `fastpath`, `smp`) | ~12,000 | `object/` alone is 6,600 |
| x86 shared + `64/` | ~14,400 | of which ~3,750 is VT-x and Intel VT-d |
| `pc99` platform (ACPI, IOAPIC, PIC, PIT) | ~2,000 | |
| In-kernel drivers (serial, timer) | ~900 | |
| RISC-V arch | 3,500 | later |
| AArch64 arch | ~10,000 | later |
| Bitfield specs (`.bf`) | 4,500 | 25 files, all archs |
| Interface XML (syscalls, invocations) | 10,300 | all archs |

Headers add roughly half as much again. An x86_64 v1 without VT-x and VT-d is
about 25,000 lines of C and assembly to port, plus the generators.

## Decisions I am proposing

Yours to confirm; everything below assumes them.

1. **First and primary target: x86_64 `pc99`**, developed on QEMU with AMD
   and Intel CPU models and then on real hardware.
   RISC-V and AArch64 move to "later, if wanted".
2. **Classic scheduler first, MCS second.** MCS touches most of `object/` and
   `kernel/`. Config options are comptime constants from the start, so MCS is
   added behind `config.kernel_mcs` without restructuring.
3. **Stay ABI-compatible with seL4** (syscall numbers, invocation labels, cap
   and message layouts, bootinfo) until the kernel passes conformance. The C
   kernel then acts as a reference: the same root task image runs on both and
   the output is compared, and sel4test becomes a conformance suite. After that
   the ABI can diverge wherever the Zig userspace benefits.

Defaults I picked without asking:

- **Fresh Zig tree, not a file-by-file hybrid.** seL4 compiles as one
  concatenated translation unit (`kernel_all.c`) wired together by generated
  headers, so a C/Zig seam inside the kernel would cost more than it saves.
- **Licences follow upstream:** kernel code GPL-2.0-only, `libsel4` and
  userspace BSD-2-Clause, SPDX tags and upstream copyright lines kept per file.
- **Deferred out of v1:** 32-bit, SMP, virtualisation, IOMMU, fastpath,
  benchmarking/tracing. SMP and IOMMU come back early (see milestones) because
  the hardware target needs them.

## Hardware baseline

**AMD Zen 1 (2017) or Intel Skylake (2015) and later.** Concretely:

| Requirement | Used for | AMD | Intel |
|---|---|---|---|
| x86-64-v3 (AVX2, BMI2, FMA, MOVBE) | userspace codegen | Zen 1 | Haswell |
| FSGSBASE | thread-local base, kernel and user | Zen 1 | Ivy Bridge |
| SMEP, SMAP | kernel hardening | Zen 1 | Broadwell |
| XSAVEC | FPU context switch | Zen 1 | Skylake |
| 1 GiB pages | kernel window | all | all |

Not covered on the Intel side: Pentium/Celeron parts before about 2021 (AVX
disabled) and Atom-class cores before Gracemont (no AVX). Alder Lake-N
(N100/N200) and later qualify.

Userspace is built for the `x86_64_v3` level, never a vendor model such as
`znver1` or `skylake`: Zen 1 has SHA and SSE4A, which Skylake Core parts lack,
and Zig's std uses SHA automatically when the target has it.

How the kernel treats each optional feature, compared with upstream seL4,
which fixes most of these at build time. Until conformance (M6) zeL4 makes
the same build-time choices as the reference configuration, so the two can
be compared; the boot-time selection in the right-hand column comes after.

| Feature | seL4 option | zeL4 |
|---|---|---|
| Syscall entry | `KernelSyscall` | `syscall` |
| FS/GS base | `KernelFSGSBase` | `fsgsbase` instructions |
| SMEP/SMAP | none; enabled at boot when CPUID reports them, SMAP not in printing or code-injection builds | same as upstream |
| FPU state | `KernelFPU`, `KernelXSave` | XSAVE area with x87+SSE+AVX state; XSAVEC, falling back to XSAVEOPT when absent (QEMU's emulator lacks XSAVEC) |
| PCID | `KernelSupportPCID` | detected at boot: Intel Skylake+ and AMD Zen 3+ have it, Zen 1/2 do not |
| x2APIC | `KernelLAPICMode` | xAPIC first, x2APIC detected later (firmware on many-core machines may already enable it) |
| Meltdown mitigation | `KernelSkimWindow` | a build-time configuration (`-skim`), as upstream: needed on Intel parts up to about Coffee Lake, never on AMD. The kernels without it stop on a CPU that reports the vulnerability, as upstream's do (see "SKIM window" below) |
| 1 GiB pages | `KernelHugePage` | required |

Test machines: Ryzen 5 3600 (Zen 2, real hardware) and the Ryzen 7 5700X
development host (Zen 3, KVM). Intel is covered by QEMU models until an Intel
machine is available.

On an Intel i5-6300U (Skylake, Dell Latitude E5470, 2026-12-20), zeL4
stopped at boot as upstream does without the SKIM window: "CPU reports
vulnerable to Rogue Data Cache Load (aka Meltdown ...) yet SKIM window is
*not* enabled", then `boot_sys failed`. The table had planned detection at
boot; the window was not ported, and QEMU's CPU models (as the tests used
them) do not report the vulnerability, so no test met it. The reference,
built with `KernelSkimWindow=OFF`, stops the same way.

**SKIM window** (2026-12-21). Ported as upstream has it: a build-time
option, here a fourth configuration (`-skim`: one core, `build/config.zig`
`skim`), not chosen at boot, so the reference can check it
(`.ref/build-skim`, `tools/ref/build.sh skim`). The kernels of the other
configurations are unchanged (built from the same sources: the option is
false), and keep stopping on a vulnerable CPU.
- What it does: user address spaces copy their kernel half from
  `x64KSSKIMPML4` (`X86_GLOBAL_VSPACE_ROOT`), which maps only the window,
  ki_skim_start to ki_skim_end on 2 MiB pages: the kernel's text and
  read-only data and the `.skim` sections (the IRQ stack and the
  descriptor tables, `x64KSIRQStack` and `x86KSGlobalState`). Kernel
  mappings are not global. Each entry from user mode first loads the
  kernel's CR3 (`LOAD_KERNEL_AS` in the interrupt stubs and
  `handle_fastsyscall`); `restore_user_context` and the fastpath load
  `x64KSCurrentUserCR3` last, after reading the TCB, and clear the IRQ
  stack (a storage channel between threads). `setVMRoot` and the
  fastpath only record the user's CR3. Files: `traps.zig`, `c_traps.zig`,
  `fastpath.zig`, `vspace.zig` (`map_skim_window`, the CR3 helpers of
  upstream's `machine.h`), `statedata.zig`, `boot_sys.zig` (the call, and
  upstream's two messages for a kernel with the window: on a CPU reporting
  `RDCL_NO`, and on AMD), `linker.ld` (build.zig makes the window's
  variant: two alignments become 2 MiB).
- SMP with the window (2026-12-21): a fifth configuration (`smp_skim`,
  `-smp-skim` names; four cores; `.ref/build-smp-skim`, `tools/ref/build.sh
  smp-skim`), as upstream: each node's user CR3 is in its mode node state;
  the exits read it before `swapgs` and carry it in rcx, popping NextIP
  through rsp; the return by iretq keeps rcx in the node's word of
  `nodeSkimScratch` (in the window, the same size as `node_info`, which is
  not) while it reads the IRQ stack's address from `node_info` and loads
  CR3, addressing it through GS at `nodeSkimScratchOffset`, a symbol of the
  linker script's SMP variant (the assembler cannot subtract symbols of two
  sections). An empty asm keeps the node-state read ahead of `swapgs`. The
  one-core global is void with SMP, so a use of it does not compile.
- Not ported: PCID with the window (the CR3 values with the no-flush bit,
  `movabs`); refused at compile time. Without PCID every kernel entry and
  exit flushes the TLB.
- Layout: zeL4's window is 0xffffffff80200000 to 0xffffffff80400000 (the
  boot sections are small); the reference's starts at 0xffffffff80800000
  (its 6 MiB of boot BSS come first). The image still ends below 16 MiB.
- Checks: `test-ref-skim` and `test-kernel-skim` (every root task on the
  four CPU models, and on QEMU's Skylake with IA32_ARCH_CAPABILITIES and
  `RDCL_NO` clear, `-cpu Skylake-Client,+pdpe1gb,+arch-capabilities,-rdctl-no,vendor=GenuineIntel`,
  KVM only since the emulator does not offer the MSR: that CPU reproduces
  the laptop's stop, which `test-kernel-skim` checks on both kernels
  without the window), `test-bootlog-skim` (every root task, and under
  KVM `stub` on the Meltdown CPU and on the same CPU with `RDCL_NO` set,
  where both kernels print upstream's "Performance is needlessly being
  impacted" line; a doubled space planted in zeL4's copy fails it),
  `test-sel4test-skim` (the
  same sel4test image: 127 tests agree), `test-fastpath` (regs on the
  SKIM kernel), `test-config` (`.ref/build-skim`'s config).
  `user/kwindow`, a new root task in every configuration, has threads read
  the physical-memory window, the kernel image's start and the IDT (from
  `sidt`) and reports each fault's error code: present everywhere without
  the window, only the IDT present with it; the same on zeL4 and the
  reference in each configuration, and each configuration's steps look for
  its lines. Planted (each run directly on the SKIM kernel, EPYC under
  KVM, with `kwindow` and `tests`): user address spaces copying the
  kernel's PML4 (kwindow), `LOAD_KERNEL_AS` left out on syscall entry and on interrupt
  entry, the IRQ stack outside the window (all three: no boot), the
  fastpath returning without loading the user's CR3 (`tests` faults).
  Not checked: that the IRQ stack is cleared (nothing observes it without a
  side channel), Meltdown itself.
  SMP: the same steps also run each SMP root task on the SMP kernels with
  the window at `-smp` 2, 4 and 8 (and on the Meltdown CPU at 4, where
  the SMP kernels without it stop), compare the boot logs at 1, 2, 4 and
  8, and run the SMP sel4test image at four cores (130 tests agree, the
  multicore ones included); `test-races-smp` and `test-fastpath` also run
  `races` and `regs` on it. Layout checked with `nm`/`objdump`: the
  descriptor tables, IRQ stacks and scratch of all four nodes in the
  window, `node_info` outside, and the GS displacement equal to
  `nodeSkimScratch - node_info`. Planted (direct runs at `-smp 4`, EPYC
  under KVM: `tests`, `races`, `kwindow`, sel4test): every node loading
  node 0's user CR3, the scratch outside the window, and sysret leaving
  the kernel's CR3 (all fail everything); the iretq exit not restoring rcx
  from the scratch (only sel4test fails, timing out).
- USB stick: the default menu is now the SKIM kernel (debug build) with
  `tests`, `kwindow` and sel4test, and the IPC benchmark on two SKIM
  kernels without the debug build (ReleaseFast, ReleaseSafe), and between
  them the SMP kernel with the window (four cores) with `tests`, `kwindow`,
  `races` and the patched SMP sel4test; `-Dusb-all`
  has them first, then the rest. `test-usb` compares the SKIM entry's
  sel4test with the patched reference's GRUB run without the window (the
  suite's results do not depend on it, as `test-sel4test-skim` shows).
- On the laptop only the SKIM configurations boot: the IOMMU kernel has no
  window and stops there, so its VT-d cannot be tried yet.

Two gaps in upstream matter for this target:

- **IOMMU.** Upstream supports Intel VT-d only. Userspace drivers for
  DMA-capable devices, GPUs above all, are only isolated if the kernel
  programs the IOMMU; without it a GPU driver must be trusted with all
  physical memory. VT-d is a port; AMD-Vi (ACPI IVRS parsing, device table,
  I/O page tables behind the same IOSpace cap interface) is new code.
- **Virtualisation.** Upstream supports Intel VT-x only, no AMD SVM. Not
  needed for the stated goals; left out unless you want VMs.

Booting also differs from QEMU on real machines. Upstream boots by Multiboot
1 or 2. QEMU's `-kernel` uses Multiboot 1 and needs no loader. Current
boards are UEFI-only, so real hardware needs either GRUB (Multiboot 2 over
UEFI) or a small Zig UEFI loader that produces the same boot information,
including the GOP framebuffer and ACPI RSDP. Start with GRUB, write the Zig
loader when it becomes worth owning.

## Layout

```
build.zig, build.zig.zon
build/config.zig  kernel config (replaces seL4's CMake options), spec file lists
tools/            host-side tools, written in Zig
  bfgen/          .bf -> Zig types
  idlgen/         syscall.xml + object-api*.xml -> syscall and label enums (stubs in M5)
  elf32/          kernel ELF64 -> ELF32 for Multiboot loaders
  qemu-check/     headless QEMU run that passes on a marker string
  bootlog-diff/   zeL4 boot log and root task output vs the reference kernel's
  config-check/   zeL4 config vs the reference build's
  ref/            builds the upstream C kernel and generator oracles into .ref/
spec/             .bf and .xml inputs, copied unchanged from seL4
kernel/
  api/ kernel/ object/ model/ machine/     generic code, mirroring seL4's src/
  arch/x86/                                entry asm, traps, vspace, boot, APIC
  plat/pc99/                               ACPI, IOAPIC, PIT, serial
libsel4/          Zig userspace binding (BSD), generated stubs + hand-written types
user/
  stub/           M0 root task: prints a marker, halts
  bidump/         prints the bootinfo frame, checks state survives preemption
  rt/             minimal root-task runtime (entry, bootinfo, debug print)
  hello/          first root task
  tests/          M4 syscall and invocation tests, output compared with the reference
```

Directory and function names track seL4 closely so a diff against upstream
stays readable and upstream fixes can be carried across. The arch split is
kept so other architectures can be added without moving code.

## Replacing the generators

seL4's build runs several Python tools. Each gets a Zig replacement invoked
from `build.zig` as a host executable whose output is added as a module.

| seL4 tool | Input | Zig replacement |
|---|---|---|
| `bitfield_gen.py` | `.bf` | `bfgen`: emits a Zig struct of words per block with `new`, getters and setters |
| `syscall_header_gen.py` | `syscall.xml` | `idlgen`: syscall enum for kernel and libsel4 |
| `invocation_header_gen.py` | `object-api*.xml` | `idlgen`: invocation label enum |
| `syscall_stub_gen.py` | `object-api*.xml` | `idlgen`: typed libsel4 stubs (the existing Rust backend shows the shape) |
| `config_gen.py` | CMake cache | `build/config.zig`: a `Config` struct whose fields map to `CONFIG_*` names; passed to the generators as defines, and to kernel code with `b.addOptions()` from M2 |
| `hardware_gen.py` | DTS, `hardware.yml` | not needed for x86 (hardware is discovered through ACPI); needed for RISC-V and ARM |

Notes on the bitfield generator, the riskiest of these:

- Zig `packed struct` is not a drop-in. The format has `field_high` and
  `field_ptr` (only the significant high bits of an aligned pointer are stored,
  with sign extension to the canonical width on read), and tagged unions whose
  tag width varies per variant by mask or is assembled from several fields.
  The generator emits `extern struct { words: [N]u64 }` with explicit
  shift-and-mask accessors, the same as the C output.
- The `.bf` files go through the C preprocessor upstream: 35 `#include`s and
  about 100 `#ifdef CONFIG_*` blocks. `bfgen` handles these directives itself
  (`#include` of other `.bf` files, `#ifdef`/`#ifndef`/`#if`/`#else`/`#endif`,
  simple `#define`), evaluating conditions against the build config passed on
  its command line. No C tooling is involved in the build.
- Check: generate the C headers with upstream `bitfield_gen.py`, then a host
  test runs random values through both and compares the words.

## Milestones

Each ends in something that runs.

**M0. Skeleton, reference kernel, stub root task.**
- `build.zig` with host tools (`elf32`, `qemu-check`) and the reference
  kernel steps. Kernel config options and the `zig build qemu` step for zeL4
  itself come with M2, when there is a kernel to configure.
- A freestanding Zig root task of a few lines that prints through the
  `seL4_DebugPutChar` syscall. Every later check needs a user image, and
  nothing else supplies one until M6.
- Build the upstream C kernel for `pc99` x86_64 with printing enabled (the
  `X64_verified` config turns it off) as the reference. The Python generators
  need `ply` and possibly other modules that are not installed here, so this
  needs a venv.
- QEMU's Multiboot loader wants an ELF32 image, so the build converts the
  kernel ELF the way upstream does.
- *Check: the C kernel boots in QEMU and the stub root task prints.*

*Status: done.* `zig build test-ref` builds the reference kernel into `.ref/`,
converts it with `tools/elf32`, and boots it with `user/stub` under QEMU,
checked by `tools/qemu-check`. `zig build test-ref-cpus` repeats this on
`EPYC` (Zen 1), `EPYC-Rome` (Zen 2), `Skylake-Client` and `Skylake-Server`;
all pass under KVM and under the emulator (`-Dkvm=false`). Findings:
- The reference config overrides values inherited from `X64_verified.cmake`:
  bootinfo untyped caps back to the upstream default of 230 (50 dropped
  memory), XSAVE state x87+SSE+AVX (7, 832 bytes) instead of x87+SSE.
- QEMU's emulator (TCG) does not implement XSAVEC, so the reference uses
  XSAVEOPT. zeL4 will choose at boot (see Hardware baseline).
- QEMU's `Skylake-Client` model omits 1 GiB pages, which real Skylake parts
  have; tests use `Skylake-Client,+pdpe1gb`. `qemu64` lacks them too.
- Under TCG, `-cpu Opteron_G4` stopped at the CR4.OSXSAVE write with no
  exception logged; under KVM it booted. Moot now that the floor is Zen 1.
- Zig's self-hosted x86 backend cannot assemble the inline asm that kernel and
  runtime code needs, so freestanding images build with the LLVM backend.

**M1. Generators.** `bfgen` and `idlgen`. *Check: layout round-trip tests
against the C generator; generated enums match the C headers value for value.*

*Status: done.* `zig build` generates the Zig modules `structures`, `hardware`,
`shared_types`, `sel4_arch_types` (bitfields) and `api` (syscalls, invocation
labels) into `zig-out/gen/`, with no reference build or Python involved;
`zig build test` compiles every generated function. `zig build test-gen`
checks them against the reference build:
- `bfgen`'s preprocessing gives the same token stream as cpp's output for
  every input (`--check-pbf`).
- The C functions bfgen covers are exactly those in upstream's unpruned
  headers (1393 for x86 `structures.bf`, 1638 across all five oracle headers).
- Every generated function is run against upstream's C, translated to Zig
  by translate-c, on 500 random valid inputs per function. Arguments come
  from upstream's own getters, so their widths are upstream's, and include
  canonical-high pointers. Every shift case (left, none, flipped right,
  non-sign-extended) occurs in the x86 inputs. Planted bugs in shift amounts,
  sign extension and argument masks fail these tests.
- Syscall numbers, invocation labels and the `n*InvocationLabels` counts
  match translate-c's reading of the reference build's headers, and every
  name is present in both or neither.
- `build/config.zig` matches the reference build's `gen_config.json`.

Naming: C `X_t`/`X_get_f(x)`/`cap_untyped_cap_new(...)` become Zig
`X_t`/`x.get_f()`/`cap_t.untyped_cap_new(...)`; tag getters return the tag
enum. See the header of `tools/bfgen/emit.zig`.

Limits:
- Only one configuration is checked. Under MCS, SMP, IOMMU or VT-x the `.bf`
  branches and label numbering differ and have no oracle yet; add a second
  reference configuration before enabling any of them.
- The generated argument checks (asserts) are only shown not to fire on
  valid input; nothing tests that they fire on invalid input.
- The `hardware` module is empty on pc99 (the file declares no blocks), so
  its check is vacuous.
- The test steps use translate-c and seven small C header shims
  (`tools/bfgen/shim`, `tools/idlgen/shim`) to read upstream's output. They
  are test-only; nothing C is compiled into zeL4.
- `bfgen` rejects tag masks (used only by 32-bit ARM, RISC-V and x86) and tag
  slices (used only by AArch64). Add them, with oracles, with those architectures.

**M2. Kernel boots to idle.** Multiboot header, 32-bit entry, switch to long
mode, kernel page tables, GDT/IDT/TSS, serial console, ACPI table parsing
(MADT), LAPIC and IOAPIC, timer. *Check: prints a banner and takes timer
interrupts on every model in `test-ref-cpus`, under KVM and the emulator.*
Under KVM the guest runs on the Zen 3 host's silicon: CPU models only change
what CPUID reports. That tests feature detection, not vendor behaviour, so
Intel-specific paths (Meltdown mitigation) also run under the emulator.

*Status: done.* The Zig kernel (`kernel/`) boots from QEMU's Multiboot 1
loader, parses the memory map, command line and ACPI tables, loads the root
task image, builds the kernel window, installs GDT/IDT/TSS, enables the FPU
(XSAVE), PAT, SMEP and the LAPIC timer, masks the IOAPIC, and enters the idle
thread through upstream's exit path (`restore_user_context`, iretq). Timer
interrupts come in through upstream's entry stubs and saved-register layout.
Checks:
- `zig build test-kernel` (no reference needed): 100 timer ticks in the idle
  thread on `EPYC`, `EPYC-Rome`, `Skylake-Client` and `Skylake-Server`, under
  KVM and the emulator, in Debug and ReleaseSafe. (Replaced in M3 by the
  root tasks' checks.)
- `zig build test-bootlog`: meant to compare the boot log with the reference
  kernel's up to the kernel window. *Correction (found in M3):* both QEMU
  runs saved their log to the same file, so the tool compared one log with
  itself and this check proved nothing in M2. Fixed in M3, where the real
  comparison (which covers this range) passes.
- Struct layouts (`user_context_t`, `tss_io_t`, the per-CPU GDT/IDT/TSS
  block) are asserted against sizes and offsets from the reference kernel's
  debug info.
- By hand, through the QEMU monitor: CR0, CR4, EFER, GDT and IDT limits, the
  TSS descriptor and all LAPIC settings equal the reference kernel's. Not
  automated yet.

Findings and differences from upstream:
- Kernel stack: 16 KiB, not 4 KiB. Release builds use 656 bytes, but Debug
  builds use about 4.4 KiB (Zig's formatted printing and unoptimised frames)
  and overflowed into the kernel's top-level page table, which lies directly
  below the stack. A canary at the bottom of the stack is checked on every
  kernel exit and panics on overflow.
- Upstream's printf writes to I/O port 0 while no debug port is set (the
  first two "Boot config" lines); zeL4 drops those characters instead.
- Upstream's "not compiled for the current microarchitecture" warning is not
  ported: it only knows Intel model numbers, and zeL4 targets x86-64-v3.
- Not ported, failing loudly where reachable: Multiboot 2 (needed with GRUB,
  M7), VBE and memory-map copies for the bootinfo (M3), the sysret exit path,
  syscalls and user faults (M4), SMP (M8), IOMMU (M9). The nested-interrupt
  path is ported but has not been exercised.
- Toolchain notes: LLD places sections at explicitly given addresses even if
  misaligned (GNU ld's behaviour differs here), and drops the unreferenced
  Multiboot header in release builds unless it is marked `KEEP`; Zig's `"m"`
  asm operand passed the address of a pointer rather than the value
  (`ldmxcsr` faulted), so memory operands go through a register.

**M3. Object model and boot.** Kernel object layouts (TCB, CTE, CNode,
endpoint, notification, page tables, ASID pools), CDT insertion, the
scheduler and thread switch, and the boot code that creates the root CNode,
untypeds, bootinfo frame, initial thread and its address space. The stub
prints through the debug syscalls, so M3 also brings syscall entry, the debug
calls `SysDebugPutChar` and `SysDebugHalt`, and the sysret exit path. *Check:
the stub root task from M0 runs in user mode on zeL4; the boot log matches
the reference through the stub's output; a root task that dumps the bootinfo
frame prints the same on both kernels.*

Moved to M4 (changed during M3): untyped retype, endpoint and notification
operations, CDT deletion and revocation, and CNode operations. Only
invocations reach them, so nothing can exercise them before M4's decode path.

*Status: done.* zeL4 creates the root task the way upstream does: free
memory and the root server objects, the root CNode and its initial caps, IRQ
states, the bootinfo frame and extra bootinfo (ACPI RSDP, Multiboot memory
map, TSC frequency), the initial address space and ASID pool, the idle and
initial threads, and the untypeds. Then `schedule()` and `activateThread()`
enter the root task. Syscalls come in through upstream's entry stub; the
debug calls run through `slowpath` and `handleUnknownSyscall`, and return by
sysret. Timer interrupts drive `timerTick` and the scheduler. Checks:
- `zig build test-kernel`: on all four CPU models, the stub prints its
  marker, and `user/bidump` dumps its bootinfo and then spins for about
  100 ms (some 50 timer interrupts taken in ring 3, 10 timeslice expiries,
  each a reschedule). It checks that FS base, a general register and an AVX
  register survive. zeL4's halt report then adds a line (after everything
  upstream prints) with the number of timer ticks taken in user threads and
  the kernel stack high water; the test requires a nonzero tick count. This
  passes under KVM and the emulator, in Debug and ReleaseSafe;
  `test-ref-cpus` runs the same images on the reference kernel.
- `zig build test-bootlog`: with each root task, both kernels' output
  matches line for line from the first boot message to the halt report.
  This covers 53 lines with the stub and 179 with bidump, and includes the
  whole bootinfo dump. The halt report prints the kernel-entry record
  (`Unknown syscall, word: 65`) and the root TCB's address, so entry
  tracking, the CSpace lookup it does and the placement of the root server
  objects all match too. What is masked: the end of the reserved region
  (the two kernel images differ in size), and the RAM untypeds covering
  the images' memory, i.e. those below the first address where both
  kernels' RAM untypeds coincide (8 MiB here). The masked untypeds are
  still checked for shape: that address must not be above the next power
  of two over both images, and in each log the masked untypeds must be one
  contiguous run from the image base (the reusable boot part) and one
  contiguous run from the end of the images up to that address. A planted
  change to an unmasked line fails the comparison.
- Layouts of `tcb_t`, `cte_t`, `debug_tcb_t`, the bootinfo frame and the
  extra-bootinfo memory map are asserted against the reference kernel's
  debug info (pahole).
- Every kernel function is semantically analysed even if nothing calls it
  yet (`kernel/kernel.zig`), so code waiting for M4 is at least type-checked.

Findings and differences from upstream:
- The M2 boot-log comparison was vacuous (see the M2 correction): Zig runs
  steps with side effects in one shared output directory, so outputs need
  distinct names.
- Kernel stack high water: 7.2 KiB in Debug, 1.4 KiB in ReleaseSafe, of
  16 KiB.
- Globals that upstream leaves to zeroed BSS (kernel page tables,
  descriptor tables, the IRQ state table, the idle TCB) are zero-initialised
  explicitly; as `undefined` they only happened to work.
- zeL4's boot code lives in `.text`, not upstream's reclaimable `.boot`
  section, so less memory is returned to the root task after boot. Only
  boot-time content (32-bit entry, boot stack and page tables, `_entry_64`)
  lies below `ki_boot_end`.
- `userError` reports zeL4's function name and line, not upstream's, so
  its messages will differ from the reference's (M4 must mask them).
- `user_fpu_state_t` must not be aligned as a type: in C it is not, and
  aligning it to 64 rounds `tcb_t` up to 1216 bytes (upstream: 1176), which
  the layout asserts caught.
- The bidump's AVX check first failed on both kernels: the test passed
  Zig's `"m"` operand, which gives the address of a pointer (as in M2).

Not ported yet, failing loudly where reachable: `deriveCap` of untyped caps
(needs CDT queries, M4), IRQ signal delivery, the real system calls, user
faults, unknown-syscall traps and the remaining debug syscalls (M4). The
reference kernel's VBE path panics in zeL4 (QEMU's Multiboot loader passes
no VBE information).

Limits:
- There is only one thread, so thread switching between different threads
  and FPU ownership changes are not exercised yet; `switchToThread` only
  ever picks the root task again.
- The idle thread never runs in the M3 tests (the root task runs until it
  halts), so interrupts from the idle thread, the iret return to ring 0 and
  the `fpuDisabled` path lost the coverage M2 gave them, until M4's first
  blocking call.
- The masked RAM untypeds are checked only for shape, not compared.
- The GP-fault return of `x86_rdmsr_safe` (used by `tsc_init`) is never
  taken: only the emulator's Skylake-Client reads the MSR, and it returns 0
  without faulting, so the TSC is calibrated with the PIT everywhere.

**M4. Syscalls and IPC.** Syscall entry and decode, invocation handling,
untyped retype, CNode operations, CDT deletion and revocation, IPC
send/receive/call/reply, fault delivery, cap transfer, IRQ handler caps
including MSI, x86 vspace and I/O port invocations, FPU switching, domain
scheduler. *Check: `user/tests` output is identical on zeL4 and the C kernel.*

*Status: done.* The rest of the non-MCS uniprocessor x86_64 kernel is ported:
every syscall (`handleSyscall`), invocation decode for every object type,
untyped retype and reset, CNode operations, CDT deletion and revocation with
zombies and preemption points, endpoint and notification IPC, reply caps,
cap transfer, fault delivery and fault replies, double faults, TCB
invocations, x86_64 paging structures, frames and ASID pools, I/O ports,
IOAPIC and MSI IRQ handlers with signal delivery, domains, and the debug
syscalls `CapIdentify`, `NameThread` and `DumpScheduler`. Every kernel file is
type-checked whether or not anything calls into it yet (`kernel/kernel.zig`).

Checks:
- `user/tests`, a root task that runs over 400 system calls and
  invocations and prints every result: error codes and their message
  registers, cap types, IPC messages and badges, fault messages, registers,
  scheduler dumps. Six sections: CNodes and untyped (including revoking
  256 objects, 256 CNodes of 4096 slots, and resetting a 128 MiB untyped), threads (TCB invocations,
  priorities, yield, suspend/resume, copied registers, FPU state across
  switches including all of ymm7, the `fpuDisabled` fault), IPC (long
  messages, call/reply/ReplyRecv, SaveCaller, cap transfer and unwrapping,
  notifications and bound notifications, cancelling badged sends, deleting
  an endpoint with a waiter, every fault type, a double fault), vspace (each
  paging level, mapping errors, shared and read-only frames, unmapping and
  deleting mapped objects, large pages, ASID pools) and I/O (port caps, real
  RTC interrupts delivered through an IOAPIC handler while the idle thread
  runs, MSI decode, domains and a running two-domain schedule), and
  hostile arguments and traps (syscall numbers out of range, message info
  with every field at its maximum, huge register counts and flags, port
  numbers above 0xffff and at the top of the range, a thread without an
  IPC buffer, hlt, int3, int $0x80, divide by zero), aimed at places where
  C wraps or truncates a user value and Zig could panic instead. Its expectations only guard against tests that
  do not test what they claim; the reference kernel decides what is right.
- `zig build test-bootlog`: zeL4's output equals the reference kernel's
  from the first boot message to the halt report, 755 lines for
  `user/tests` (754 under the emulator, whose BIOS prints differently
  before the compared range), besides the stub's 53 and bidump's 174.
  `test-kernel` and `test-ref-cpus` run it on all four CPU models. All of
  this passes under KVM and the emulator, in Debug and ReleaseSafe, and
  twenty cross-paired runs of the two kernels, ten of each at once, compare
  equal in Debug and in ReleaseSafe.
- What `bootlog-diff` masks in addition to M3: the function and line in
  `userError` lines (zeL4's are its own; the message, thread, name and PC
  are compared), and the idle thread's IP in scheduler dumps (an address in
  the kernel image).
- Kernel stack high water: unchanged from M3 (7227 bytes in Debug); the
  deepest path is still boot.
- By hand: a planted bug (notifications overwriting instead of OR-ing
  badges) fails the comparison on exactly the line that shows it; with a
  temporary print, the preemption point returned `EXCEPTION_PREEMPTED`
  162 times in one run, 32 in untyped retypes (resets) and 130 in CNode
  revokes, each restarted after the timer interrupt, with the output still
  equal to the reference.

How it was ported: four parallel porting passes over disjoint files (caps
core; threads, TCBs and faults; IPC, syscalls and interrupts; x86 objects),
with shared naming rules so their cross-file calls met; then integrated and
compared against the reference.

Findings and differences from upstream:
- seL4's printf prints `%p` as `0x` and minimal hex digits, or `0`; the
  port first padded to 16 digits. Only the reference's output settled it.
- zeL4's `userError` colour codes differed from upstream's; now identical.
- Both kernels leave PIT channel 0 running in periodic mode after TSC
  calibration. An edge latched while its IOAPIC pin is masked is delivered
  the moment the pin is unmasked, before user space can attach a
  notification, and the IRQ is then masked as undelivered: a PIT-based
  test hung intermittently on both kernels. The test uses the RTC.
- The RTC's interrupts, 1024 a second, could each be there before a thread
  waited for them. The idle thread had not run by the scheduler dump after
  that, whose line for it then had another width: seen 2026-12-28 in 5 of 70
  boots of zeL4 (Debug, KVM), in none of 90 of the reference, and with 8192 a second in 25
  of 25 of either. The test now sets 16 a second: none in 100 boots.
- Workers report and then loop back to wait for the next command; the root
  task must let them get there (`settle` in `user/tests/workers.zig`)
  before changing them, or what they do in between depends on code
  generation: a ReleaseSafe worker whose FPU had just been disabled faulted
  on an SSE instruction in that gap and deadlocked both kernels.
- A thread's saved rsp, rcx and r11 depend on whether its last kernel entry
  was a syscall or a timer interrupt, so register dumps of threads that have
  run hide them.
- Upstream x86 lets a frame be mapped over an existing page without error;
  the root task image is mapped writable, text included; a reply to an
  unknown-syscall fault re-executes the syscall with the replied registers.
  (Behaviour of seL4, recorded because the tests depend on it.)
- `SysDebugNameThread` with no IPC buffer prints upstream's message and
  halts; upstream's NULL check is after an offset and never fires, so the C
  kernel faults instead. Spurious interrupts are now reported through
  `userError` as upstream does (M3 used a plain print).
- `invlpg` has a memory clobber so the compiler cannot move page-table
  writes past it.

Not ported, failing loudly where reachable: `SysDebugSnapshot` (capDL),
VT-x, IOMMU, MCS, SMP, benchmarks, hardware breakpoints, the fastpath (off
in the reference too).

Limits:
- Coverage is what `user/tests` exercises. Not exercised: huge (1 GiB)
  pages (the test untyped is 128 MiB), MSI delivery (no device raises one;
  only the handler cap is tested), level-triggered IOAPIC interrupts, the
  success paths of 16- and 32-bit port I/O, `TCBSetSpace` and `Configure`
  replacing a running thread's spaces, and most error paths of CNode Rotate
  and Mutate with guards. Nothing checks mechanically that every invocation
  label has a test.
- The idle thread's IP is masked, not compared.

**M5. Zig libsel4 and root task.** Generated stubs, bootinfo types, `user/rt`,
`user/hello`. *Check: a Zig root task retypes an untyped, spawns a second
thread and does an IPC round trip, on both kernels.*

*Status: done.* libsel4 for x86_64 in
Zig (BSD-2-Clause), as upstream's C names and representations: the raw layer
a typed API will sit on.
- `tools/idlgen` generates the client stubs (`sel4_client.h`) from the
  interface XML, packed exactly as `syscall_stub_gen.py` packs them
  (`tools/idlgen/stubs.zig`; installed as `zig-out/gen/sel4_client.zig`).
- `libsel4/types.zig`: types, constants, object types, the IPC buffer,
  bootinfo and fault definitions. `libsel4/sys.zig`: the IPC buffer
  accessors (`__sel4_ipc_buffer` is thread-local, as in C) and every
  syscall wrapper of this configuration, as inline asm. `libsel4/sel4.zig`
  is the root (`types`, `sys`, `client`, `api`).
- `user/rt`: entry, ELF TLS (variant II; `user/user.ld` now has `.tdata` and
  `.tbss`), debug output, panic handler, and starting threads in the root
  task's address space. `user/hello`: retypes an endpoint, notification
  and TCB, starts a thread and does a call with 10 message words and a cap,
  a reply, and a signal back; an initialised thread-local shows each thread
  starts from its own copy of the TLS image.
- `user/tests` now runs on libsel4 and rt: its message helpers use
  libsel4's syscalls, its CNode, retype and TCB helpers the generated stubs
  (through `user/tests/rec_sys.zig`, which records each stub's reply so the
  tests still print all of it), its workers rt's TLS. A raw syscall path
  remains for the malformed messages.

Checks:
- `zig build test-stubs`: every generated stub against the reference
  build's `sel4_client.h`, translated by translate-c, with the syscall
  primitives replaced on both sides by one recording mock. For 500 random
  argument sets and kernel replies per stub (half of them successes, so the
  output path runs), compared: invoked cap, tag, the four register words,
  every IPC buffer word and cap written (sentinel-filled, so "not written"
  differs from "wrote 0"), result and output structs. The two stub sets must
  be equal. A planted bit-offset error and a planted cap-index swap each
  fail on the first trial.
- `zig build test-libsel4`: types.zig against the reference build's libsel4
  headers: 225 constants by value, 78 types by size, alignment and every
  field's offset and size, and both directions of name coverage (506 C
  names) with listed exceptions. sys.zig must have every function upstream's
  syscall and function headers define, except those listed with the
  configuration that removes them (benchmarks, MCS, SMP, VT-x, dangerous MSR
  access, code injection, the TLS-base syscall, error-IPC reporting).
  Planted errors fail: a wrong constant, swapped fields, a deleted constant,
  a dropped alignment, and a missing `seL4_Wait` (which the first version
  of sys.zig did lack: the type oracle cannot see syscalls). The IPC buffer
  accessors run on the host.
- `zig build` compiles every libsel4 function for the user target
  (`zig-out/libsel4-codegen.o`).
- On the kernels: hello matches between zeL4 and the reference (61 lines;
  60 under the emulator), and so does user/tests on libsel4 (755; 754),
  with test-kernel and test-ref-cpus on all four CPU models, under KVM and
  the emulator, in Debug and ReleaseSafe. Eight runs of each kernel, all at
  once, give sixteen cross-paired comparisons that all match, for both
  root tasks in Debug and in ReleaseSafe; under the emulator, six runs of
  each give 36 matching comparisons for user/tests.

Findings:
- translate-c renders the C stubs' register loops
  (`((seL4_Word *)&regs->rflags)[i]`) as indexing a single-item pointer,
  which Zig rejects; the oracle build patches that one pattern. C's
  `ReadRegisters`/`WriteRegisters` stubs read or write past
  `seL4_UserContext` when `20 < count`; the Zig stubs stop at its end (the
  kernel sees the same message).
- The kernel does not write the message-info register for a signal
  received on a notification or a failed non-blocking receive. The tests'
  old raw path zeroed it first; libsel4, like the C, does not, so such
  replies show whatever the caller had there (identical on both kernels).
  A test that took a nonzero label from a non-blocking receive to mean "a
  fault arrived" broke in ReleaseSafe; faults are now recognised by their
  badge.
- An unknown-syscall fault message reports the thread's rcx, r11 and rsp
  as its saved context holds them: what the syscall entry saved, or what an
  earlier timer interrupt left there. Which one is timing (a reference run
  under the emulator differed from seven others), so user/tests hides those
  three in such messages, as it already did for register dumps; the M4
  output printed them and was stable only by luck.
- An `export fn` in an imported file is not reliably analysed: a ReleaseSafe
  tests image had no `_start` (and no loadable segments). `rt.panic` now
  references `_start`, so installing rt's panic handler links the entry.
- Upstream's non-MCS `seL4_Wait` returns nothing; `seL4_NBWait` exists only
  under MCS.

Limits:
- The syscall asm is checked only by running it: every wrapper user/tests
  and hello use (Call, CallWithMRs, Send, NBSend, Recv, NBRecv, Reply,
  ReplyRecv, Signal, Wait, Poll, Yield, DebugPutChar, DebugHalt,
  DebugDumpScheduler, DebugCapIdentify, DebugNameThread) runs on both
  kernels; the other `*WithMRs` variants, DebugPutString and DebugSnapshot
  do not.
- Only the stubs user/tests and hello call (retype, the CNode operations,
  TCB Configure, SetPriority, Read/WriteRegisters) run on a kernel; the
  rest are checked against the C only.
- No typed API yet (error unions, typed caps); that is the first item of
  "Userspace, drivers and the GPU".

**M6. Conformance.** Fetch sel4test and run it against zeL4. This needs the
seL4 userland build (`repo`, seL4_tools, seL4_libs), which is not on this
machine; it is the first step that pulls in outside code. *Check: sel4test
passes with the same skips as the C kernel.*

*Status: done.* `zig build test-sel4test` (opt-in) fetches sel4test, builds
it, runs it on the reference kernel and on zeL4, and compares the results
test by test.
- `tools/ref/sel4test-fetch.sh` clones each project of sel4test-manifest
  48936c9 (the revision that pins seL4 at c98d70adf) at its pinned commit
  into `.ref/sel4test`, without `repo`; the kernel is the local `../seL4`,
  which must be clean at c98d70adf. opensbi (RISC-V) is skipped.
- `tools/ref/sel4test-build.sh` builds it for x86_64 pc99 with sel4test's
  own settings overridden and every `Kernel*` option given; the build fails
  unless its `gen_config.json` equals the reference build's. Simulation
  test settings are on (no cache tests, no hardware debug API).
- Both kernels boot the same `sel4test-driver` image with the QEMU command
  of the other tests, except the machine and memory: `-machine pc -m 3G`,
  as sel4test's own `simulate` script. `tools/sel4test-diff` reduces each
  log to the tests started and a pass/fail result for each, and requires
  the same tests, in the same order, with the same results, and both runs
  reaching the summary. Output is not compared line by line: it carries
  timings and addresses. `--flaky NAME` reports a difference in a named
  test without failing; nothing uses it at present.

Checks:
- 127 tests run (the 16 domains enable the domain tests); both kernels pass
  all 127, in Debug and ReleaseSafe, under KVM and the emulator.
- Before the final machine settings (q35, 512 MiB): 4 runs per kernel on
  each of the four CPU models under KVM, and Debug and ReleaseSafe zeL4 and
  the reference under the emulator; both kernels passed 126 and failed
  FRAMEEXPORTS0001, and the reference also failed PREEMPT_REVOKE in about
  a third of KVM runs (see findings). With `pc` and 3 GiB: 6 runs of each
  kernel (and 6 of ReleaseSafe zeL4) under KVM, all 127 passing.
- The suite takes about 25 to 30 s under KVM; under the emulator, about
  35 s for the reference and ReleaseSafe zeL4, 110 s for Debug zeL4.

Findings:
- **Root CNode size.** The reference config came from upstream's
  `X64_verified.cmake`, with a 2^19-slot root CNode. With it, the
  sel4test driver aborts before any test starts, on the C kernel too
  (`allocman_utspace_add_uts failed` in `handle_device_untyped_cap`; the
  cause inside allocman was not traced). With 13 bits, sel4test's
  simulation value and otherwise the same config, it runs; zeL4 and the
  reference now use 13 bits. `user/tests` put its objects at slot 0x40000
  and assumed 19 bits; it now uses slot 0x1000 and reads the size from the
  bootinfo.
- **Bug: overlapping image move.** At boot the loaded user image is moved
  down to the end of the kernel image. When the image is bigger than the
  boot module (a large .bss), source and destination overlap; upstream's
  memcpy copies forwards, which is correct for dst < src, but Zig's
  @memcpy forbids overlap and zeL4 panicked. Now `std.mem.copyForwards`.
  `user/hello` has an 8 MiB stack so `test-bootlog` covers this (checked by
  restoring @memcpy: zeL4 panics).
- **FRAMEEXPORTS0001** maps every frame size it can allocate, 1 GiB
  included. On q35 (512 MiB to 3 GiB) no 1 GiB frame is left to the test
  and it fails on both kernels; on `pc` with 3 GiB it passes on both.
- **PREEMPT_REVOKE** doubles a CNode until revoking it is preempted twice,
  leaking memory each round. With 512 MiB it sometimes ran out of memory
  first: the reference in 8 of 10 named KVM runs, ReleaseSafe zeL4 in 2 of
  10 and in 6 of 12, Debug zeL4 (slower, so preempted sooner) never. The
  failures differed after the out-of-memory point (the reference failed a
  stack allocation, zeL4 a TCB allocation); zeL4's image is about 5.9 MiB
  smaller, leaving more memory, and with 506 MiB of guest memory zeL4
  failed exactly as the reference does. With 3 GiB it does not run out.
- QEMU's Skylake-Client model lacks 1 GiB pages, which both kernels require
  ("Huge page not supported"); the tests add `+pdpe1gb`, as before.

Not yet covered:
- The SMP, MCS, IOMMU, hardware debug and benchmark test sets (not ported),
  and sel4test's Release and verification configurations.
- Only the default test set; sel4test's regex and halt-on-failure options
  are unused so far.

**M7. Real hardware.** Boot through GRUB/UEFI. *Check: sel4test on the Ryzen 5
3600, and on an Intel Skylake-or-later machine when one is available.*

*Status: in progress; steps 1, 2, 2a, 2b, 3, 3a, 4 and 5, the reference framebuffer console and step 6 on the Ryzen 5 3600 done.* Sub-steps below. Steps 1 to 4 run in QEMU and
stay comparable with the reference; steps 5 and 6 are on the test machine.

Spike (2026-12-16, QEMU q35, OVMF `edk2-x86_64-code.fd`, GRUB 2.12 built with
`grub-mkstandalone -O x86_64-efi`, boot files on a `fat:rw:` drive):
- GRUB's `multiboot2` rejects the images from `tools/elf32` ("invalid section
  header table offset in e_shoff": the tool writes no section headers) but
  loads the ELF64 kernels of both zeL4 and the reference directly. QEMU's
  `-kernel` still needs the ELF32 image.
- zeL4 reaches its `Multiboot 2 is not supported yet` panic, as expected.
- The reference kernel appeared to hang with no output, with or without
  `console_port=0x3f8`. It did not hang (see step 1): it ran the root task
  to its `seL4_DebugHalt` and printed to the wrong port.
- GRUB needs `efi_gop`/`all_video` loaded or it reports "no suitable video
  mode"; it then passes a framebuffer tag, which the reference records and
  zeL4 must port.
- `grub-mkrescue` is installed but xorriso and mtools are not; the plan does
  not depend on them.

Proposed steps:
1. **Reference under GRUB/UEFI in QEMU.** *Done (2026-12-16).* gdb on QEMU's
   stub found the reference in the idle thread after `handleUnknownSyscall`
   (the root task's `seL4_DebugHalt`): it had booted and run `bidump` to the
   end. Kernel output goes to `debug_port`, not `console_port`, and
   `cmdline_parse` defaults `debug_port` from the BIOS data area at 0x400
   when 0x410 reports serial ports. OVMF has no BIOS data area: 0x400 held
   0x213 and 0x410 0x4802 (four ports), so every byte went to I/O port
   0x213. zeL4's `cmdline.zig` does the same. Not a bug to fix: under UEFI
   the command line must give `debug_port=0x3f8` (and `console_port`). With
   it the reference prints its whole boot log and `bidump`'s output.
   Also seen in that log:
   - OVMF's GOP framebuffer is 800x600 at **24** bpp (pitch 2400) at
     0x80000000, so the console must handle 24 and 32 bpp.
   - GRUB's module name is empty; the module is placed at 0x1780000.
   - The memory map has 30 entries (types 1, 2, 3, 4 and 20) and a reserved
     region at 0xfd00000000 (above `PADDR_TOP`), which becomes device
     untypeds as with `-kernel`.
   - ACPI comes from the Multiboot 2 RSDP tag (revision 2, with XSDT); the
     reference still walks the RSDT.
   - On the test machine the same BIOS-data-area garbage would send output
     to an arbitrary I/O port. The stick's `grub.cfg` gives
     `debug_port=0x3f8` (no device there: reads return 0xff, so the
     busy-waits end and the bytes are lost). `debug_port=0` is not an
     option: upstream's `uart_drv_putchar` then writes to port 0, the DMA
     controller.
2. **Port Multiboot 2**, function for function: `try_boot_sys_mbi2` replacing
   the panic in `boot_sys.zig`, the `fb_info` in `boot_state`, and the
   `SEL4_BOOTINFO_HEADER_X86_FRAMEBUFFER` extra-bootinfo chunk in `boot.zig`.
   *Done (2026-12-16).* `kernel/arch/x86/kernel/multiboot2.zig` mirrors
   upstream's `multiboot2.h` (packed sizes asserted; the framebuffer chunk is
   22 bytes). As upstream, the Multiboot 2 path does not call `acpi_init`:
   the RSDP comes only from the ACPI tags and `try_boot_sys` validates it
   (with no tag it is all zeros, which passes the checksums and fails later,
   as upstream). Upstream's "region not addressable" check is always false
   with a 64-bit word and is left as a comment.
   Checked by hand under GRUB/OVMF (q35, EPYC, KVM; `bootlog-diff` on the two
   logs): `stub` and `tests` match the reference line for line (74 and 776
   lines). `hello` and `bidump` differ, and both differences come from
   where GRUB puts the boot module: directly after the kernel image, which
   is 0x65f000 bytes for the reference and 0x123000 for zeL4, so the module
   sits at 0x1780000 under the reference and at 0x37b000 under zeL4.
   - `bidump`: the low RAM untypeds differ below about 32 MiB, further up
     than `bootlog-diff`'s untyped mask accepts (`UntypedMaskTooHigh`).
   - `hello`: under zeL4 the 8.3 MiB image does not fit between the module's
     end and the memory hole at 0x800000, so `find_load_paddr` loads it at
     0x900000. `try_boot_sys` then moves everything from the module's end
     to the load end down to the kernel's end (size 0xc84000, not the
     image's 0x857000), hole included. This is upstream's code
     (`ui_p_regs.end = ui_p_regs.start + load_paddr - mods_end_paddr`); the
     reference does the same whenever its module lands below a hole.
     **Upstream bug:** the copy reads and writes the hole, which on
     OVMF is ACPI NVS memory (type 4 at 0x800000 to 0x900000), and the root
     task's image frames then cover it. Fixed in both kernels, see step 2a.
   Step 3 must make the two kernels' module placement comparable (see
   there).
2a. **Fix the userland image move** (decided 2026-12-16). *Done
   (2026-12-16).* The bug was wider than step 2 recorded: upstream never
   checks the move's destination against the memory map either. Under
   GRUB/OVMF the unpatched reference moves `hello` (0x857000 bytes) from
   0x18d8000 to its kernel end at 0x75f000, so [0x75f000, 0xfb6000) covers
   the hole at 0x800000 even though the module sits well above it.
   - Fix, the same in zeL4's `boot_sys.zig` and in
     `tools/ref/patches/0001-x86-boot-move-only-the-loaded-image.patch`
     (GPL-2.0-only, like the code it changes): move only the loaded image
     (`ui_info.p_reg`), to `find_load_paddr(ki_end, size)`, the first RAM
     at or above the kernel's end that holds it; leave it where it is if
     that is not below its load address (only possible with an unsorted
     memory map), so the forward copy never overlaps the wrong way.
     `find_load_paddr` now skips regions wholly below `min_paddr`; upstream
     let `end - start` wrap and returned `min_paddr` unchecked, which with
     a UEFI memory map's small low regions would pick non-RAM.
   - Without a gap between the modules and the image and with RAM after the
     kernel, both versions move the same bytes to the same place and print
     the same line; the `-kernel` comparisons (unpatched reference) pass
     unchanged in all four configurations.
   - `arch_init_freemem` still reserves one span from 1 MiB to the image's
     end, so when the image ends up above a hole, the RAM between the
     kernel's end and the hole stays reserved (wasted, not misused).
     Upstream's structure is kept.
   - The patched reference is built by `tools/ref/build.sh <src> .ref
     patched` from a copy of the source (`.ref/src-patched`) into
     `.ref/build-patched`; `../seL4` and `.ref/build` stay upstream. It is
     for the GRUB/UEFI comparisons (step 3) and the hardware runs.
   - Under GRUB/OVMF, both kernels now place `hello` at 0x900000 (zeL4
     loads it there and leaves it; the patched reference moves it there),
     and `bootlog-diff` of the patched reference against zeL4 matches for
     `hello` (82 lines) and `bidump` (237 lines).
   - New check in `bootlog-diff`, on both raw logs: the image move's
     source and destination each lie inside one "Adding physical memory
     region" range. Shown to fail on the unpatched reference's `hello` log
     under GRUB/OVMF (`UserImageOutsideRam`) and in a unit test.
   - **`bootlog-diff` mask widened** (reason): `bidump` under OVMF failed
     `UntypedMaskTooHigh`. The dropped low RAM untypeds end at 0x800000 in
     both logs, where OVMF's firmware hole begins, and the first common RAM
     untyped is 0x808000, past the power-of-two bound. Past a hole both
     kernels' untypeds restart at the same region start, so the dropped runs
     may now end short of the threshold provided they end at the same
     address in both logs, with no RAM untyped in either log between there
     and the threshold; a run that ends early in one log only is still an
     error (unit-tested).
2b. **Boot modules below the kernel** (found 2026-12-16 by step 3). *Done
   (2026-12-16).* In ReleaseSafe, zeL4's kernel image is 0x82000 bytes, and
   GRUB put the `stub` root task (39 KiB) at 0x78000, below the kernel.
   GRUB's multiboot2 places a module wherever it fits, low memory included;
   its `--quirk-modules-after-kernel` exists only for Multiboot 1 ("invalid
   file name" under multiboot2). Upstream asserts that the modules end above
   the kernel, and zeL4 panicked there. Without the assertion (an upstream
   release build), the image would be loaded from the module's end, over the
   kernel. Fixed the same way in zeL4 and in
   `tools/ref/patches/0002-x86-boot-allow-modules-below-the-kernel.patch`:
   the image is loaded from the higher of the modules' end and the kernel's
   end. Since step 2a that is the only use of the modules' end. On the test
   machine a small root task could land below 1 MiB the same way.
   **Untested on the reference:** in every GRUB run so far the reference's
   module lies above its kernel (its image is 0x65f000 bytes; even the
   ReleaseSafe `stub` module went to 0x7b6000), so patch 0002's C path has
   not run in QEMU; only zeL4's has (ReleaseSafe `stub`, module at
   0x78000).
3. **GRUB/OVMF test variants.** *Done (2026-12-16; sel4test 2026-12-17,
   step 3a).* Separate steps, outputs named apart from the `-kernel` runs:
   `test-kernel-grub` (zeL4, each root task on the four CPU models),
   `test-ref-cpus-grub` (the patched reference, the same), `test-bootlog-grub`
   (`bootlog-diff` of the patched reference against zeL4, each root task),
   `test-sel4test-grub` (step 3a), and `test-grub` (all four).
   `zig build ref-patched` builds the patched reference on its own.
   - No `tools/grub-image`: `build.zig` builds one `BOOTX64.EFI` with the
     host's `grub-mkstandalone`, whose embedded configuration finds the ESP
     and reads `/boot/zel4/grub.cfg` there, and a WriteFiles step lays out
     each run's ESP (`EFI/BOOT/BOOTX64.EFI`, `boot/zel4/{kernel,rt,grub.cfg}`).
     GRUB takes the ELF64 kernels. `grub.cfg` passes `console_port=0x3f8
     debug_port=0x3f8` (step 1) and loads `efi_gop`/`all_video`.
   - QEMU serves the ESP read-only (`fat:` with `readonly=on`), so the
     firmware cannot write into the build cache; the default disk device
     refuses a read-only drive ("Block node is read-only"), so it is a
     virtio-blk device. OVMF comes from `-Dovmf=` (default
     `/usr/share/qemu/edk2-x86_64-code.fd`). Timeouts: 120 s under KVM, 300 s
     emulated (sel4test 300 s and 1800 s).
   - The comparison uses the patched reference (steps 2a and 2b); the
     module's address no longer decides where the image ends up, so nothing
     is equalised. New `bootlog-diff` mask: see step 2a (the memory hole).
   - Results (2026-12-16): `test`, `test-gen`, `test-kernel`, `test-ref-cpus`,
     `test-bootlog`, `test-sel4test` and `test-grub` pass under KVM and the
     emulator, in Debug and ReleaseSafe. Under GRUB, `bootlog-diff` matches
     `stub` (74 lines), `bidump` (237), `tests` (776) and `hello` (82). In
     ReleaseSafe zeL4's `stub` run takes the module-below-the-kernel path
     (step 2b).
   - Planted bug: zeL4's Multiboot 2 memory tag parsing with each region's
     end a page short; `test-bootlog-grub` failed on the "Adding physical
     memory region" lines; restored.
   - Emulated runs give logs one line shorter than under KVM (both kernels
     alike).
3a. **sel4test under UEFI: a patched sel4test.** *Done (2026-12-17).*
   - Unpatched, sel4test does not run under UEFI on either kernel: both
     boot it to user space, then its driver stops with
     `init_timer@main.c:181 [Cond failed: error] Failed to setup the
     timers` and halts before "Test suite". libplatsupport's `acpi_init`
     looks for the RSDP only in the BIOS area (0xe0000 to 0xfffff), which
     UEFI firmware without a CSM does not fill. From the source, the driver
     then finds no HPET and falls back to the PIT, whose setup fails; the
     log does not show this (the driver's warnings are not printed at its
     log level), only the final error.
   - Both kernels already pass the RSDP to the root task
     (`SEL4_BOOTINFO_HEADER_X86_ACPI_RSDP`; under GRUB both `bidump` logs
     show the same 36 bytes).
   - `tools/ref/sel4test-patches/0001-…` (BSD-2-Clause, as sel4test and
     util_libs) adds `ltimer_default_init_with_rsdp` to libplatsupport
     (`ltimer_default_init` with `ltimer_default_describe_with_rsdp`) and
     makes the driver's `init_timer` use it with the RSDP from the extended
     bootinfo, falling back to `ltimer_default_init` when the chunk is
     missing. The bootinfo holds the kernel's packed 36-byte
     `acpi_rsdp_t`; libplatsupport's is padded, so 36 bytes are copied
     into a zeroed one.
   - `tools/ref/sel4test-patch.sh` copies `.ref/sel4test` (without its
     build directories) to `.ref/sel4test-patched` and applies the
     patches, only when a project revision or a patch changes (the copy
     and its build are then remade, so a removed patch cannot leave stale
     objects); `sel4test-build.sh` builds it with the same config check. The ESP
     steps that copy its image are ordered after that build (checked from
     a removed `.ref/sel4test-patched`).
     `zig build sel4test-patched` builds it on its own. Only
     `test-sel4test-grub` uses it; `test-sel4test` keeps the unpatched
     tree.
   - With the patch, both kernels run the suite under GRUB/UEFI: 127 tests,
     all passing, the same tests as with `-kernel`. So the missing RSDP was
     the cause. The PIT fallback was not observed directly, and why it fails
     was not investigated; on hardware without an HPET in ACPI it would
     matter.
   - The patch does not change the suite under SeaBIOS: the patched image
     under `-kernel` gives the reference and zeL4 the same 127 results,
     and its reference log has the same tests and results, in order, as the
     unpatched image's.
   - Planted bugs in zeL4: a wrong error code for "ASIDControlMakePool: No
     unallocated pools found" fails `test-sel4test-grub` on VSPACE0004
     (`sel4test-diff: 1 difference(s)`); a wrong badge delivered to a
     waiting thread by `sendSignal` hangs the suite and the zeL4 run times
     out. Two other badge bugs went unnoticed by sel4test (so by
     `test-sel4test` too): `sendSignal` overwriting instead of OR-ing the
     badge of an active notification, and storing badge+1 when an idle,
     unbound notification is signalled. `test-bootlog` (`user/tests`)
     catches the first (M4); the second is a coverage gap to note for
     `user/tests`. All restored.
   - Results (2026-12-17): `test`, `test-gen`, `test-kernel`,
     `test-ref-cpus`, `test-bootlog`, `test-sel4test` and `test-grub`
     (now with `test-sel4test-grub`) pass under KVM and the emulator, in
     Debug and ReleaseSafe. The four runs took 3.1, 2.7, 7.7 and 4.5 minutes
     (Debug KVM, ReleaseSafe KVM, Debug emulated, ReleaseSafe emulated).
4. **Framebuffer console** (decided 2026-12-16: the test machine has no
   serial port). *Done (2026-12-17); what was built and checked is under
   "Result" below, the plan as written first is kept above it.* New code with no upstream counterpart, in
   `kernel/plat/pc99/fbcon.zig`, marked as zeL4-only:
   - A second sink behind `kernel_putchar` (`kernel/machine/io.zig`): every
     byte that goes to the serial port also goes to the screen, so serial
     output, and with it every comparison in QEMU, is unchanged.
   - The framebuffer comes from the Multiboot 2 framebuffer tag (GOP linear
     RGB, 24 or 32 bpp). Output from before the tag is parsed is buffered and
     drawn once the framebuffer is known.
   - Enabled by a command-line option (`fb_console`); upstream's
     `cmdline_parse` ignores unknown options, so both kernels can take the
     same command line.
   - Drawing: an 8x16 bitmap font, scaled 2x on large screens. The font must
     be public domain or GPL-2.0-compatible; it is kept as data in
     `kernel/`, not fetched. Lines wrap to the top of the screen instead of
     scrolling, because reads from an uncached framebuffer are slow; the
     line after the cursor is cleared so the newest output is easy to find.
   - Mapping: the kernel window covers physical addresses below
     `PADDR_TOP` (510 GiB: `PPTR_TOP - PPTR_BASE`; first written here as
     512 GiB). A framebuffer placed above that (above-4G
     decoding with a large BAR) needs its own mapping or the firmware
     option turned off. The caching type comes from the firmware's MTRRs
     (normally UC or WC for the BAR); check this, since a cached mapping
     would leave output unwritten.
   - The framebuffer region still goes to the root task as device untyped
     memory, as upstream does. A root task that maps it shares the screen
     with the kernel; sel4test does not.
   - Check, in QEMU: with OVMF's GOP, take a `screendump` (lossless PPM)
     at halt, decode the glyph cells back to text against the same font,
     and compare with the serial log's last screenful. Plant a bug (a wrong
     glyph, a dropped character) to show it fails.
   Result (2026-12-17):
   - `kernel/plat/pc99/fbcon.zig` (zeL4-only), hooked into
     `kernel_putDebugChar` (`kernel/machine/io.zig`), which both `printf`
     and `SysDebugPutChar` reach, before the CR insertion and before the
     UART write. It gets exactly the bytes the debug port gets (only when
     `x86KSdebugPort` is set), so the screen can be checked against the
     serial log; to see output without a UART, keep `debug_port` set (the
     writes to an absent UART end at once, see the hardware risks).
   - `fb_console` is parsed with `parse_bool` after upstream's options and
     not printed. `boot_sys` calls `fbcon.setup` after reading the
     Multiboot information, whichever tag came first; Multiboot 1 leaves
     `fb_info` zero, so `-kernel` runs never enable it. Output before that
     is kept in a 16 KiB BSS buffer and drawn then (in the GRUB runs 36
     lines, about 2 KiB).
   - Font: Spleen 8x16 2.3.0 (BSD-2-Clause, GPL-compatible; licence and
     source commit in `kernel/plat/pc99/font.zig`, which keeps Spleen's
     licence), printable ASCII only, all 95 glyphs distinct. The rest of
     `kernel/` stays GPL-2.0-only.
   - Validation: direct RGB (type 1), 24 or 32 bpp, pitch at least width
     times bytes per pixel, at least one column and two rows, and the whole
     framebuffer below 4 GiB, which head.zig's boot page tables map at
     `PPTR_BASE` and the kernel window maps in every address space after
     that. Anything else leaves the console off without a message. A
     framebuffer above 4 GiB (above-4G decoding) is not supported yet
     (it is now: step 6's results, "Framebuffer above 4 GiB").
   - Drawing as planned: 2x from 1600 pixels wide; `\n` wraps to the top
     and clears the new row and the one after it, only as far as each row
     was drawn (a per-row count; the screen is cleared whole at setup), so
     a newline costs what its rows held, not two full rows. ANSI CSI sequences are
     dropped (the `userError` colours), `\r` and other controls dropped,
     `\t` pads to a multiple of 8, bytes from 0x80 show as `?`; the
     model is written out in fbcon.zig's header. A flag stops re-entry
     (a panic inside the console drops the console's share of its output).
   - `qemu-check --screendump=<file>` switches the `mon:stdio` multiplexer
     to the monitor (Ctrl-A c) after the marker and linger, runs
     `screendump` and waits for the next prompt; the saved log stops
     before that.
   - `tools/fbcon-check` (BSD-2-Clause) decodes the PPM cell by cell
     (every pixel exactly black or white, each 2x2 block uniform, each cell
     a glyph of the font) and compares it with the screen its own copy of
     the model gives for the serial log from "Boot config: debug_port"
     on. The font is shared (BSD), so a bug in the font data would not be
     caught; the drawing code is not shared. Unit tests cover the model.
   - `zig build test-fbcon-grub` (part of `test-grub`): each root task,
     with `fb_console` on both kernels, in three modes: OVMF's default
     (800x600, 24 bpp, 1x, 100x37 cells), `gfxpayload=1920x1080x32` (2x,
     120x33) and `1280x2048x32` (1x, 160x128; QEMU's VGA offers the mode
     with `xres`/`yres`). `bootlog-diff` of the reference against zeL4
     (the serial output is unchanged with the option on) and `fbcon-check`
     of zeL4's screen. The tall mode holds `stub`'s and `hello`'s whole
     output, so the replayed early lines and the memory map's tabs are on
     screen; `tests` puts `userError` escapes and long wrapped lines on
     the final screen; the other runs wrap. Also sel4test (the patched
     image) on zeL4 with the console on, in the default mode:
     `sel4test-diff` against the reference's `test-sel4test-grub` log
     (127 tests agree) and `fbcon-check` (its summary is on the screen).
     sel4test prints through `SysDebugPutChar`
     (`LibSel4PlatSupportUseDebugPutChar=ON` in its build), so step 6's
     check can be read off the screen.
   - Planted bugs, each failing `test-fbcon-grub`, all restored: tab stops
     every 4 columns (the two whole-output runs); the glyph after `e` drawn
     for `e` (every run); the row after the cursor not cleared (the
     wrapped runs); the early output not replayed (every run but the
     800x600 `stub` one); the per-row count not kept (the wrapped runs).
   - Found by it: a race in `user/tests` (threads, the yield test). The
     root task and worker0 run at equal priority and both printed; with the
     console's slow drawing (Debug, emulated, 2x) a timeslice ended inside a
     print and the other thread flushed the shared print buffer again
     ("root: before yieroot: before yield" in one run, "worker 0: hello"
     twice in another). This broke the rule that only one runnable thread
     prints. The root task now prints before starting worker0, and worker0
     sets a flag (the `write` command) instead of printing; the root task
     prints the flag after its yield ("root: after yield, worker0 wrote
     1"), which keeps the evidence that the yield switched threads: a
     planted no-op `handleYield` in zeL4 fails `test-bootlog` on that line
     ("wrote 0"). (With the first fix, the worker only echoing, the same
     planted bug passed.) `tests`' output is one line shorter.
   - Results (2026-12-17): `test`, `test-gen`, `test-kernel`,
     `test-ref-cpus`, `test-bootlog`, `test-sel4test` and `test-grub`
     (with `test-fbcon-grub`) pass under KVM and the emulator, in Debug and
     ReleaseSafe (4.1, 3.7, 11.8 and 6.6 minutes, with the sel4test run on
     the console); the Debug emulated `test-fbcon-grub` also passed three
     times on its own after the first fix of the race below.
     `tests`' log is one line shorter than before (774 lines match
     emulated), one fewer than the figures in steps 3 and 3a. The
     kernel stack high water reported at halt is 7844 bytes in these Debug
     runs (7227 was M3's figure, before M4 to M7).
   - A blank screen without a serial port: a framebuffer above 4 GiB
     leaves the console off (until its own mapping, in step 6's results),
     and output from a panic before
     `fbcon.setup` (while reading the Multiboot information) is never
     drawn. On the test machine either looks like a dead machine.
   - Untested: hardware. The caching type of the framebuffer comes from
     the firmware's MTRRs through the kernel window's write-back PAT entry;
     if the firmware leaves the framebuffer write-back, output could stay
     in the cache. Also a root task that maps the framebuffer (it is still
     device untyped memory, as upstream). The reference's console is the
     separate reference patch (below; `test-fbcon-ref-grub`).
5. **USB stick** (decided 2026-12-16; *done 2026-12-17*): the ESP layout from step 3 (GRUB
   standalone EFI, `grub.cfg`, kernel, root task) on a FAT32 stick. A
   `zig build` step writes the tree into a directory; copying it to the
   stick is done by hand. Secure Boot off; CSM not needed.
   Result (2026-12-17):
   - `zig build usb --release=safe` writes the tree to `zig-out/usb`:
     `EFI/BOOT/BOOTX64.EFI` (the same standalone GRUB as step 3),
     `boot/zel4/grub.cfg`, `boot/zel4/kernel`, the root tasks `stub`,
     `bidump`, `tests`, `hello` and the patched sel4test image
     (`sel4test`, step 3a). ReleaseSafe for the stick: safety checks stay
     on and the console draws faster than in Debug; root tasks and kernel
     take the same mode. Not part of plain `zig build` (it needs GRUB and
     sel4test); built from scratch (no `zig-out/usb`, no
     `.ref/sel4test-patched`) it fetches and builds what it needs.
     (`zig-out/esp` is left over from an earlier install and not used.)
   - `grub.cfg` for a machine without a serial port: the menu is on the
     screen, waits for a key (`timeout=-1`) and has one entry per root
     task and sel4test, all zeL4 with `console_port=0x3f8 debug_port=0x3f8
     fb_console`; GRUB adds its serial terminal only when `serial` finds a
     port. `gfxpayload=auto`: GRUB sets a graphics mode and passes it on.
     With the console terminal, `keep` booted the kernel in GRUB's text
     mode with no framebuffer tag (found in `test-usb`; the step 3 runs
     used the serial terminal, where it did not matter).
   - Reference kernel entries: at first none, since without its own
     console the reference would show a blank screen. With the reference
     framebuffer console (below) the menu has the same five entries for
     it after zeL4's ("reference: stub" and so on, booting
     `boot/zel4/kernel-ref`, built from `.ref/build-patched-fb`).
   - `zig build test-usb` (part of `test-grub`) boots the tree itself, one
     run per entry, choosing it with a `boot/zel4/test.cfg` (`set
     default=N`, `timeout=0`) that `grub.cfg` sources if present and only
     the test adds: each entry's markers, `fbcon-check` of the screen
     (800x600, the mode `auto` picks under OVMF), and for sel4test
     `sel4test-diff` against the reference's `test-sel4test-grub` log.
     Planted bug: the `stub` entry loading `bidump` failed exactly that
     run; restored. Without `test.cfg`, a screendump shows the menu with
     the five entries waiting (before the reference entries were added).
   - Results (2026-12-17): the full set of steps (`test-grub` now with
     `test-usb`) passes under KVM and the emulator, in Debug and
     ReleaseSafe (4.8, 4.4, 13.9 and 7.1 minutes). One earlier ReleaseSafe
     emulated run failed `test-fbcon-grub`'s `tests` comparison on the
     int3 fault's flags (0x10202 on zeL4, 0x202 on the reference): the RF
     bit of a trap's saved flags depends on how the worker last entered
     the kernel, which is timing. `user/tests` (hostile.zig) now clears RF
     in the user exception faults it prints, as it already hides other
     timing-dependent registers.
   - Copying, by hand: a USB stick with one FAT32 partition (GPT with an
     EFI System Partition, or MBR); copy the contents of `zig-out/usb`
     (the `EFI` and `boot` directories) to its root. Firmware: Secure
     Boot off, boot the stick in UEFI mode (no CSM needed).
6. **Hardware runs** (*done on the Ryzen 5 3600, 2026-12-17: every root
   task and sel4test pass on both kernels; an Intel machine is still to
   come*) on the test machine (not the dev host, which only
   builds the stick). There is no captured log, so the check is what the
   screen shows: each root task's final marker, then sel4test's summary
   (127 tests, all passed) on zeL4, from the patched sel4test image (step
   3a; the unpatched one finds no timer under UEFI). sel4test keeps the simulation settings
   (hardware debug API and cache tests off). Results are recorded here by
   hand.
   Instructions (2026-12-17):
   - The stick, on the dev host: `zig build usb --release=safe` writes
     `zig-out/usb`. Find the stick with `lsblk` (it is erased; unmount any
     partitions mounted automatically), give it one FAT32 partition and
     copy the `EFI` and `boot` directories to its root, e.g. with
     `/dev/sdX` the stick:
     `sudo parted /dev/sdX -- mklabel gpt mkpart ESP fat32 1MiB 100% set 1 esp on`,
     `sudo mkfs.vfat -F 32 /dev/sdX1`, `sudo mount /dev/sdX1 /mnt`,
     `sudo cp -r zig-out/usb/EFI zig-out/usb/boot /mnt/`, `sudo umount /mnt`
     (an MBR table with one FAT32 partition works too). The stick then
     holds `EFI/BOOT/BOOTX64.EFI` and `boot/zel4/` (`grub.cfg`, `kernel`,
     `kernel-ref`, `stub`, `bidump`, `tests`, `hello`, `sel4test`).
     Copy it again whenever the tree changes.
   - Firmware: Secure Boot off (GRUB is unsigned); boot the stick in UEFI
     mode (the "UEFI:" entry if it is listed twice; no CSM); Above 4G
     Decoding off, and Resizable BAR off if offered (both consoles needed
     the framebuffer below 4 GiB, or the screen stayed black after GRUB;
     since the change under "Framebuffer above 4 GiB" in the results,
     both may be on);
     the onboard or primary display output, where the firmware's GOP
     draws, if there is a choice.
   - Running: GRUB's menu waits for a key, with ten entries, `zeL4: ` and
     `reference: ` each followed by stub, bidump, tests, hello and
     sel4test. Each run ends halted with its output on the screen; reset
     or power-cycle for the next. The screen wraps to the top instead of
     scrolling, and the blank row below the cursor marks where the newest
     output ends: read the lines just above it. Photograph each screen.
     The serial options in the entries are harmless without a port.
   - Expected, zeL4 and the reference: stub `ZEL4-STUB-OK`; bidump
     `ZEL4-PREEMPT-OK` (zeL4 then `ZEL4-USER-TICKS-OK` too); tests
     `ZEL4-TESTS-OK`; hello `ZEL4-HELLO-OK`; sel4test "Test suite passed.
     127 tests passed. 56 tests disabled." (about 30 s under KVM; maybe
     longer on hardware). Run each reference entry first: if it fails too,
     the cause is the machine or firmware, not zeL4. The two screens' last
     lines should match apart from addresses, timing-dependent values and
     bidump's extra marker.
   - If something goes wrong: a black screen after GRUB on both kernels
     points at a framebuffer above 4 GiB, a failure before the console
     starts, or a cached framebuffer; output that stops early or a reset
     points at the risks below (ACPI, memory map, x2APIC, timer
     calibration); failing sel4test tests may be timing-dependent, so
     compare with the reference's run. Only zeL4 failing is the case to
     bring back, with photos of both kernels' last screens.
   - Record here: the machine model and CPU, and for each entry on each
     kernel its last lines or the photo's reading.
   - GRUB always prints "WARNING: no console will be available to OS"
     when it loads either kernel (also in QEMU): their Multiboot 2 headers
     ask for no console, and GRUB still sets the graphics mode. It is not
     an error. A screen that keeps GRUB's text after it means the console
     did not start (on the test machine: Above 4G Decoding on; the runs
     need it and Resizable BAR off).
   Results:
   - 2026-12-17, first run: with Above 4G Decoding on, every entry left
     GRUB's text on the screen (the console off: framebuffer above 4 GiB,
     as expected). With it and Resizable BAR off, "zeL4: stub" ran
     to the end on the screen (1680x1050 over HDMI to DVI, so 2x glyphs):
     `ZEL4-STUB-OK`, the halt report and `ZEL4-USER-TICKS-OK` (kernel
     stack high water 1008 bytes, ReleaseSafe). The boot log shows several CPU
     entries in the MADT (the photo shows APIC ids up to 0xd, all but the
     first "Not recording": single core), two IOAPICs (the second not recorded), 6 available
     memory regions up to 0x83f380000 (about 33 GiB) and 1 CPU detected.
     CPU: AMD Ryzen 5 3600 (Zen 2, 6 cores, 12 threads, which fits the
     MADT's APIC ids up to 0xd); machine model not recorded.
   - 2026-12-17, all ten entries (photos, not kept in the repo):
     - stub, bidump, tests, hello: pass on both kernels (`ZEL4-STUB-OK`;
       `ZEL4-PREEMPT-OK`, zeL4 also `ZEL4-USER-TICKS-OK`, 70 ticks;
       `ZEL4-TESTS-END failures=0`, `ZEL4-TESTS-OK`; `ZEL4-HELLO-OK`).
       The visible lines agree between the kernels apart from what
       `bootlog-diff` masks (`userError` line numbers such as
       decodeInvocation/469 against /643, the load address of the image,
       0x187000 against 0x763000, and the reserved region's end). zeL4's
       kernel stack high water: 1008 (stub, bidump), 1200 (tests), 1160
       (hello) bytes.
     - zeL4's hello run printed "Received unhandled reserved IRQ: 7" once,
       before `ZEL4-HELLO-BEGIN`; the reference's run did not. IRQ 7 is
       the legacy PIC's spurious vector, which can arrive at any time even
       with the PIC masked, and upstream prints the same message for it; to
       be checked with repeated runs on both kernels before calling it
       timing.
     - sel4test: fails the same way on both kernels, before any test: its
       HPET driver (libplatsupport) stops with "hpet_init@hpet.c:222 This
       driver expects hpet timer0 to be 64bit", then "Failed to setup the
       timers" and abort. This machine's HPET timer 0 is 32-bit (Linux
       on it: "hpet0: 3 comparators, 32-bit 14.318180 MHz counter", at MMIO
       0xfed00000, vendor 0x1022 (AMD) in the HPET id 0x10228201; AMI
       firmware). A sel4test problem, not a kernel one; it needs a
       sel4test patch (another timer, such as the PIT, when the HPET is not
       usable) before sel4test can run here.
     - Fix (2026-12-17): `tools/ref/sel4test-patches/0002-sel4test-use-the-pit-when-the-hpet-is-32-bit.patch`
       (BSD-2-Clause). `ltimer_hpet_describe_with_region` checks timer 0's
       size (new `hpet_supports_64bit_timer0`) and fails for a 32-bit one,
       printing "HPET timer0 is not 64 bit: using the PIT instead" (at
       error level, since sel4test shows only errors), so
       `_ltimer_default_describe` takes its PIT path. That path had never
       worked in the driver: it did not set up the IO port ops, so
       `pit_init` returned EINVAL ("Failed to setup the timers", also the
       failure step 3a saw without ACPI tables). The driver now calls
       `sel4platsupport_new_arch_ops`. The timer firmware setting is not
       offered on the test machine's board.
     - Checks: `zig build test-sel4test-pit-grub` (part of `test-grub`)
       runs the patched sel4test on both kernels with QEMU's HPET off
       (`-machine hpet=off`; QEMU's HPET is always 64-bit), so sel4test uses
       the PIT: 127 tests agree, all passing. Before the IO port fix it
       failed on both kernels at the timer setup. Forcing the new check to
       report 32-bit (restored) made `test-sel4test-grub` print the message
       and pass on the PIT on both kernels, with QEMU's HPET present. With
       the 64-bit HPET, the runs are unchanged. The full set of steps
       passes under KVM and the emulator, in Debug and ReleaseSafe (6.9,
       6.3, 19.0 and 10.6 minutes).
     - On the test machine (2026-12-17, stick with the patched sel4test):
       "zeL4: sel4test" and "reference: sel4test" both end with "Test suite
       passed. 127 tests passed. 56 tests disabled." and "All is well in
       the universe". The last screens agree apart from `userError` line
       numbers (decodeX86MMUInvocation/1474 and /1427 on zeL4, /1370 and
       /1307 on the reference) and object addresses. The PIT message had
       wrapped off the screen by the end.
   - Wanted later (decided 2026-12-17): run with Above 4G Decoding and
     Resizable BAR on. Both consoles then need to map a framebuffer above
     4 GiB (possibly above the kernel window's 510 GiB), in zeL4 and in the
     reference patch, checked in QEMU with a high BAR first.
   - Framebuffer above 4 GiB (started 2026-12-17; not yet tried on the
     test machine):
     - Both consoles (`kernel/plat/pc99/fbcon.zig`, and `fbcon.c` in
       `tools/ref/fb-patches`): a framebuffer wholly below 4 GiB is drawn
       through the boot page tables at once, as before. Any other gets its
       own mapping: `map_kernel_window` maps it with 2 MiB pages in the
       device gigabyte (`KDEV_BASE`), PD entries 256 to 510 (up to 510
       MiB of framebuffer; upstream uses entry 0 for the device page table,
       entry 1 for the kernel log buffer and entry 511 for the benchmark
       trace log), uncached but open to the firmware's write-combining
       MTRRs (PCD set, PWT clear: PAT entry 2, UC-, both at power-on and
       as `init_pat_msr` sets it, so also before `init_cpu`; the boot
       window's mapping is write-back). Every address space shares it through the
       top PML4 entry. The console keeps buffering until `boot_sys` has
       switched to the kernel's page tables, then starts
       (`fbcon.windowActive`, `fbcon_window_active`) and draws what was
       kept: about 3.3 KB in QEMU by then. If the test machine prints more
       than the 16 KiB buffer holds before that point, the bytes beyond it
       are dropped: the screen shows the first 16 KiB, then continues from
       the switch. A panic before that point is not drawn. Physical
       addresses below 2^51 are accepted (the limit of the 2 MiB entry's
       address field), so a BAR above the kernel window's 510 GiB works
       the same way.
     - No QEMU display puts its framebuffer above 4 GiB (VGA,
       bochs-display and virtio-vga have 32-bit BARs, at 0x80000000;
       virtio-gpu-pci gives GRUB no linear framebuffer; ramfb's stays below
       4 GiB with 8 or 16 GiB of RAM). So a test-only command-line option,
       `fb_console_remap` (parsed by both kernels, not printed), takes the
       own-mapping path for any framebuffer. `zig build
       test-fbcon-remap-grub` (part of `test-grub`): both kernels with it,
       in the 1920x1080x32 and 1280x2048x32 modes (VGA, 2 MiB-aligned) and
       with ramfb (`-vga none -device ramfb`: OVMF's framebuffer in RAM, at
       0x1e8cf000, not 2 MiB-aligned), each root task: `bootlog-diff` of
       the two kernels and `fbcon-check` of both screens. All 24 screens
       match. Planted bugs, restored: zeL4 without the offset in the first
       page failed exactly the four ramfb zeL4 runs; the C mapping one page
       short made every reference run fault before its end marker.
     - On the test machine, in this order (copy the stick again first):
       1. Above 4G Decoding and Resizable BAR off, as in the runs above;
          in GRUB, press `e` on an entry, add ` fb_console_remap` after
          `fb_console` on the `multiboot2` line, and boot with Ctrl-X.
          This tests the new mapping and its cache type on the real GPU
          apart from the address. Try "zeL4: stub" and "reference: stub".
       2. Both settings on, the entries unchanged. If the screen stays
          blank, boot Linux with the same settings and record
          `sudo dmesg | grep -i -E "efifb|framebuffer"` (the address).
     - Untested: an address above 4 GiB itself (only on the test machine),
       and the 2 MiB branch of upstream's `map_kernel_window` (`CONFIG_HUGE_PAGE`
       off), which the reference build does not use.

Hardware risks, to be observed on the reference first if it can show
output (see open questions):
- A long, fragmented UEFI memory map against the memory-region limit and
  the 230 bootinfo untypeds (both kernels drop the excess the same way, but
  the root tasks' untyped search assumes a region at 16 MiB or above).
- ACPI: zeL4 parses the RSDT like upstream; a firmware with only an XSDT, or
  an RSDP only from the Multiboot 2 tag, is untested.
- Firmware that enables x2APIC (zeL4 and the reference use xAPIC).
- The BDA (`console_port` default) is meaningless under UEFI. With no UART
  at 0x3f8, port reads return 0xff, so upstream's busy-waits in
  `serial_init` and the put-char loop end at once and the bytes are lost;
  the framebuffer sink must not depend on `console_port` being set.
- PIT-based TSC calibration on a board where the PIT may be gated.
- GRUB placing the kernel at 1 MiB when the firmware has reserved memory
  there.
- sel4test tests that depend on timing; on hardware there is no captured
  log, but the reference with the same console runs from the stick, so the
  two kernels' screens can be compared by eye.

- **Reference framebuffer console** (decided 2026-12-16): the same console
  as a C patch applied by `tools/ref` to a separate reference build, used
  only for the hardware runs; the QEMU comparisons keep the unpatched
  reference. On the test machine both kernels are then run and their
  screens compared.
  Result (2026-12-17):
  - `tools/ref/fb-patches/0001-pc99-framebuffer-console.patch`
    (GPL-2.0-only; the font header in it is Spleen's, BSD-2-Clause): a C
    copy of `kernel/plat/pc99/fbcon.zig` in
    `src/plat/pc99/machine/fbcon.c` (same model, limits, state and
    functions, `fbcon_` prefixed; a `fbcon_start` helper holds the
    checks that Zig's `setup` leaves with `return` under a `defer`), with
    the font as `include/plat/pc99/plat/machine/fbcon_font.h`, generated
    from `font.zig`. Hooks at zeL4's points: `kernel_putDebugChar` draws
    when `x86KSdebugPort` is set, before `uart_console_putchar`'s CR
    insertion; `cmdline_parse` reads `fb_console` with `parse_bool`
    after `disable_iommu`, not printed; `boot_sys` calls `fbcon_setup`
    after reading the Multiboot information (all under `CONFIG_PRINTING`).
    Made with `diff -u` from a scratch copy; it applies after
    `tools/ref/patches`.
  - `tools/ref/build.sh <src> <out> patched-fb` applies `patches/` then
    `fb-patches/` into `.ref/src-patched-fb` and builds
    `.ref/build-patched-fb` (`zig build ref-patched-fb`). `.ref/build-patched`
    is unchanged (same stamp), and every other GRUB step keeps it.
  - `zig build test-fbcon-ref-grub` (part of `test-grub`): the console
    reference in the three modes of `test-fbcon-grub` with each root task:
    `bootlog-diff` of its serial log against zeL4's console run (serial
    output unchanged by the patch) and `fbcon-check` of its screen against
    its own log; sel4test in the default mode: `sel4test-diff` against
    `test-sel4test-grub`'s reference log (127 tests agree) and
    `fbcon-check`. All 13 screens match.
  - Planted bugs in the C, restored: tab stops every 4 columns failed the
    two whole-output runs (1280x2048 `stub` and `hello`); the early output
    not replayed failed every run but the four default-mode root-task runs
    (there the early lines have wrapped off the screen), as the same plants
    did for zeL4's console.
  - The USB stick has the reference entries (step 5); `test-usb` boots all
    ten.
  - Results (2026-12-17): the full set of steps (`test-grub` now with
    `test-fbcon-ref-grub` and ten `test-usb` runs) passes under KVM and
    the emulator, in Debug and ReleaseSafe (6.1, 5.6, 16.2 and 9.3
    minutes). From scratch (no `.ref/src-patched-fb`,
    `.ref/build-patched-fb` or `zig-out/usb`), `zig build usb` builds the
    console reference.
  - Untested: hardware, as for zeL4's console.

**M8. SMP.** Needed for any modern CPU to be useful. *Check: sel4test SMP
configuration in QEMU and on hardware.*

*Status: done (2026-12-17 to 2026-12-18), steps 0 to 9.* Upstream's x86_64
SMP support: about 1,200 lines in `src/smp`, `src/model/smp.c`,
`src/arch/x86/smp`, `smp_sys.c` and their headers, plus about 380
`ENABLE_SMP_SUPPORT`/`NODE_STATE` sites in code zeL4 has ported (most in
`thread.c`, `tcb.c`, `syscall.c`, `statedata.h`, `c_traps.c`,
`boot.c`, `vspace.c`). The single-core configuration stays the default,
and every existing step must pass unchanged after each step below.

Steps:
0. **Baseline.** *Done (2026-12-17).* The full matrix on HEAD (`90300a6`)
   before any M8 change passes (7.4, 6.9, 25.3, 11.0 min).
1. **SMP reference configuration.** *Done (2026-12-17).* `tools/ref/build.sh
   smp` builds the unpatched source with `KernelMaxNumNodes=4` and
   `KernelNumDomains=1` (upstream allows SMP only with one domain; with
   more, `KernelMaxNumNodes` is silently left at 1), so
   `CONFIG_NUM_DOMAIN_SCHEDULES` becomes 2, into `.ref/build-smp`, with
   generator oracles in `.ref/oracle-smp`. Its config differs from the
   single-core one only in `MAX_NUM_NODES`, `ENABLE_SMP_SUPPORT`,
   `NUM_DOMAINS` and `NUM_DOMAIN_SCHEDULES`. With `-smp 4` it prints a
   "Starting node #N with APIC ID N" line for each other core after the
   reserved regions. `stub` and `bidump` (no invocations: the SMP
   configuration adds `TCBSetAffinity`, which shifts every later
   invocation label, so the other root tasks need an SMP libsel4 first) on
   the four CPU models, KVM and TCG, three runs each: the repeats are
   identical, and the models differ only as on one core (firmware memory
   map entries, CPU warnings).
2. **Two configurations in the build.** *Done (2026-12-17).*
   - `build.zig`'s `configure()` makes, per configuration, the generated
     code (bitfields, syscall numbers, invocation labels, stubs), libsel4
     and the root tasks: `up` (the default, used by every existing step)
     and `smp` (`zconfig.smp`: 4 nodes, 1 domain, 2 domain schedule
     entries; root tasks named `*-roottask-smp`). `test-bfgen`,
     `test-idlgen`, `test-stubs`, `test-libsel4` and `test-config` run
     for both, against `.ref/build`/`.ref/oracle` and
     `.ref/build-smp`/`.ref/oracle-smp` (`zig build ref-smp`);
     `check-style` reads both configurations' generated code. Planted:
     `max_num_nodes = 2` in the SMP preset fails `config-check smp`.
   - libsel4 takes its configuration from the build (`sel4_config`):
     `types.zig`'s `CONFIG_*` constants (now also `CONFIG_NUM_DOMAINS`,
     `CONFIG_NUM_DOMAIN_SCHEDULES`, `CONFIG_ENABLE_SMP_SUPPORT`), and
     `sys.zig`'s `seL4_DebugGetThreadAffinity`, which is `void` without
     SMP (`check.zig` reads a `void` declaration as absent, and compares
     a Zig bool with C's 1).
   - `tools/ref/build.sh` now builds libsel4's generated headers
     (`sel4_client.h`, `invocation.h`, `syscall.h`, `types_gen.h`,
     `shared_types_gen.h`) explicitly. `.ref/build` only had them from an
     earlier run, so a fresh checkout would have failed `test-libsel4` and
     `test-stubs`.
   - `user/tests` read two things from the configuration instead of
     assuming one core's: the domain count (1 under SMP; the domain
     scheduler run needs two and is skipped with a line saying so) and the
     first unused system call number (-15, or -17 with SMP's
     `SysDebugSendIPI` and `SysDebugGetThreadAffinity`; upstream's x86
     `SysDebugSendIPI` halts the kernel). Their output on one core is
     unchanged.
   - `zig build test-ref-smp`: each SMP root task on the SMP reference with
     `-smp 2`, `4` and `8` on the four CPU models; passes under KVM and
     TCG. `tests` and `hello` with `-smp 4`, three runs on each model
     and accelerator: the repeats are identical; between accelerators only
     RFLAGS in two register dumps differs (0xa07 under KVM, 0xa87 under
     TCG), as kernels are only compared on one accelerator.
   - The trampoline page (`BOOT_NODE_PADDR`, 0x1000) is in OVMF's first
     usable region (`[0, 0xa0000)`). Upstream also checks it against
     Multiboot's `mem_lower`, which Multiboot 2 boots must supply (step 8).
3. **Node state.** *Done (2026-12-17).* `ksSMP[node]` (`model/statedata.zig`,
   upstream's `smpStatedata_t`: `cpu`, the x86 `archNodeState_t` with its
   `modeNodeState_t`, then `system`, `nodeState_t`) holds the node state in
   both configurations; upstream uses plain globals on one core.
   `NODE_STATE()`, `NODE_STATE_ON_CORE(core)`, `ARCH_NODE_STATE()` and
   `MODE_NODE_STATE()` return an entry's struct, so `NODE_STATE(ksCurThread)`
   reads `ks.NODE_STATE().ksCurThread`. `CURRENT_CPU_INDEX()` is the
   constant 0 on one core (a compile error under SMP until step 4).
   - Node state: `ksReadyQueues`, both ready-queue bitmaps,
     `ksCurThread`, `ksIdleThread`, `ksSchedulerAction`, `ksCurFPUOwner`,
     `ksDebugTCBs`; arch: `x86KScurInterrupt`, `x86KSPendingInterrupt`,
     `x86KSCurrentFSBase`, `x86KSCurrentGSBase`, `x86KSGPExceptReturnTo`;
     mode: `x64KSCurrentCR3`. `ipiReschedulePending` comes with the IPIs
     (step 5). 206 uses rewritten; the trap stubs' `LOAD_USER_CONTEXT`
     reads `ksSMP` plus `ksCurThread`'s offset.
   - The full matrix passes (7.7, 7.5, 23.3, 13.1 min), and `bench-ipc`
     shows no cost on one core (see "IPC benchmark").
4. **Per-core entry and data.** `node_info` and the `%gs`-based trap entry
   (`swapgs`), per-core kernel and IRQ stacks, `getCurrentCPUIndex`, and
   the layout constants that change under SMP (read from `hardware.h`).
   *Done (2026-12-17).*
   - `kernel/arch/x86/64/model/smp.zig` (upstream `64/mode/model/smp.h`
     and `64/model/smp.c`): `nodeInfo_t` (`stackTop`, `irqStack`,
     `currentThreadUserContext`, `index`; offsets 0, 8, 16, 24 asserted,
     as in the reference's `ptype /o`), `node_info`,
     `getCurrentCPUIndex` (`%gs:24`) and `mode_init_tls`, called in
     `try_boot_sys` where upstream calls it (`copy_boot_code_aps`
     before it is step 6). `CURRENT_CPU_INDEX()` reads it under SMP.
   - Trap entry (`traps.zig`): `MAYBE_SWAPGS` on the user path of every
     stub (label `2:`, which the idle thread's interrupts also take) and in
     `handle_fastsyscall`; `LOAD_USER_CONTEXT`, `LOAD_KERNEL_STACK` and
     `LOAD_IRQ_STACK` through `%gs` with the offsets from `@offsetOf`.
     Kernel exceptions and nested interrupts take no `swapgs` (the
     kernel's GS is live). Exit (`c_traps.zig`): `swapgs` before the
     return, and on the `iretq` path `swapgs`, `%gs:8`, `swapgs`, as
     upstream. `Arch_switchToThread` and `Arch_switchToIdleThread` set
     `currentThreadUserContext`. The user GS base is read and written
     through `IA32_KERNEL_GS_BASE` under SMP (`machine.zig`).
   - `kernel_stack_alloc` is `[max_num_nodes][size]`; the stack paint,
     canary and high-water functions take the node (`paint(0)` runs before
     `mode_init_tls`, when `CURRENT_CPU_INDEX()` cannot be read yet;
     a kernel exception that early would fault again reading it). The TSS,
     GDT, IDT and IRQ-stack users index by `CURRENT_CPU_INDEX()`.
     `create_idle_thread` makes one idle thread per node.
   - The layout constants that change under SMP are the TLB bitmap's
     (`TLBBITMAP_PPTR`, below `PPTR_BASE`): step 6 with the bitmap.
   - On one core the 256 interrupt stubs, `handle_interrupt`,
     `nested_interrupt`, `interrupt_return`, `kernel_exception`,
     `handle_fastsyscall`, `c_x64_handle_interrupt` and
     `c_nested_interrupt` disassemble to the same instructions as at
     `918101c` (addresses masked); `restore_user_context` differs (the
     canary check takes the node).
   - The file-scope "SMP is not ported" compile errors are gone; what is
     reachable and not ported panics at run time
     (`SysDebugSendIPI`/`SysDebugGetThreadAffinity`, `TCBSetAffinity`),
     so `zig build kernel-smp` builds the SMP kernel.
   - Brought forward from step 7, so that the comparison below can pass:
     `tcb_t.tcbAffinity` (SMP only; offsets as the reference's
     `ptype /o`), set for new TCBs, the idle threads and the initial
     thread; the per-node debug TCB lists; the scheduler dump's `Core`
     column.
   - New step `test-bootlog-smp1`: the SMP zeL4 kernel against the SMP
     reference, `-smp 1`, every SMP root task, boot to halt, with no new
     mask. All match (53, 167, 61 and 749 lines). `zig build` also builds
     the SMP kernel, so both configurations are type-checked.
   - Plants that fail that step: reading the user GS base with `rdgsbase`;
     the idle thread's interrupts skipping `swapgs`; `LOAD_IRQ_STACK`
     with the wrong `%gs` offset; the `iretq` path without its
     `swapgs` pair.
   - New check in `user/tests` (`threads`): two workers set their GS
     base (`wrgsbase`), the root task reads worker0's registers (GS base
     saved on entry) and both report it again after switches. A
     one-core exit hook that does not restore the GS base fails
     `test-bootlog` (worker0 reports worker1's).
   - Differences from upstream: zeL4's `interrupt_t` is i64 (upstream's
     is 4 bytes), so `archNodeState_t` differs; upstream's
     `PAD_TO_NEXT_CACHE_LN` adds a whole line when the struct is already
     a multiple of one, zeL4 pads by alignment; zeL4's kernel stacks are
     16 KiB (`kernel_stack_bits` 14), the reference's 4 KiB.
   - The full matrix passes, `test-ref-smp` and `test-bootlog-smp1`
     included (7.6, 7.1, 17.7, 11.3 min).
   - Left for step 6: `map_kernel_window` (`tlb_bitmap_init`),
     `acpi_madt_scan`, `init_irqs` and `try_boot_sys`; each new node
     calls `stack.paint(node)` before its first `restore_user_context`,
     or the canary check panics.
   - Left for step 7, and marked by no compile error. Per-node uses that
     step 3 wrote as `NODE_STATE()` (the current node): `addToBitmap`,
     `removeFromBitmap`, `tcbSchedEnqueue`/`Append`/`Dequeue` (the
     thread's node's queues), `nativeThreadUsingFPU`, `switchFpuOwner`
     and `fpuRelease`, `possibleSwitchTo` and `schedule`, `restart`,
     `doReplyTransfer`, `sendIPC`/`receiveIPC`, `sendSignal`,
     `setIRQState`, `invokeIRQHandler_AckIRQ`, `remoteQueueUpdate`,
     `remoteTCBStall` and `decodeSetAffinity`. The TLB bitmap and
     shootdown sites in both `vspace.c` files: `setVMRoot`,
     `flushTable`, `flushPD`, `flushPDPT`, `hwASIDInvalidate`, the
     unmap functions and the `perform...Map` invocations.
5. **Lock and IPIs.** The CLH lock (its acquire loop serves IPIs while it
   spins), `NODE_LOCK` on every kernel entry, remote calls and the IPI
   vectors. Shared state that upstream marks `volatile` or reaches with
   `__atomic` uses atomics or volatile pointers. *Done (2026-12-18).*
   - `kernel/smp/lock.zig` (`smp/lock.h`, `lock.c`), `kernel/smp/ipi.zig`
     (`smp/ipi.h`, `ipi.c`), `kernel/arch/x86/smp/ipi.zig` and
     `kernel/arch/x86/64/smp/ipi.zig` (remote calls),
     `kernel/arch/x86/model/smp.zig` (`cpu_mapping`), `apic_send_ipi_core`.
     Layouts and call numbers equal the reference's (gdb `ptype /o` of
     `clh_lock_t`, `clh_node_t`, `ipi_state_t` and both call enums).
   - Wired in: the lock in `c_handle_interrupt` (not for the remote call
     vector), `c_handle_syscall`, `restore_user_context` and
     `try_boot_sys`; vectors 158 and 159 as `IRQIPI`;
     `ipiReschedulePending`, sent at the end of `schedule`; the `tlb.h`
     wrappers' remote halves (every mask is still 0); `SysDebugSendIPI`,
     which on x86 prints an error and halts.
   - The lock and barrier words are atomic loads and stores with the
     ordering of upstream's fences.
   - Difference from upstream: `handleIPI` tests this core's IPI flag
     before it reads the remote call and its arguments. Upstream reads them
     first and tests the flag in `handleRemoteCall`. A spurious interrupt
     (its call was already served while waiting for the lock) is handled
     without the lock, so another core can start a new call between the two;
     this core would then run the old call and acknowledge the new one, such
     as a TLB shootdown. With upstream's order the contention test below
     fails in every run.
   - zeL4 only: `lock.assertHeld()` in `slowpath`, `c_handle_interrupt`
     and `boot_sys`. `NODE_UNLOCK_IF_HELD` accepts a lock that was never
     taken, so a missing acquire would otherwise show only as a race.
   - Plants, each failing the `tests` root task on the SMP kernel at
     `-smp 1`: no unlock on exit, and no `myreq = watch` (both hang); no
     lock in the system call entry, in the interrupt entry or at the end of
     boot; no `clh_lock_init`.
   - Temporary checks, not in the build. (a) At boot the core sent itself
     each remote call except the stall, and a reschedule, through the APIC:
     both vectors arrive, each handler runs, the flag and barrier end right,
     and the tests still pass. (b) `lock.zig` and `ipi.zig` in a host
     program, four threads with their own GS base, the APIC write left out:
     1.2 million contended acquisitions with 150,000 remote calls, three
     runs each in Debug and ReleaseSafe, keep exclusion and every call's
     arguments. A core that does not wait for the lock fails it.
   - On one core in ReleaseSafe the kernel's code is the same as at
     `9b72f15` except `userError` line numbers and padding.
   - The full matrix passes, `test-ref-smp` and `test-bootlog-smp1`
     included (7.7, 8.1, 24.1, 11.9 min).
   - Not tested until step 6 starts other cores: IPIs between cores, and
     `ipiStallCoreCallback` on either path.
   - To check in step 7: upstream saves the user's FS and GS bases in
     `c_entry_hook`, after taking the lock. A thread stalled while its
     system call waits for the lock never gets there, so a base it changed
     with `wrfsbase` since its last kernel entry looks lost.
   - Left for step 7: `remoteQueueUpdate`, `remoteTCBStall`,
     `switchFpuOwner` on another core, `migrateTCB`,
     `SysDebugGetThreadAffinity`.
6. **Starting the other cores.** `boot_cpu_start` (16-bit code copied to
   `BOOT_NODE_PADDR`, under 0x400 bytes), `smp_sys.c` (INIT/SIPI,
   `boot_node`), the TLB bitmap. *Done (2026-12-18).*
   - `head.zig` (`boot_cpu_start`, `_start_ap64`, `_entry_ap64`),
     `kernel/arch/x86/kernel/smp_sys.zig`, `apic_send_init_ipi` and
     `apic_send_startup_ipi`, `init_core_state` taking a scheduler action,
     and `try_boot_sys` calling `copy_boot_code_aps` and `start_boot_aps`.
     The cores start one at a time, set themselves up, and idle.
   - `kernel/arch/x86/kernel/tlb_bitmap.zig` and `TLBBITMAP_PPTR`: set in
     `setVMRoot`, cleared in `invalidateLocalASID`, copied by
     `copyGlobalMappings`. Nothing reads it yet (`tlb_bitmap_get`: step
     7), so no test can show a mistake in it.
   - The kernel gives its boot memory (`.phys`, `.boot`) to user space.
     A core uses it only until it increments `smp_aps_index`, which node 0
     waits for; from there on it runs only `.text`. (Upstream's
     `init_core_state` is `BOOT_CODE` although `boot_node` calls it after
     that point, the race its comment on `boot_node` describes.)
   - zeL4 only: `boot_node` paints its stack (the canary) and asserts that
     it holds the lock.
   - New step `test-bootlog-smp` (brought forward from step 8):
     `test-bootlog-smp1`, and the same comparison at `-smp 2`, `4` and
     `8`. All match with no new mask. The threads all run on node 0 until
     step 7; the scheduler dump lists each node's idle thread, which the
     node itself adds, so the comparison shows that every node got there.
   - Plants at `-smp 4`, each failing: no startup IPI, no copy of the boot
     code, no `smp_aps_index` increment, every node using node 0's data, no
     stack paint (hang, reset or panic); no lock in `boot_node`, node 0 not
     waiting for the new node (caught by the log comparison only: the root
     task itself still passes; the latter prints a log too large to read).
   - Temporary check, not in the build: node 0 made 20,000 remote calls (the
     four address space invalidations) to all nodes at once, then sent a
     reschedule. Each node served every call, between 4,600 and 10,400 of
     them while waiting for the lock and the rest by interrupt, and the tests
     still passed; KVM and the emulator, Debug and ReleaseSafe.
   - On one core in ReleaseSafe only `init_core_state` differs from
     `29b0b15`, besides `userError` line numbers.
   - The full matrix passes with `test-ref-smp` and `test-bootlog-smp`
     (8.2, 8.0, 21.7, 12.6 min).
   - Not tested: threads on other nodes and `ipiStallCoreCallback` (step
     7); GRUB and UEFI (step 8); hardware (step 9). A panic on one node does
     not stop the others, as upstream's `halt`.
   - To check in step 8: `copy_boot_code_aps` writes to 0x1000 before the
     root task is loaded from its module, and GRUB's multiboot2 may put a
     module below 1 MiB (M7). Upstream does not check that they are apart.
7. **The rest.** Affinity (`TCBSetAffinity`) and migration, remote stalls,
   FPU ownership across cores, TLB shootdowns, and the remaining
   `ENABLE_SMP_SUPPORT` sites. *Done (2026-12-18).* Threads run on every
   core.
   - `decodeSetAffinity`, `invokeTCB_SetAffinity`, `remoteQueueUpdate`,
     `remoteTCBStall`, `SCHED_ENQUEUE` and `SCHED_APPEND` in `tcb.zig`;
     `migrateTCB` in `kernel/model/smp.zig`; ready queues, bitmaps and FPU
     owner of the thread's node; `possibleSwitchTo`'s affinity test; the
     stalls in `decodeTCBInvocation` and `finaliseCap`;
     `tlb_bitmap_get` at the 13 shootdown sites;
     `SysDebugGetThreadAffinity`. Of the sites listed under step 4,
     `setIRQState` and `AckIRQ` need nothing on x86 (Arm only).
   - New test section, `user/tests/smp.zig` (SMP configuration only, so in
     `test-ref-smp` and `test-bootlog-smp`): affinity errors, workers on
     each core, IPC, signals and kernel error messages from other cores,
     migrating blocked and running threads (with their FPU state) and the
     root task, suspending, deleting and re-prioritising running threads,
     2,000 suspend/resume rounds of a thread in a system call loop, and
     unmapping at every level a page another core has used. The rules that
     keep its output independent of timing are at the top of the file.
     Written and repeated on the reference first; the final version matches
     in 96 of 96 runs (both kernels, KVM and the emulator, `-smp` 2, 4 and
     8, eight each).
   - **Upstream bug 1, fixed in zeL4: a TLB shootdown race.**
     `unmapPageTable`, `unmapPageDirectory` and `unmapPDPT` flush the
     other cores before they clear the entry. A thread running on another
     core can load the old translation again in between, and nothing flushes
     it afterwards (the last invalidation covers the paging-structure
     caches, not that page), so it keeps access to the frame after the
     unmap. Unmapping the frame then flushes nothing either, as the lookup
     finds no table. With a thread on another core reading the page, the
     reads went on after a page table unmap in 18 of 18 emulator and 1 of 28
     KVM runs of the reference, and in 10 of 10 KVM runs of zeL4 with
     upstream's order; in none of 10 with zeL4's order, the entry cleared
     first. Only the page table case was seen; the other two have the same
     order. `unmapPage` clears first in both.
   - **Upstream bug 2, fixed in zeL4: lost FS and GS bases** (suspected in
     step 5). A thread stalled while its system call waits for the lock
     loses a base it set since its last kernel entry. A thread setting its
     FS base before each system call, suspended and resumed 40,000 times by
     another core, lost it 167 to 512 times a run on the reference in the
     emulator and 6 to 16 times under KVM; zeL4 the same way lost 302 to 437
     and 2 to 6. zeL4 now saves both bases in `ipiStallCoreCallback`: none
     lost in six runs.
   - Neither bug is in the compared output, as the reference fails. The test
     of the upper levels therefore uses a core that waits without reading,
     and the checks with a racing reader and with the FS base were
     temporary; step 8 has them as `test-races-smp`. They have not been
     reported upstream.
   - Plants at `-smp 4`, each failing: no `remoteQueueUpdate`; no stall in
     `decodeTCBInvocation` or `finaliseCap`; no reschedule after a stall;
     shootdown mask 0; no `tlb_bitmap_set`; the FPU owner switched on or
     looked up on the wrong core; no `fpuRelease` in `migrateTCB`; no
     affinity test in `possibleSwitchTo`; the bitmap of the wrong core; no
     `ThreadState_Restart` in the stall.
   - On one core in ReleaseSafe the code differs from `b523603` only in the
     order of the three unmaps and in `userError` line numbers and padding.
   - The full matrix passes (8.2, 8.1, 26.1, 15.2 min).
   - Not tested: threads in different address spaces on different cores
     (`hwASIDInvalidate`, deleting a VSpace in use on another core) and
     interrupts to other cores, both left to sel4test in step 8; GRUB, UEFI
     and hardware with several cores.
   - `flushTable` flushes only if the calling thread's own address space is
     the one changed (without PCID): see step 8, upstream bug 3.
8. **Checks.** Every root task on both SMP kernels with `bootlog-diff`, at
   `-smp` below, at and above the node limit; a new root task using
   `SetAffinity` (one thread prints); sel4test built for the SMP
   configuration, its multicore tests repeated on the reference first; the
   GRUB/UEFI steps; a planted bug for each new check. *Done (2026-12-18).*
   - The root tasks on both SMP kernels: `test-bootlog-smp` (steps 6 and
     7). `SetAffinity` is tested in `user/tests/smp.zig`, not in a root
     task of its own.
   - `test-sel4test-smp`: sel4test built for the SMP reference's exact
     configuration (`sel4test-build.sh ... smp`, in `build-smp` of its
     tree) on both kernels with four cores. 130 tests run, the five
     `MULTICORE` tests and the SMP IPC and FPU tests among them, with
     threads of different address spaces on different cores. First four runs
     each on the reference and on zeL4 under KVM: all passed; since then it
     has also passed under the emulator, in the matrix.
   - `test-bootlog-smp-grub` and `test-sel4test-smp-grub` (in
     `test-grub`): the same through GRUB/UEFI, at `-smp` 4 and 8 and at 4,
     against the patched reference in the SMP configuration
     (`build.sh patched-smp`, `.ref/build-patched-smp`).
   - `test-races-smp`: `user/tests/races.zig`, on zeL4 only, at `-smp` 2, 4
     and 8: the four upstream bugs zeL4 fixes. It counts reads and system
     calls that went wrong, so no result depends on how long anything takes.
     The reference fails it: in one run each, KVM 5 and the emulator 8 of
     its checks, with the page directory and PDPT cases of bug 1 (5 of 100
     rounds each) seen for the first time.
   - **Upstream bug 3, fixed in zeL4: no shootdown from another address
     space.** Without PCID, `flushTable` flushes only if the address space
     changed is the calling thread's. On one core no other can be in the
     TLB, but with SMP another core may be running it: when a thread in
     address space A unmaps a page table of address space B, a thread of B on
     another core keeps its access to the pages. It needs no race: in 50 of
     50 rounds on the reference, KVM and the emulator. zeL4 always flushes
     with SMP. Not reported upstream.
   - **Upstream bug 4, fixed in zeL4: a deleted address space stays in use
     on other cores.** `deleteASID` and `deleteASIDPool` flush the other
     cores but call `setVMRoot` only on the deleting one. A thread running
     on another core runs on in the deleted address space, and its page
     tables can be retyped and reused while that core still walks them. No
     race is needed: 50 of 50 rounds on the reference, KVM and the emulator,
     whether the PML4, its untyped or the ASID pool goes. (What happens once
     the tables are reused was not tried.) zeL4 clears the ASID's entry
     before the flush, and the remote call then runs `setVMRoot` on a core
     that is in the address space. Tested with a thread that only computes
     and with one that makes system calls all the time, so that it is often
     waiting for the lock when the call comes. Not reported upstream.
   - **Upstream bug 5, not in zeL4: the barrier of a remote call can lose a
     core** (found 2026-12-28). In `ipi_wait` the last core sets `count` to
     0 and then changes `globalsense`. Both are plain writes, and the
     compiler has swapped them in `.ref/build-smp/kernel.elf`. A core let
     go in between that takes part in the next call has its count wiped, and
     all four wait for good, with interrupts off. Seen with `devices` at
     `-smp 8` (EPYC, KVM): once in a matrix run and once in 1157 repeated
     boots of the reference, where all four cores stood in `ipi_wait` and
     had drawn 5, 0, 1 and 4 from the count (3 is the one that ends it); in
     none of 578 boots of zeL4, which stores the count and then the sense
     with release order, also in its machine code. It may be behind the
     reference's other hangs on four cores (sel4test); that is not shown.
     Not reported upstream.
   - Upstream fixed the same bug as bug 2 for Arm (`578e1c557`,
     `4a69ef85b`, 2026-10-28, both in our revision; sel4test's `TLS0008`),
     not for x86. All five were found at `c98d70adf`; later upstream code
     was not looked at.
   - zeL4 only: `copy_boot_code_aps` refuses to boot if the boot module
     overlaps the startup code at 0x1000 (step 6's open point), shown with a
     planted module address. GRUB has put modules at 0x78000 at the lowest
     so far.
   - sel4test suspends a helper before it destroys its process, so it does
     not cover deleting an address space in use, which step 7 left to it;
     `races.zig` does.
   - Plants: each fix undone, and for bug 4 each of its three parts, fails
     `test-races-smp`'s task in 6 of 6 runs (KVM and the emulator, `-smp`
     4); the fixed kernel passes 18 of 18 (`-smp` 2, 4 and 8). Shootdown
     mask 0 fails all four new steps.
   - On one core in ReleaseSafe the code differs from `d824c50` only in
     `finaliseCap` (the order in `deleteASID` and `deleteASIDPool`, inlined
     there) and in a `userError` line number in `checkValidIPCBuffer`.
   - The full matrix, now with `test-sel4test`, `test-sel4test-smp` and
     `test-races-smp`, passes (12.6, 10.8, 28.6, 16.4 min). The system call
     cases in `races.zig` came after it; the steps without GRUB, sel4test and
     `test-gen` were rerun with them in the four configurations and pass.
   - Not tested: interrupts delivered to other cores (upstream sends every
     device interrupt to node 0 on x86); the framebuffer console and the USB
     stick with SMP, and hardware: step 9.
9. **Hardware.** The Ryzen 5 3600 (6 cores, 12 threads; 4 nodes at first,
   so its other APICs are "Not recording this APIC"). *Done (2026-12-18):
   every 4-core entry passes on the machine; results below.*
   - The stick (`zig build usb --release=safe`) keeps its ten entries and
     has a submenu "4 cores" with eleven more: `zeL4 4 cores: ` with stub,
     bidump, tests, hello, sel4test and races, and `reference 4 cores: `
     with the same but races (which the reference fails). The files are
     those of the SMP configuration, named `-smp`. The reference is
     `build.sh patched-fb-smp` (`.ref/build-patched-fb-smp`): the console
     patch with four nodes.
   - `test-usb` boots the new entries too, with 12 CPUs and the machine's
     APIC IDs (0 to 5 and 8 to 13: `-smp 12,sockets=2,cores=3,threads=2`),
     and checks each screen against the serial log. Plant: a console that
     draws only what core 0 prints fails exactly zeL4's 4-core tests entry.
   - `test-sel4test-smp-pit-grub` (in `test-grub`): sel4test on four cores
     with the PIT, which it uses on this machine (32-bit HPET): 130 tests
     agree, all passing. Not on every run: see M9 step 1 for how often
     sel4test fails on each kernel, and for a failure of `MULTICORE0005`
     on zeL4 that is not explained.
   - The full matrix passes with these steps (12.7, 11.7, 40.6, 21.5 min).
   - Running it: copy the stick again as in M7 step 6. Firmware as in the
     runs that worked: Secure Boot off, Above 4G Decoding and Resizable BAR
     off. In "4 cores", run each reference entry before zeL4's and
     photograph the last screen; for the first stub runs also the
     `MADT_APIC` and `Starting node` lines, which show which CPUs are used.
   - Expected on both kernels (from the QEMU logs): "ACPI: 4 CPU(s)
     detected"; "Starting node #0" to "#3"; "Booting all finished, dropped
     to user space"; then stub `ZEL4-STUB-OK`, bidump `ZEL4-PREEMPT-OK`,
     tests `ZEL4-TESTS-END failures=0` and `ZEL4-TESTS-OK`, hello
     `ZEL4-HELLO-OK`, sel4test "Test suite passed. 130 tests passed. 53
     tests disabled."; zeL4 alone: races `ZEL4-RACES-END failures=0` and
     `ZEL4-RACES-OK`. zeL4 adds `ZEL4-USER-TICKS-OK` after a halt.
   - What QEMU cannot show, to watch for:
     - Output that stops at "Starting node #1": the core did not start. Both
       kernels send INIT and then one startup IPI at once, without a delay
       or a second one, and wait for ever. On both kernels it is this; on
       zeL4 alone, a bug.
     - 0x1000, where the startup code is copied, may be in use by the
       firmware, or hold GRUB's module ("AP boot code at 0x1000 would
       overwrite the boot module": zeL4 only). Upstream's check cannot see
       the first: with Multiboot 2 it takes a size in bytes for KiB.
     - Which CPUs the first four MADT entries are. M7's photo ends with the
       odd APIC IDs, so probably the first threads of four cores.
     - The console draws slowly with the kernel lock held, so sel4test's
       timing-dependent tests may fail, on both kernels.
   - In the same session, after these: M7's open runs (`fb_console_remap`,
     then both firmware settings on; repeats for IRQ 7).
   - Not on the stick: the IPC benchmark.
   - Results (2026-12-18, photos, not kept in the repo; Above 4G Decoding
     and Resizable BAR were to be off):
     - Four CPUs start on both kernels, APIC IDs 0, 2, 4 and 8: by their
       numbering four separate cores. The one INIT and startup IPI and the
       startup code at 0x1000 work on this firmware.
     - zeL4: stub `ZEL4-STUB-OK`; bidump `ZEL4-PREEMPT-OK`; tests pass
       (the photo cuts the `ZEL4-TESTS-OK` line: only the bottom of its end
       shows, where that line's end belongs, and with failures the line
       there would be `ZEL4-TESTS-END failures=N`); hello `ZEL4-HELLO-OK`;
       sel4test "Test suite passed. 130 tests passed. 53 tests disabled.";
       races `ZEL4-RACES-END failures=0`, `ZEL4-RACES-OK`. Kernel stack
       high water 1008 to 1248 bytes.
     - Reference: bidump, tests (`failures=0`), hello and sel4test (130
       passed) pass. The photo of its stub is of the one-core entry ("only
       support 1"), which passes; its 4-core start shows in hello's.
     - The visible lines agree between the kernels apart from what
       `bootlog-diff` masks, the thread addresses in sel4test and zeL4's
       extra lines.
     - IRQ 7: "Received unhandled reserved IRQ: 7" is in neither kernel's
       4-core hello, whose screens show the whole run from before the
       kernel's start of user space. M7's question stays open.
     - The races entry was run once. The reference's failures of it were
       seen only in QEMU: it has no races entry.

**M9. IOMMU.** AMD-Vi (new code) first, since both test machines are AMD;
then port Intel VT-d. QEMU emulates both (`amd-iommu`, `intel-iommu`).
*Check: a userspace driver's DMA outside its IOSpace is blocked and reported,
on each IOMMU.*

*Status: done (2026-12-18 to 2026-12-20), steps 0 to 6; VT-d only under QEMU,
without an Intel machine.* Upstream
supports VT-d only: `src/plat/pc99/machine/intel-vtd.c` (552 lines: root
and context tables, reserved regions, enabling, fault reports),
`src/arch/x86/object/iospace.c` (519: the IOSpace and I/O page table caps,
`X86PageMapIO`), the DMAR scan in `acpi.c`, and small `CONFIG_IOMMU`
branches in `boot.c`, `boot_sys.c`, `vspace.c`, `objecttype.c`,
`interrupt.c`, `statedata.c` and `capdl.c`.

Order (agreed 2026-12-19): VT-d before AMD-Vi, the reverse of the
paragraph above. Nothing exists to compare AMD-Vi with, while VT-d has the
reference kernel and sel4test's IOPT tests, and its caps and invocations
are the interface AMD-Vi goes behind. Porting it first means that AMD-Vi
starts with that interface already checked.

Steps:
0. **IOMMU reference configuration.** *Done (2026-12-18).*
   `tools/ref/build.sh iommu` builds the unpatched source with
   `KernelIOMMU=ON` into `.ref/build-iommu`, generator oracles in
   `.ref/oracle-iommu`. Its config differs from the default one only in
   `IOMMU` and `MAX_RMRR_ENTRIES` (32, from 1).
   - With QEMU's `intel-iommu` it finds one IOMMU, uses 3 page table
     levels (4 supported), makes 256 context tables (one per PCI bus, each
     with a line of output) and enables translation. With `amd-iommu` or
     none it reports 0 IOMMUs and boots on.
   - `bidump`, `tests` and `hello` on EPYC and Skylake-Server, KVM
     and TCG, with and without `intel-iommu`, three runs each: the
     repeats are identical up to the last line, which is cut where
     `qemu-check` stops QEMU. `numIOPTLevels` is 3 with it, 0 without.
1. **The configuration in the build.** *Done (2026-12-18).*
   - `zconfig.iommu` (one core, `CONFIG_IOMMU`) goes through
     `configure()` like `smp`: generated code, libsel4 and root tasks
     named `*-roottask-iommu`. The generator checks and `check-style`
     cover it. No zeL4 kernel is built for it yet.
   - The option adds object type 12 (the I/O page table, so
     `seL4_ObjectTypeCount` is 13), three invocations, which shift later
     labels, two cap types and `seL4_X86_IOSpace_CapData`. libsel4
     takes these from the configuration, and so does `user/tests`, whose
     "retype bad type" used 12.
   - `zig build test-ref-iommu`: each root task on the IOMMU reference, on
     the four CPU models, with and without `intel-iommu`.
   - Planted, each failing only the IOMMU configuration's checks:
     `max_rmrr_entries = 16` (`config-check`), an object count of 12
     (`libsel4`), `X86IOPageTableUnmap` under another condition
     (`idlgen`, `stubs`), `io_space_cap`'s tag (`bfgen`), and
     12 as the tests' bad type (`tests` on the reference).
   - Found by running the matrix, both older than this step:
     - `user/tests` let the timer decide an order in three places. One
       showed: two workers left runnable at once (ipc.zig) swapped their
       reports, with zeL4's 1920x1080 console in Debug on the emulator,
       failing `test-fbcon-grub` and `test-fbcon-ref-grub` (which share
       that log). To find the others, worker 0 and then worker 1 was made
       slow before and after every command, on the reference, and the logs
       compared with a normal run: two queued senders could swap (ipc.zig),
       and "after yield" needed worker 0 to finish within one timeslice
       (threads.zig). With all three fixed no order changes, and a yield
       that does nothing is still seen. Only workers 0 and 1 were slowed,
       so `smp.zig`'s threads and the other workers are not covered.
     - `test-sel4test-smp-pit-grub` fails now and then, because sel4test
       does on either kernel: one run had zeL4 failing `MULTICORE0005`.
       Its QEMU command repeated 80 times per kernel under KVM (half of
       them two at a time, half six at a time, ReleaseSafe zeL4): the
       reference passes 74 (`MULTICORE0003` fails 3 times, `SCHED0000`
       once, and 2 runs hang in `IPC1002` and `IPC1003`), zeL4 78
       (`MULTICORE0003` twice). `MULTICORE0003` gives another core
       0.2 ms to fault. `MULTICORE0005`, which gives a moved thread 10 ms
       to run on core 1, did not fail again on either kernel, so that
       failure is not explained.
   - The full matrix, with `test-ref-iommu` added, passes but for those two
     failures (13, 13, 27, 48 min). After the fixes to `ipc.zig` and
     `threads.zig`, every step that boots the `tests` root task passes in
     all four configurations (13, 11, 24, 36 min), and `test-grub`'s
     sel4test steps with them. Not rerun, as they use neither file:
     `test-sel4test`, `test-sel4test-smp` and `test-races-smp`, which
     passed in the full matrix.
2. **VT-d boot.** *Done (2026-12-19).*
   - The DMAR scan (`acpi.zig`), the IOMMUs' register windows in the
     kernel's device page table, `plat/pc99/intel-vtd.zig`, `pci.zig`,
     the IOSpace cap in the bootinfo, and the zeL4 kernel of this
     configuration (`zig build kernel-iommu`, `zel4-kernel-iommu`).
   - The short `CONFIG_IOMMU` branches for the new caps and object type
     (`structures.zig`, both `objecttype.zig`, `vspace.zig`) were planned
     for step 3 and are ported here, since this kernel already hands out an
     IOSpace cap and accepts type 12. What they call is in
     `arch/x86/object/iospace.zig`, where everything but the boot part and
     `decodeX86IOSpaceInvocation` panics with a message naming step 3: a
     root task that maps an I/O page table or a page for I/O, or deletes the
     last copy of such a cap, stops this kernel.
   - `zig build test-bootlog-iommu` compares zeL4 with the reference, boot
     to halt: each root task without an IOMMU and with `intel-iommu`, and
     `bidump` on the three other CPU models, with `disable_iommu`,
     `amd-iommu` (since step 5 only with `disable_iommu`), 39-bit
     addresses, and extra DMAR tables. With
     `caching-mode=on`, which the kernel refuses, the logs are compared up
     to the reason.
   - Reserved regions (RMRRs) are tested after all. QEMU's table has none,
     but `-acpitable` adds a second DMAR table, which both kernels read:
     `tools/dmar` writes ones with a region, a region shared by three
     devices, too many regions, and each kind of entry the kernel refuses
     or ignores.
   - Tables and registers, compared once by hand: both kernels put the VT-d
     tables at the same addresses, and in QEMU the memory from the root
     table on (300 pages) and the IOMMU's first 128 bytes of registers are
     identical, with no region, one, and the shared one. The logs alone do
     not show what is in the tables.
   - Planted, each caught by the cases meant for it: the right page table
     count instead of upstream's (below), the register window not reserved,
     a wrong `numIOPTLevels`, a null IOSpace cap (`tests`),
     `disable_iommu` ignored, one region too few, caching mode accepted, a
     device behind a bridge accepted, and a region's last device skipped.
   - Upstream bug, kept: `vtd_get_n_paging` passes `get_n_paging` the
     number of address bits a table level leaves over, not the number it
     covers. With three levels it reserves about 1 KiB of page tables per
     byte of reserved region: 4102 unused tables (16 MiB) for a 16 KiB
     region, which the kernel reports as "internal book keeping error", and
     a 4 MiB region stops the boot with 512 MiB of memory. zeL4 does the
     same, so that the logs can be compared. It would matter on an Intel
     machine whose firmware reserves memory for its graphics.
   - Differences from upstream: `MAX_NUM_DRHU` is the number of register
     windows that fit the device page table, not 262142 (6 MiB of kernel
     image); a region that reaches the last page below 4 GiB ends, where
     upstream's 32-bit address wraps and loops; a DMAR entry of length 0
     ends the scan, where upstream loops.
   - The full matrix, with `test-bootlog-iommu` added, passes (13, 15, 26,
     46 min; 919 steps each).
   - Not tested: a fault report (nothing does DMA until step 4), more than
     one IOMMU, two page table levels or more than three, and booting this
     configuration through GRUB.
3. **IOSpace and I/O page table caps.** *Done (2026-12-19).*
   - `arch/x86/object/iospace.zig` is complete: mapping and unmapping I/O
     page tables and pages, and what deleting those caps and IOSpace caps
     does. Nothing in this configuration panics as "not ported" any more.
   - `user/tests/iommu.zig`, a new section of `tests`: the errors, minting
     IOSpace caps, rights, a frame mapped for a device or the CPU but not
     both, and tables, pages and IOSpace caps unmapped and deleted out of
     order. `test-bootlog-iommu` runs it without an IOMMU, with
     `intel-iommu`, with 39-bit addresses, and with two of the DMAR tables
     that have reserved regions.
   - `zig build test-sel4test-iommu`: sel4test built for this
     configuration (`sel4test-build.sh`, `iommu`), its six IOPT tests
     included, which `sel4test-diff --require` makes sure of. All 133
     tests agree. Two fail on both kernels, and neither is the kernel's
     doing: FRAMEEXPORTS0001, because `intel-iommu` needs the `q35` machine
     (see M6), and IOPT0008, which unmaps the fourth of its page tables
     where there are three.
   - Tables, compared once by hand: `tests` ends with mappings left in
     place, and in QEMU every entry reachable from the root table is the
     same on both kernels, with and without reserved regions. The logs
     cannot show these.
   - Planted, 17 bugs. The logs of `tests` catch 13, and `dma` (step 4) two
     more: read and write swapped, and the wrong table width. The wrong
     domain number only shows in the table comparison, which is not a build
     step. The last, clearing a table when it is unmapped, is what zeL4 does
     since step 4.
   - Upstream bug, fixed here: the debug reference kernel stops on a failed
     assertion when an I/O address has bit 47 or above set and is not
     sign-extended, so any holder of an IOSpace cap can halt it. zeL4
     stores the low 48 bits, as upstream's release build does
     (`capIOAddress`). Checked by hand on both kernels; `tests` stays below
     2^47.
   - Upstream behaviour, kept in this step and changed in step 4, which
     shows that a device gets through: an unmapped I/O page table keeps its
     entries, unlike a CPU page table, which is cleared. So a page unmapped,
     or its frame deleted, while its table is out is still in the table when
     that is mapped again, and by the code a device could then reach memory
     that has since become something else, kernel objects included.
   - Upstream behaviour, kept: one I/O page table more than there are levels
     is accepted and goes where a page would, readable and writable by the
     device. With the point above, a device could write that table's
     entries before it is mapped as a table; step 4 ends that too.
   - Upstream behaviour, kept: with three levels, address bits above 38 are
     ignored, so 2^39 is the same place as 0.
   - The full matrix, with `test-sel4test-iommu` added, passes (16, 14, 29,
     50 min; 935 steps each).
   - Not tested: anything a device sees (step 4), and four levels, which
     the kernels use only if the IOMMU does not support three.
4. **DMA test.** *Done (2026-12-19).*
   - `user/tests/dma.zig`, a root task of its own (`dma-roottask-iommu`,
     marker `ZEL4-DMA-OK`): finds two of QEMU's `edu` devices through PCI
     configuration space, maps their registers, and has them read and write
     memory. DMA to a mapped page arrives. Blocked: DMA before the device
     has tables, to an unmapped address, to a page's physical address,
     against the page's rights, past a page's end, after the page is
     unmapped or its cap deleted, after its untyped is revoked, after its
     table is unmapped or deleted, after the IOSpace cap is deleted, and to
     the other device's page. `test-bootlog-iommu` compares it with
     `intel-iommu`, with 48-bit and 39-bit addresses; `test-ref-iommu` runs
     it on the reference on the four CPU models.
   - What `edu` does when refused, on the reference: the transfer ends as
     usual, a write changes nothing, and a read gives the device zeros.
     `iommu-testdev` would not do: only its writes go through the IOMMU.
   - The kernel's report comes out before the root task sees the transfer
     end. On the reference, the task's output is the same in 44 runs (four
     CPU models; 8 each under KVM, 3 each on the emulator), up to six at a
     time.
   - One refusal is not reported: the write-only page's read, just after a
     write there. QEMU raises no fault for it (with the task as
     first written, its trace has 33 fault records in a run, and the
     reference prints 33 reports). With the read
     first it is reported, so QEMU's cached translation is the likely
     reason. The kernel drops none.
   - Upstream hole, closed here: on the reference a device reaches memory
     through I/O page table entries that no cap accounts for, because an
     unmapped table keeps its entries.
     - A page unmapped, or its untyped revoked and the memory made into
       something else, while its table is out is reached again once the
       table is mapped again.
     - An I/O page table mapped as a page is written by the device, and its
       entries count once it is mapped as a table. By the code they can hold
       any physical address.
     zeL4 clears a table when it is unmapped, after the IOTLB invalidation,
     as both kernels do with CPU page tables; also when the table was out of
     reach already, its IOSpace cap or a table above it having gone first.
     Deleting the cap does not clear the table, as with CPU page tables: the
     memory is cleared before it is used again.
   - `zig build test-clear-iommu` (`user/tests/dma_clear.zig`, zeL4 only, as
     `test-races-smp`) checks this with 48-bit and 39-bit addresses; the
     reference fails each of its cases. `tests` and `dma` no longer look at
     what a table mapped again holds. sel4test's IOPT0011 asks for the page
     to be kept, so it passes on the reference and fails on zeL4:
     `sel4test-diff --differs` makes sure of both.
     Planted: no clearing, half the table cleared, and not clearing a table
     out of reach; all caught. Clearing before the invalidation would leave
     a race with the device, which no test shows.
   - The full matrix with these two changes, and `test-clear-iommu` added,
     passes (18, 15, 23, 41 min; 952 steps each).
   - Planted, against the boot log comparison. Caught: no IOTLB
     invalidation after unmapping a page, or a table; no invalidation after
     deleting the IOSpace cap, or of the context cache only; the report's
     direction, address or reason wrong; the report left out; and from step
     3, read and write swapped and the table width, which `tests` misses.
     Not caught: step 3's wrong domain number, since the kernel always
     invalidates everything. The fault record not cleared makes the kernel
     repeat one report without end (22071 times in 12 s), which hung the check instead of failing it:
     `qemu-check` looked at its deadline only when no output was waiting.
     Fixed; `zig build test` runs it on output without end.
   - The full matrix, with `dma` in `test-bootlog-iommu` and
     `test-ref-iommu`, passes (17, 16, 27, 42 min; 946 steps each).
   - Not tested: several faults in one report, the fault overflow bit, a
     device behind a bridge, and the devices without an IOMMU (the task
     stops, as they would reach all of memory).
5. **AMD-Vi.** *Done (2026-12-20), in QEMU.*
   - `kernel/plat/pc99/amd-vi.zig`, new code written from AMD's
     specification (48882), and `acpi_ivrs_scan` in `acpi.zig`. The IVRS is
     looked at when the DMAR scan finds no IOMMU. The caps are the same:
     what depends on the kind of IOMMU in `iospace.zig` sits in a few
     functions there, and the VT-d code still reads against the C.
   - Device table: 2 MiB, an entry for each of the 65536 requester IDs, from
     the boot's page table allocator, which hands out consecutive pages. An
     entry that is not valid lets DMA through, so every entry is valid from
     the start and grants nothing.
   - Three table levels (39-bit addresses), as VT-d when it has the choice.
   - Domain IDs: the IOTLB is tagged with them, and two devices with
     different tables must not share one. The kernel uses the device's own
     ID, not the number in the IOSpace cap, which user space picks.
   - Faults: the IOMMU writes them to a log and sends an interrupt, which is
     set up through the MSI capability of its PCI function, at boot only. A
     root task with the I/O port cap can turn that interrupt off; the
     blocking does not depend on it.
   - Reserved regions (IVMD blocks, the counterpart of RMRRs) are mapped for
     single devices below 4 GiB. Blocks for all devices or for a range,
     exclusion ranges, other PCI segments and registers above 4 GiB are
     refused: the kernel then runs without an IOMMU, with a line of output,
     as upstream does for what it does not support in a DMAR.
   - QEMU needs `dma-remap=on`; without it every device gets through. Its
     events always have address 0 (`amdvi_setevent_bits` shifts by 64, seen
     in the source of 11.1.3) and no write flag, so on QEMU every report says
     "read" and address 0. It reports an 8-byte transfer twice.
   - `zig build test-amd-iommu`: the reference has no AMD-Vi, so zeL4 with
     `amd-iommu` is compared with zeL4 with `intel-iommu`
     (`bootlog-diff --iommus`), from the end of the boot to the halt:
     `hello`, `tests`, `dma` and `dma_clear`, `tests` and `dma` on the four
     CPU models, and `tests` with the same reserved regions in both kinds
     of table (`tools/ivrs`). The kernel's error lines are compared, and
     the place and device of fault reports, but not their number or text:
     with the trace on, QEMU raised 54 faults in a run of `dma` and the
     kernel printed 54 reports. Also: the registers are not in the
     untypeds, and 13 tables with blocks the kernel refuses or skips.
     `test-sel4test-iommu` also runs sel4test with `amd-iommu`, against the
     reference with `intel-iommu`.
   - Planted, 15 bugs. Caught, 13: entries not valid, or without a
     level count; no invalidation of device entries at boot; no IOTLB
     invalidation, or with the wrong domain, in the command or in the entry;
     read and write swapped; the wrong next level; no interrupt; the log's
     head not moved; the wrong device reported; no reserved regions; the
     registers left to user space (after the check was made stricter). Not
     caught: no invalidation when a device entry changes, since QEMU reads
     the entry each time, and the log's interrupt bit not cleared, which
     QEMU does not need.
   - Not covered by a build step: the event log's overflow. Checked by hand
     with an eight-entry log that was not read until it was full: one line
     of output, then 46 more reports, and `dma` passes.
   - The full matrix, with `test-amd-iommu` added, passes (20, 19, 26, 45 min;
     1028 steps each).
   - Not tested: more than one IOMMU, the firmware's flags for the control
     register, performance counter registers, aliases (devices behind a
     PCI bridge, whose DMA comes from the bridge's ID), and an IOMMU that
     firmware left on. Hardware may move the event log's tail before the
     event is in memory; the kernel did not wait for it until step 6.
6. **Hardware.** The Ryzen 5 3600: enabling AMD-Vi, mapping and unmapping,
   and blocking a real device's DMA. VT-d stays checked in QEMU only,
   without an Intel machine. *Done (2026-12-20): every IOMMU
   entry passes on the machine; results below.*
   - The device is HD Audio, which PCs commonly have on the board and on the
     graphics card, and which QEMU has too (`intel-hda`).
     `user/tests/hda.zig`, written from Intel's specification, finds up to
     four controllers on any PCI bus and has each read a command for its
     codec from memory and write the answer back: with no tables, with both
     pages mapped, at their physical addresses, with the answer's page
     unmapped, read-only and its cap deleted, and with the command's page
     unmapped and read-only. No sound is made. A controller without a codec,
     or whose registers are in no untyped, is skipped with a line of output;
     `ZEL4-HDA-OK` needs at least one that was tested. A controller or codec
     that does not come back from a reset is a failure, not "blocked"
     (checked by making the reset fail). A line for each controller comes
     again at the end, since the first ones may have left the screen.
   - It passes on the reference and on zeL4 with `intel-iommu`, with the
     same output, and on zeL4 with `amd-iommu`. It is in `test-ref-iommu`,
     `test-bootlog-iommu` and `test-amd-iommu`. By hand: four controllers,
     one without a codec and one behind a PCIe root port. There QEMU's
     `amd-iommu` reports faults without the bus number (`amd_iommu.c` passes
     `devfn` alone, 11.1.3), so that run is not a build step.
   - Planted, 6 of step 5's bugs, with `amd-iommu`: entries not valid, no
     IOTLB invalidation, the wrong domain in the entry, and read and write
     swapped fail the task; no interrupt and the wrong device reported show
     only in the comparison of the output. On the machine, then, the fault
     lines have to be read: the marker alone does not cover them.
   - The kernel now waits, up to a limit, for an event that is not yet in
     memory, and clears each event it has handled. QEMU never needs the wait.
     At boot it prints the IOMMU's feature register.
     The event log's overflow was checked by hand again: one line of output,
     then 46 more reports, and `dma` passes.
   - `test-amd-iommu` has two tables that announce performance counters, in
     a block of type 10h and of type 11h: the registers then take 512 KiB,
     and none of it is in the untypeds. Planted: ignoring the counters in
     either type fails its table.
   - The stick has five entries, `zeL4 IOMMU: ` with stub, bidump, tests,
     hello and hda. There are none for the reference, which has no AMD-Vi.
     `test-usb` boots them with `amd-iommu`. The entries of M7 and M8 are
     left out since 2026-12-20; `-Dusb-all` puts them after these, for
     `usb` and `test-usb`. Since the IPC benchmark's release kernels (later
     on 2026-12-20) these five are `-Dusb-all` entries too. Without it nothing checks the console's screen
     with several cores. Both menus pass `test-usb` (Debug, KVM).
   - A real table (2026-12-20, 208 bytes, from a machine with AMD's
     Starship/Matisse IOMMU): one IOMMU at 0xfd500000, in a block of type
     10h and one of type 11h, with performance counters and no reserved
     regions. The kernel's scan takes it as it is. With the address changed
     to QEMU's, hda, bidump, tests and dma pass with `amd-iommu`.
   - Running it: copy the stick again as in M7 step 6, with the firmware
     settings used there. If the firmware has an "IOMMU" setting, set it to
     Enabled (Auto may leave the IOMMU out of the ACPI tables). Delete the
     old `EFI` and `boot` from the stick first. Run stub, bidump, tests,
     hello, then hda, and photograph each last screen; for stub also the
     lines with `IOMMU` and `ACPI`.
   - Expected: "ACPI: 1 AMD IOMMUs detected", "IOMMU 0x0: features 0x...",
     "IOMMU 0x0: enabling... enabled", then each task's marker as on one
     core. For hda, each controller: "both pages mapped" and "command page
     read-only" arrived, the rest blocked, with a line "IOMMU: DMA ... page
     fault from ..." before each "blocked" that names the controller's bus,
     device and function and, unlike QEMU, the address and "write" where it
     was one; at the end a line for each controller, `ZEL4-HDA-END` with
     `failures=0` and `ZEL4-HDA-OK`. With two controllers the first one's
     lines leave the screen: a video shows them all. Fault lines from other
     devices, such as a USB controller the firmware left running, are not
     failures.
   - If the kernel says it runs without an IOMMU, the firmware's table has
     something it refuses. The table itself, from Linux on the machine:
     `sudo xxd /sys/firmware/acpi/tables/IVRS`.
   - The full matrix passes (20, 19, 30, 47 min; 1061 steps each).
   - Results (2026-12-20, four photos and a video, not kept in the repo):
     - Boot: "IOMMU 0x0: features 0x58f77ef22294a5a", 3 page-table levels,
       "enabling... enabled". The features and the I/O APIC ids (13 and 14)
       are those of the real table above. The lines of the IVRS scan had
       left the screen.
     - stub, bidump, tests and hello end with their markers
       (`ZEL4-STUB-OK`, `ZEL4-PREEMPT-OK`, `ZEL4-TESTS-END failures=0`,
       `ZEL4-HELLO-OK`). Kernel stack high water: 1184, 1184, 1200 and 1184
       bytes.
     - hda: two controllers, the graphics card's at 8:0.1 (codec 1002aa01)
       and the board's at a:0.4 (codec 10ec0897). On both, "both pages
       mapped" and "command page read-only" arrived and the other six were
       blocked: `ZEL4-HDA-END tested=2 failures=0`, `ZEL4-HDA-OK`.
     - Each "blocked" has its fault lines, from the right device and at the
       right address (the pages' physical addresses, 0x8000000 for the
       command, 0x8200000 or 0x8200008 for the reply), "write" for writes.
       The flags fit: 0x50 and 0x70 (no permission) without tables and for
       the write to a read-only page, 0x0 and 0x20 (not present) for
       unmapped pages. None came from another device, and none is garbled.
     - Unlike in QEMU, a controller whose command is blocked or missing
       still writes a reply, so "no tables" shows a read and a write. The
       graphics card also reads the reply page.
   - Not tested: more than one IOMMU, reserved regions and aliases on
     hardware, the event log's overflow on hardware, and an IOMMU that
     firmware left on. Nothing shows whether the kernel ever had to wait for
     an event.

Not planned: the IOMMU together with SMP, which would be a fourth
configuration; interrupt remapping, which upstream does not have either.

**M10. Userspace foundations** (started 2026-12-20). The first three layers
of "Userspace, drivers and the GPU" below, each a step with its own commit:

1. **A typed libsel4.** Typed capabilities (one `enum(seL4_CPtr)` per object
   type), a Zig error set instead of `seL4_Error`, invocations as methods
   (`untyped.retype(...)`, `tcb.setPriority(...)`), the raw stubs underneath,
   unchanged. Decided: the per-invocation wrappers are generated by
   `tools/idlgen` from the same XML as the raw stubs (a new `--typed`
   output), since there are 52 of them and their parameters must follow
   the stubs exactly; the core is hand-written (`libsel4/caps.zig`: the
   error set, the cap types the XML has no methods for, such as endpoints
   and notifications, and the IPC calls, with `Recv`/`ReplyRecv` in one
   place so an MCS mode can replace them). Checks: on the host, each typed
   method against its raw stub through the recording mock of
   `test-stubs` (same message, caps and result; errors mapped one to one),
   and both sets covering each other; a root task using only the typed
   layer, on both kernels.
2. **Allocators.** CSpace slots and untyped memory (objects of any type and
   size from a list of untypeds), frames mapped into the root task's
   address space with the paging structures made on demand, and a
   `std.mem.Allocator` on top. Single-threaded: one thread allocates;
   others go through it (said again in the code). Pure bookkeeping gets
   host unit tests; a root task exercises it on both kernels, seeded from
   the untyped found by physical address, printing nothing that depends on
   slots, addresses or untyped counts.
3. **Processes.** A child with its own CSpace and VSpace, loaded from an
   ELF image embedded in the parent (boot modules are not relied on: the
   kernel loads only the first), started with a fault endpoint, talking to
   its parent over an endpoint. ELF parsing has host tests.

Comparison with the reference shows the kernels agree; it cannot show a
library is right, since a library bug prints the same on both. So each
layer needs its own expectations (failure counting and a marker) and host
tests, and its planted bug goes in the library.

Numeric conversions (2026-12-21): `libsel4/cast.zig`, from the user's
`as.zig`, is `sel4.cast`: `cast(u32, x)` instead of
`@as(u32, @intCast(x))`, to any integer or float type, from any integer
or float. Out-of-range values panic in the safe modes, as the builtins do.
Its tests run in `zig build test`. It is for user code; the kernel does
not import libsel4. Every `@intCast` in libsel4 and `user/` uses it.

Not in M10: ACPI and PCIe (M11), MSI-X, DMA, drivers (later milestones).

*Status: steps 1 and 2 done (2026-12-20), step 3 done (2026-12-21).*
- Step 1, the typed libsel4: `sel4.caps`. `tools/idlgen --typed`
  (`tools/idlgen/typed.zig`) writes `sel4_caps.zig`: for each capability
  kind of the stubs (CNode, TCB, Untyped, IRQHandler, X86_Page, X86_PDPT,
  ...) an `enum(seL4_CPtr)` with `from`, `cptr` and `any` and one method
  per invocation (52 for x86_64), named as the XML's with a lower-case
  first letter (`seL4_TCB_SetPriority` is `TCB.setPriority`). A method
  passes its arguments to the stub in order, typed capabilities as words,
  and returns `Error!void`, or `Error!T` for the stubs with one output
  (`X86_Page.getAddress`, `X86_IOPort.in8`, `TCB.setFlags`).
  `libsel4/caps.zig` is the hand-written core the generated file
  re-exports: the error set (seL4_Error's codes by name, and
  `UnknownError` for codes the kernel does not send), `CPtr`, `Endpoint`
  (send, nbSend, call, recv, nbRecv, replyRecv), `Notification` (signal,
  wait, poll), reply, yield, message tags and message register and cap
  accessors. The receives sit together for an MCS mode.
  - Generic `seL4_CPtr` parameters (a page's vspace, an IRQ handler's
    notification, a TCB's buffer frame) take `CPtr`, which every kind
    gives with `.any()`; the XML does not say which kind they are.
  - Checks: `test-stubs` now also runs `tools/idlgen/typed_test.zig` in
    each configuration: each method against its stub through the
    recording mock, 200 random argument sets and replies each (half
    successes, the rest every code and some the kernel never sends): same
    invoked cap, tag, registers, IPC buffer words and caps, outputs, and
    the stub's result as the error of the same name or the output value.
    Stubs and methods correspond one to one, and every public declaration
    of the core is re-exported. Planted: a wrong error for
    seL4_RangeError fails the test and the root task; two arguments of the
    same type swapped by the generator fail the first trial (swapped
    arguments of different types do not compile). `zig build` compiles
    every method for the user target (the libsel4 codegen object).
  - `user/caps`: a root task on `sel4.caps` alone (and rt for its
    thread). It retypes objects, copies, deletes and mints caps, maps a
    frame at 0x500000000000 through a PDPT, page directory and page table
    it makes (each missing level first fails with `FailedLookup`), writes
    and reads it, checks its address is in the untyped, unmaps it, starts
    a thread and sets its priority, calls it through a badged endpoint and
    waits for its signal, and checks `DeleteFirst`, `InvalidArgument`,
    `FailedLookup` and `RangeError` where they belong. Fixed slots from
    0x1000, since the kernel's error messages print slot numbers. Marker
    `ZEL4-CAPS-OK`, in all three configurations and every step that runs
    the root tasks (it is the fifth entry of `checks` in build.zig).
  - Not changed: the raw stubs, `user/tests` (they keep the raw path), and
    rt, which still starts threads with the stubs.
- Step 2, the allocators: `user/mem` (module `mem`, on `sel4.caps`).
  Single-threaded, as the file says.
  - `Slots`: a bitmap over a range of slots of a CNode, in memory the
    caller gives. `Untyped` (place.zig): the kernel's watermark for an
    untyped mirrored, so the allocator knows before the call whether an
    object fits (rounded up to its size, never reusing memory below the
    watermark). `Objects`: objects of any type from a list of untypeds
    into free slots, the first untyped with room. `VSpace`: maps a
    frame, making the PDPT, page directory or page table the kernel
    reports missing (the lookup level in the message register), and
    deleting one it could not map. `Heap` (pages.zig): a
    `std.mem.Allocator` of whole pages over a window of the address
    space, mapping frames as it grows; growing in place at the window's
    top, freed frames unmapped and kept for reuse, the top lowered past
    freed pages. For small objects, an allocator from std on top of it.
  - Memory is never returned to an untyped (the kernel reuses an
    untyped's memory only after a revoke); freed slots and frames are
    reused.
  - Checks: host tests of slots.zig, place.zig and pages.zig in `zig
    build test` (pages through a recording backend over real memory).
    `user/alloc`: a root task giving `Objects` the RAM untypeds from
    16 MiB up. It makes 20 objects of each kind and checks each slot is
    filled; fills a 16 KiB untyped exactly (an endpoint, then three
    frames) and checks that the allocator then refuses even an endpoint
    without asking, and that the kernel refuses one too; runs out of
    slots; puts a heap window across a 1 GiB boundary and fills 2 MiB of
    it (one PDPT, two page directories, two page tables, 512 frames made,
    contents checked), frees it and allocates again with no new frames;
    grows a list by appends in place; runs an `ArenaAllocator` on the
    heap. Marker `ZEL4-ALLOC-OK`, in all three configurations
    (the sixth entry of `checks`). Planted, in the library: the
    placement ignoring alignment (host test, and the root task's
    endpoint-after-frames check, added for it: the frame count alone did
    not catch it); a slot handed out twice (host test; the kernel's
    `DeleteFirst`, then an assertion); the heap's top not lowered (host
    test and root task); `VSpace` making a page table where a page
    directory is missing (root task; it has no host test).
- Step 3, processes: `user/proc` (module `proc`, on `mem` and `rt`).
  - `elf.zig`: ELF64 x86_64 executables (ET_EXEC), written from the ELF
    specification. Every field is untrusted: checked arithmetic, headers
    read byte by byte (an embedded image is not aligned). PT_LOAD
    segments must be in address order, share no page, avoid page 0, end
    at or below 2^47, hold no more file bytes than memory; the entry must
    be in an executable segment; at most 16 segments. Other headers are
    ignored (PT_TLS lies inside a loaded segment).
  - `proc.zig`: `Process.create` makes a CNode, a PML4 (assigned an
    ASID from the root task's pool) and a TCB from the parent's
    `Objects`; fills the CNode as `rt.process` says (the CNode itself
    with the guard that makes 64-bit cptrs resolve, the TCB, the PML4,
    the parent's endpoint badged twice, as the process's endpoint and its
    fault endpoint, with send and grant-reply); loads each segment page
    by page through a scratch page of the parent's (new frame, zeroed,
    the file bytes copied, unmapped, mapped into the child writable or
    read-only by the segment's flags); maps an IPC buffer past a gap
    after the image; configures the TCB (fault endpoint: the child's
    slot) and sets its priority. `start` writes the registers: the
    entry, the IPC buffer in rdi, the argument in rsi. `mapFrame`
    answers page faults, `stop` suspends, `give` mints a cap into the
    child's free slots. Nothing is given back (as `mem`).
  - `rt`: a process mode (`pub const rt_process = true`,
    `main(arg)`). It starts from the IPC buffer address and argument; when
    main returns it sends `exit_label` with the code and suspends itself.
    A panic ends in ud2, a fault its parent receives (seL4_DebugHalt would
    stop everything). Its stack and TLS are in the image, so the loader
    brings them. Root tasks are unchanged but for `start`'s two words.
  - `user/spawn`: the root task embeds `user/spawn/child.zig`'s image
    (stripped, built per configuration). It first checks that the loader
    refuses a non-ELF image and a truncated one, then runs three
    children. Child 1 reports its .data, .bss (more than a page past the
    file's end), TLS and .rodata as the file has them, counts, calls to
    add, writes to an unmapped address (the parent gets a VM fault on the
    fault badge, fsr 0x6, maps a frame and resumes it), reads the value
    back, and exits. Child 2 finds the same image though child 1 changed
    its .data (own frames), names an address in its code and writes
    there: a fault, fsr 0x7, at that address. Child 3 panics: a user
    exception, number 6. The root task prints only while the child
    waits for its reply, nothing that depends on the build or kernel.
    Marker `ZEL4-SPAWN-OK`, in all configurations (the seventh entry of
    `checks`). Run on the reference first: the same output.
  - Checks: host tests of `elf.zig` in `zig build test` (made-up
    images: each refusal; the child's real image, and cut short).
    Planted, in the library: every segment writable (child 2's write
    succeeds), the fault endpoint without grant-reply (the kernel's
    cap fault, the root task waits for ever), the fault badge equal to
    the process badge, every page copied from the segment's start, the
    guard a bit short (the child's cap lookups fail), and in `elf.zig`
    filesz above memsz, a shared page and an entry outside the text
    accepted (host tests). Not caught: the IPC buffer placed on the
    image's last page; the x86 kernels replace a mapping without
    complaint, and the child does not touch that page.
  - A program on `rt` must refer to it (`comptime { _ = rt; }`): the
    child first lacked that, and in ReleaseSafe was linked without
    `_start`, an empty image (LLD only warns). In Debug the panic
    handler pulled it in. The loader refused the image, and the host
    test of the child's image fails on it too.

**M11. ACPI and PCIe** (started 2026-12-22). A root task finds
the machine's PCI functions and their registers, and hands one device's
registers to a process. This is the first half of layer 4 in "Userspace,
drivers and the GPU" below. It needs no kernel change.

What it starts from, looked at in QEMU (`q35`, 512 MiB, `edu`, a root port
with a `virtio-net-pci` behind it) on both kernels (2026-12-22):

- The bootinfo has the RSDP (`SEL4_BOOTINFO_HEADER_X86_ACPI_RSDP`). The
  tables it leads to are in reserved memory, 0x1ffdf000 to 0x20000000, which
  the root task gets as device untypeds. The RSDT is at 0x1ffe2455: tables
  are not aligned, and may cross pages.
- The MCFG table (60 bytes) names one ECAM window: 0xb0000000, segment 0,
  buses 0 to 255. It too is in a device untyped (1 GiB from 0x80000000), and
  so are all the memory BARs.
- The device untypeds (66 of 96) are the same on both kernels, so physical
  addresses and the PCI listing can be printed and compared. In the IOMMU
  configuration the kernels also keep the IOMMU's registers.
- QEMU's monitor (`info pci`) lists functions, bridges and BARs with their
  sizes: an answer that does not come from our code.
- An untyped has one watermark, so `mem.Objects` cannot make a frame at a
  chosen address. `user/tests/dma.zig` does it by splitting (`deviceFrame`);
  that is a test's helper, with fixed slots.

Steps, each with its own commit:

1. **Device memory** (`user/mem`). Frames, 4 KiB and 2 MiB, at a physical
   address: the device untyped that holds it is split in halves down to the
   frame, and the other halves are kept for later requests. A second request
   for the same frame is an error; the owner copies the cap. Mapping a
   physical range of any alignment, uncached for registers. Which piece to
   split is bookkeeping, with host tests. *Check: a root task maps the RSDT
   and the ECAM window's first page in either order, and gets errors for an
   address in no untyped and for a frame already taken.*
2. **ACPI tables** (`user/acpi`, written from the ACPI specification, not
   from `kernel/plat/pc99/acpi.zig`, which is GPL). The RSDP, then the XSDT
   where there is one, else the RSDT; checksums; a table by signature; MCFG
   and MADT decoded. Every length and address is untrusted, as in `elf.zig`:
   the parser works on bytes, the mapping is the caller's. *Check: host tests
   on made-up tables (each refusal) and on QEMU's; the root task prints each
   table's signature, address and length, the same on both kernels.*
3. **PCIe enumeration** (`user/pci`, from the PCI specifications). Config
   space through ECAM, a bus mapped when it is first looked at; buses found
   through the bridges from bus 0, not by trying all 256; functions, class,
   BARs (32-bit, 64-bit, I/O) with their sizes, capability lists with a limit
   on their length (a device can link them in a circle). The walk is generic
   over how config space is read, so host tests run it on made-up devices.
   *Check: the root task's listing equals QEMU's `info pci`, by a tool
   (`tools/pci-check`); a sample of registers read through ECAM equals the
   same through ports 0xcf8 and 0xcfc; both kernels print the same.*
4. **A device for a process.** A child gets one device's BAR and nothing
   else: no config space, no I/O ports, no untypeds. It drives `edu` by
   polling (identification, the inverted word, a factorial) and exits. *Check:
   its answers; reading the page after the BAR is a fault its parent gets.
   Then a stick entry that lists a real machine's functions, compared by hand
   with Linux's `lspci -vv`.*

Decisions proposed:

- Libraries in the root task, not a PCI server. A server needs a protocol,
  and the first drivers will show what it must carry.
- The firmware's BAR addresses are kept. Moving one needs the host bridge's
  windows, which only AML describes, and there is no AML interpreter. A BAR
  the firmware left at 0 is reported and not used.
- For the same reason (`_PRT` is AML) legacy INTx routing is left out:
  interrupts will be MSI and MSI-X, in the next milestone.
- One root task, `devices`, in `checks` with the others, so that every
  configuration runs it. QEMU's extra devices are given only to its own runs;
  without them step 4 says there is no `edu` and passes, and a run that has
  one requires a second marker.

What to watch for:

- Sizing a BAR writes ones to it, with the function's decoding off meanwhile.
  If that is the display, the kernel's framebuffer console has nowhere to
  write: print nothing until it is restored. Host bridges are not sized.
- ECAM accesses must be single loads and stores of the right width. AMD
  documents that they must go through al, ax or eax: check this in the
  manual for the test machine's family, and use inline assembly if so.
- Two small BARs can share a 4 KiB page. A frame is the smallest thing that
  can be handed over, so step 4 refuses such a BAR.
- Real machines have more device regions, and both kernels drop untypeds past
  230. A BAR or table in no untyped is reported, not a panic.
- The same output on both kernels does not show that the listing is right;
  the comparison with QEMU does. Plant bugs in the libraries: a 64-bit BAR's
  upper half ignored, a function above 0 skipped, a size off by one bit, a
  bridge's bus not followed, a bad checksum accepted.

Not in M11: MSI and MSI-X, DMA memory and the IOMMU from userspace, bus
mastering (cleared for the device step 4 hands over), hotplug, more than one
PCI segment (reported), AML, and drivers.

*Status: done (2026-12-22).*
- Step 1, device memory: `mem.Device`, on `user/mem/device.zig`.
  - `device.zig` keeps a list of pieces of device memory, each an untyped
    or a frame, that together are always all of it. A frame at an address is
    made by splitting the piece that holds it in halves; the other halves
    stay in the list, so requests can come in any order. Generic over the
    retypes, so host tests run it on a simulated kernel.
  - A frame is taken (one owner: `pieces.take`, 4 KiB or 2 MiB) or shared
    (made by `map`). The plan had only the first; but ACPI tables share
    pages, so `map` maps a shared frame again through a copy of its cap. Its
    attributes must be the same each time (x86 leaves mappings of one page
    with different cacheability undefined), else `error.OtherAttributes`.
  - `map` takes any address and length, checks the whole range before it
    makes anything, and uses 2 MiB frames where the range covers them.
    Virtual addresses come from a window the caller gives, 2 MiB blocks per
    range. Nothing is unmapped, and the caps of split untypeds stay in their
    slots.
  - `user/devices`, the root task of this milestone, in `checks` and every
    configuration, marker `ZEL4-DEVICES-OK`: the RSDT mapped by page and as
    a whole (signature, checksum), ECAM found through MCFG, two buses mapped
    with one 2 MiB frame and their 64 device IDs equal to those read through
    ports 0xcf8 and 0xcfc, a second mapping of one page, frames taken from
    high to low and back with the kernel's `GetAddress` agreeing, each
    refusal, a refused range that changes nothing, and slots running out in
    the middle of a split. Run on the reference first: the same output.
  - Planted, 15 bugs in the library, all caught by the host tests or the root
    task: the wrong half kept, its address wrong, a large frame for a range
    one byte short, attributes not compared, a shared frame taken, the list's
    room not checked, only the range's first piece checked, no cap copy, a
    large frame mapped at the page asked for, the offset in the page lost,
    the window not advanced or its size not checked, the range not checked
    first (needed a check of its own), a slot leaked, and a large frame
    retyped as a page.
  - Not tested: that the uncached attribute reaches the page table (QEMU's
    devices do not show it), and the kernel refusing the second of a split's
    two retypes, which should not happen.
  - **Fixed 2026-12-23: device memory from 512 GiB up.** Both kernels give what
    is above their window as untypeds that are multiples of their size by the
    kernel's address, not by the physical one: the first starts at 512 GiB, is
    64 TiB large, and has 0 for the kernel's address. Splitting it made zeL4's
    kernel panic, because `createNewObjects` took the address as a pointer that
    can't be null (upstream's C has no such check). And `device.zig` found the
    half to keep from the address itself, not from where in the piece it is, so
    the frame was at another address. M13 step 4 found both: with UEFI, QEMU's
    `virtio-net-pci` has registers at 769 GiB. `user/devices` now takes two
    frames up there, which panicked the kernel before, and a host test has such
    an untyped.
- Step 2, ACPI tables: `user/acpi/acpi.zig`, from the specifications.
  - The RSDP (its XSDT where it gives one, else the RSDT), a table's header,
    length and checksum, tables by index and by signature, MCFG, and MADT's
    entries (local APIC, x2APIC, I/O APIC, ISA overrides, the local APIC
    address; other types are passed over). It works on bytes; memory comes
    through the caller's mapper, here `mem.Device`, write-back since tables
    are not registers.
  - A header is mapped and checked before the table's full length is; a
    length above 16 MiB is refused. A table with a broken header does not
    hide the others from a search. An MCFG entry must have its base on a
    1 MiB boundary, below 2^52.
  - `user/devices` lists the tables, the interrupt controllers and the
    ECAM window, in place of step 1's own RSDT walk. Its count of processors
    and the I/O APIC agree with the kernel's boot log.
  - Under OVMF there is a real XSDT, of 6 tables; SeaBIOS gives an RSDT.
    `test-grub` runs the first, the other steps the second.
  - Host tests: QEMU's tables as bytes, each refusal, addresses above 4 GiB,
    a broken table beside a good one, and 20,000 rounds of random bytes in
    the tables, most with the checksums made good.
  - Planted, 19 bugs, all caught, one by a hang. A twentieth was not: a
    check of MADT entry lengths that the minimum for each type already
    made. It is deleted.
  - Not tested: a real machine's tables (step 4's stick entry), more than one
    PCI segment (printed, only segment 0 is used), x2APIC entries from
    firmware (made-up ones only).
- Step 3, PCI functions: `user/pci/pci.zig`, from the specifications.
  - Three parts, generic over how registers are read (a `Config`): the walk
    from bus 0 through the bridges, BARs with their sizes, and the two
    capability lists. `Ecam` is the `Config` for registers in memory. It maps
    buses in pairs when first looked at: a pair is one 2 MiB frame, where a
    single bus takes 256 small ones.
  - AMD does require ECAM accesses to be a mov to or from al, ax or eax, on
    uncacheable memory, within an aligned doubleword (Open-Source Register
    Reference for family 17h, 56255, 2.1.4.1). All of them are, on any CPU,
    in inline assembly.
  - A bridge is followed only if its secondary bus is above its own, within
    the parent bridge's range, and new. Behind a root or downstream port only
    device 0 is looked at: a link has one, and some devices answer as all 32.
    A bus that cannot be mapped is an error once, and the walk goes on.
  - Sizing turns the function's decoding off with a 16-bit write (the status
    register beside it clears bits written as 1) and puts everything back
    also when a BAR is refused. Host bridges and interrupt controllers are
    not sized. Expansion ROMs are not listed.
  - `user/devices` lists the functions, then goes through them again by ports
    0xcf8 and 0xcfc: the same functions, and the same 64 bytes of header but
    for the status. Its checks of taken frames moved to the window's last 32
    buses, out of the walk's way.
  - `tools/pci-check` compares the list with QEMU's `info pci`, which
    `qemu-check --monitor` asks for after the root task has ended: IDs, buses,
    and each BAR's type, address and size, and so also that sizing put them
    back and left them enabled. `test-pci` does it on both kernels on the
    plain machine (5 functions) and on one with a device behind a PCI bridge
    and behind a switch's ports (15); `test-pci-grub` the latter under OVMF,
    which puts 64-bit BARs above 4 GiB.
  - `info pci` has no capabilities. Those are checked by host tests on
    registers dumped from QEMU's devices, against what `lspci -F` reads in
    the same bytes.
  - Planted, 38 bugs in the library against the host tests, all caught in the
    end: two only after the tests were extended (a bridge back to a lower
    bus, a pointer's low bits). Six more against `pci-check` and two against
    the comparison with the ports: caught. A line printed while the display
    is being sized is lost from the screen, and `test-fbcon-grub` finds it in
    the one mode tall enough to still show it. The tests found one real bug,
    a panic on a 64-bit BAR that no bit can be set in.
  - Not covered: buses of a second host bridge, as some workstations and
    servers have (only AML tells of them), functions above 7 (ARI), CardBus,
    and devices in use while they are sized.
- Step 4, a device for a process: `user/devices/edu.zig`, the child.
  - `proc.Process.mapDevice` takes the frames of a physical range (one
    owner, so nobody else can map them) and maps them in the child, uncached.
    `Bar.hasOwnPages` says whether a BAR can be handed over by the page, and
    `Bus.setCommand` changes the command register.
  - The child has `edu`'s 1 MiB BAR and its endpoint. It drives the device by
    polling: identification, the inverted word, 10 factorial. Reading past
    the BAR is a fault its parent gets; the parent maps a page there, and the
    child exits.
  - Bus mastering is cleared, and seen to matter: the child has the device
    write to the physical address of a page of its parent's, and the page
    keeps what it held. Left on, it did not. Without an IOMMU this bit is all
    that keeps a process with a device out of the rest of memory, so a
    process that needs DMA is a later milestone's question.
  - `test-pci` and `test-pci-grub` have an `edu` and require ZEL4-EDU-OK; so
    do `test-ref-iommu` and `test-bootlog-iommu`, with `intel-iommu`. The
    other steps have none, and the root task says so.
  - The USB stick's first entry is `devices`, on the SKIM-window kernel, built
    to wait 15 seconds after each 40 lines: the list is longer than a screen.
    To check a real machine, compare the photographs with Linux's
    `lspci -nn`, and for one function `lspci -s <address> -vv`: IDs, buses
    (`secondary`, `subordinate`), regions with sizes, capabilities by offset.
  - Planted, 9 bugs in the hand-over and 4 in the pages rule, all caught, one
    after the child was made to read its last register too.
  - Not tested: a real machine (the stick entry waits for one), a BAR large
    enough for 2 MiB frames, and the SMP configuration with an `edu`.

**M12. MSI and MSI-X** (started 2026-12-22). A device's interrupts reach the
process that drives it. The other half of layer 4's "PCIe" in "Userspace,
drivers and the GPU" below; DMA memory is M13. It needs no kernel change.

What it starts from, tried with a throwaway root task in QEMU on the
reference (one core, SMP, IOMMU) and on zeL4 (2026-12-22):

- The kernels' part is there: `seL4_IRQControl_GetMSI` gives a handler cap for
  a vector. It is ported, but `user/tests` has only its errors; that a
  device's MSI arrives was never tested. The kernel records the function it is
  told and checks nothing: user level writes the message, to 0xfee00000 plus
  the local APIC's ID in bits 12 to 19, data `vector + IRQ_OFFSET`. Vectors
  are 0 to 107, for all devices together.
- An MSI is a write by the device, so it needs bus mastering, which M11's step
  4 turns off. With it off the interrupt is lost: turning it on later does not
  bring it.
- The kernel cannot mask an MSI. The next one arrives without an acknowledge.
- MSI-X can be masked, by entry, in the device's own table. One raised
  meanwhile is pending and arrives when the entry is unmasked.
- QEMU's `edu` raises an MSI on a register write. Its `e1000e` does the same
  for MSI-X, without DMA; the table is in BAR 3, away from the registers.
- **A device that can write memory can raise any vector.** 4 bytes of DMA
  from `edu` to 0xfee00000 reached the handler of another vector. An IOMMU
  does not stop it: with `intel-iommu` on both kernels, and with `amd-iommu`
  on zeL4, DMA to memory was refused and this was not. The hardware's answer
  is interrupt remapping, which neither kernel uses.

| A process has a device with | What the device can reach for it |
|---|---|
| bus mastering off | nothing, and there are no MSIs |
| bus mastering on, no IOMMU | all of memory, and every vector |
| bus mastering on, an IOMMU | the memory mapped for it, and every vector |

Steps, each with its own commit:

1. **MSI** (`user/irq`, and the capability in `user/pci`). Vectors given out
   and taken back, a handler cap and a badged notification for one, the
   message, and the capability programmed: 32-bit and 64-bit forms, one
   message, the mask bits where there are any. *Check: `edu`'s interrupt
   arrives with its badge; none with bus mastering off; a second one without
   an acknowledge; none after it is turned off. Host tests of the registers
   written, for each form.*
2. **MSI-X** (`user/pci`). The table found (which BAR, where, how many
   entries; all untrusted: it must lie in the BAR), entries written while
   masked, masked and unmasked one at a time. *Check: `e1000e`'s interrupt on
   two entries with two badges; one held by the mask and delivered after it.
   Host tests on QEMU's and made-up tables, each refusal.*
3. **Interrupts for a process.** The child gets the registers and a
   notification it can only wait on: not the handler, not configuration
   space, not the table. *Check: a child sleeps until `edu`'s factorial is
   done, and one gets `e1000e`'s; writing to the table's page is a fault its
   parent gets; a BAR where the table shares a page with registers is
   refused.*
4. **Taking it back.** The parent stops a device whose process has ended:
   interrupts off, bus mastering off, handler deleted, vector free for the
   next. *Check: a second child gets the same device and vector and sees
   nothing of the first's; an interrupt raised in between is not delivered to
   it. With SMP, an interrupt sent to each core. The stick's `devices` entry
   also prints how many messages each function has and where its table is.*

Decisions proposed:

- The parent keeps the MSI-X table. An entry is an address and a value the
  device writes: whoever writes entries writes memory.
- A device given to a process with bus mastering on is a separate call whose
  name says so. Without an IOMMU that process is trusted with everything, and
  until M13 only the tests use it.
- A driver must take an interrupt as a hint and read its device's status,
  since another device can raise its vector.
- One message for each function with plain MSI. Several need consecutive
  vectors and one handler for each, and what needs several has MSI-X.
- No INTx: which pin it is on is known only to AML, as M11 says.

What to watch for:

- "Nothing arrived" needs a time limit, and output must not depend on it:
  the positive case comes first, and what is printed is the outcome.
- The kernel prints a line for an interrupt with no notification or no
  handler ("Undelivered IRQ", "Received disabled IRQ"). Both kernels print the
  same, but only if the order of raising and deleting is fixed.
- `e1000e` raises its next interrupt only once the cause register was read.
- Table entries take 32-bit accesses, on uncached memory.
- Plant: the mask left set, the vector without its offset, the upper address
  not cleared, an entry one off, a table past its BAR accepted, a vector
  given out twice.

Not in M12: interrupt remapping (a kernel feature upstream lacks; worth its
own milestone if untrusted drivers are wanted), DMA memory (M13), several
messages with MSI, and moving an interrupt between cores while in use.

*Status: done (2026-12-22 to 2026-12-23), steps 1 to 4.*
- Step 1, MSI: `user/irq`, and the capability in `user/pci`.
  - `irq.Interrupts.msi` gives a vector, its handler cap, a badged copy of the
    caller's notification, and the message; `release` takes them back. A
    vector given back is the last to be given out again, since an interrupt
    may still be on its way.
  - `Bus.msi`, `enableMsi` and `disableMsi` handle all four forms of the
    capability. The message changes only while it is off, and one message is
    in use, whatever the firmware left.
  - The kernel takes vectors 0 to 107. libsel4's `VECTOR_MAX` (upstream's
    header too) is 109: 108 and 109 are refused with a range error. zeL4 keeps
    both as they are, and `user/irq` has its own count.
  - `user/devices` has a second `edu` interrupt it: `test-pci` and
    `test-pci-grub`, where it is behind a root port and a PCI bridge,
    `test-ref-iommu` and `test-bootlog-iommu` require ZEL4-MSI-OK. It also
    takes every vector the kernel has, and gives them back.
  - The bridges on the way must be bus masters too. SeaBIOS and OVMF make
    them so; the library does not check.
  - Planted, 19 bugs, all caught: 9 by the host tests, 10 by the root task.
  - Not tested: a function whose MSI has a mask register, other than on the
    host (QEMU's `edu` has none), and a core other than the first (step 4).
- Step 2, MSI-X: `Bus.msix`, `Bus.setMsix` and `MsixTable` in `user/pci`.
  - The capability is refused if it goes past the end of its 256 bytes, or if
    the table or the pending bits are not inside a memory BAR that has an
    address. That the two overlap each other is not checked.
  - The function's own mask bit covers the time the table is written: MSI-X
    goes from off to masked, every entry is masked, and only then on.
    `MsixTable.set` masks its entry first and leaves it masked.
  - `user/devices` has an `e1000e` interrupt it by entries 0 and 4, with a
    badge each: none while the function is masked, none while the entry is,
    pending meanwhile, delivered once unmasked, and entry 0 again with entry
    4's message. `test-pci`, `test-pci-grub`, `test-ref-iommu` and
    `test-bootlog-iommu` require ZEL4-MSIX-OK.
  - `e1000e` repeats an interrupt, from its throttling timer, until its cause
    register is read, on both kernels. So the test reads the causes after each
    interrupt and drops a repeated one before it goes on.
  - Planted, 15 bugs, all caught, one only after a host test was tightened
    (the end of the capability not checked).
  - Not tested: a table of more than 5 entries other than on the host, and a
    real device.
- Step 3, interrupts for a process: `Bar.grant` and `Bus.allowAllMemory` in
  `user/pci`, and two children of `user/devices`.
  - `Bar.grant` says where registers are that can be handed over: whole pages
    of the BAR, and none with a byte of the MSI-X table or its pending bits.
    What else is in such a page can't be told, so it stays with the parent. The
    pending bits are withheld because a write to them has no defined meaning.
  - The parent also has the table mapped, so its frames are taken: handing one
    over fails even if `grant` was not asked.
  - `Bus.allowAllMemory` is the separate call for bus mastering.
  - The child of `edu` gets a cap of the notification it can only wait on. Its
    badge is its own, so that a signal by the child would be seen; the kernel
    refuses it. The child waits for a factorial, then for a transfer that takes
    100 ms and is under way when it goes to sleep.
  - That transfer goes to a page of the parent's. Before bus mastering it got
    nowhere; with it, it reaches the page, and with `intel-iommu` it does not.
    So a process with an interrupt has all memory until M13.
  - A second `e1000e` goes to a child of its own (`user/devices/e1000e.zig`).
    The driver resets the controller first, and its parent allows bus mastering
    only then: firmware may have left transfers running. The root task's own
    `e1000e` is now reset too. The child reads the cause after each interrupt
    and sleeps again without one. Its write to the table's page is a fault.
  - `test-pci`, `test-pci-grub`, `test-ref-iommu` and `test-bootlog-iommu`
    require ZEL4-E1000E-OK.
  - A process gets no I/O ports, so they are turned off. Afterwards the
    `e1000e`'s are turned on again: QEMU's `info pci` gives ports that are off
    no address, and `tools/pci-check` saw a difference.
  - Planted, 23 bugs, all caught: 12 by the host tests, 11 by the root task,
    four of these as a wait that never ends.
  - Not covered: a device that reaches its own configuration space or table by
    other registers (some do). Its driver could change the messages, which
    `grant` can't know. With bus mastering that gives it nothing new.
  - Not tested: a table that shares its BAR with registers, other than on the
    host (`e1000e` has a BAR for it), and a real device.
- Step 4, taking it back: `Bus.stop` in `user/pci`, `Device.pieces.giveBack`
  in `user/mem`, and `takeBack` in `user/devices`, which does all of it: stop
  the thread, stop the device, release the interrupts, revoke the
  notification, take the registers.
  - **A pending MSI-X message outlives MSI-X being turned off, and the driver's
    reset of the device**, and is then delivered to whoever has the vector next
    (QEMU's `e1000e`, both kernels). So `Bus.stop` turns bus mastering off
    first: what is raised from then on is lost and does not wait behind a mask.
    Then it unmasks each entry that is pending, whose message is lost too.
    A real device may keep one until it is a bus master again. So the parent
    looks for one before the next driver is told to begin, and a driver takes
    an interrupt as a hint anyway.
  - QEMU's `e1000e` does so too: it repeats an interrupt from a timer, once,
    which on a busy host can be after `Bus.stop`, with MSI-X off, and sets the
    pending bit again. The check that nothing is pending failed for that in M13
    step 3's matrix, on the reference (3 of 240 runs with 24 at a time). It now
    stops the device again while a bit is set, for up to a second: 0 of 240, and
    with the pending messages not lost, planted, it fails every time.
  - `Bus.stop` reads the command register back. The answer can't overtake what
    the device wrote before, so its memory can be given to others then.
  - `giveBack` revokes the untyped a frame was made from. That unmaps the frame
    wherever it is and deletes every cap of it. The pieces an untyped was split
    into are not put together again. A process's own memory still stays used.
  - What "sees nothing of the first's" covers: interrupts, and transfers into
    memory. **The device keeps its own state** (registers, buffers, transfers it
    was told to do): the next driver resets it before it may be a bus master.
    There is no reset from outside (function level reset) yet.
  - `edu`'s child is stopped in a fault, with a transfer under way: the device
    finishes it, and the parent's page is as it was. The second `e1000e` is
    left interrupting, with one message pending, and goes to a second child
    with the same vectors. The parent has it interrupt in between: nothing.
    Vectors and frames are counted before and after.
  - With SMP, one interrupt goes to each core, by the ID the core itself gives,
    and one to an ID no processor has, which is lost. User level can't see which
    core took one, only that it arrived.
  - No SMP run had an `edu` or an `e1000e`. `test-ref-smp` now has them, with the
    markers required, at `-smp` 2, 4 and 8, and `test-bootlog-smp` at 1, 2, 4
    and 8.
  - The list of functions has two more kinds of line: how many messages a
    function's MSI can have, and MSI-X's entries and where its tables are.
  - Planted, 25 bugs: 15 for the host tests and 10 for the root task. Three were
    missed at first. One showed that `Bus.stop` masked the entries twice; the
    other two (bus mastering turned off last, the thread not stopped) got a
    check of their own.
  - Not tested: a real device, and an interrupt on its way to another core at
    the moment its vector is released (it would be reported by the kernel, or
    reach the vector's next owner as a hint).

**M13. DMA memory** (planned 2026-12-23). A driver gets memory its device can
read and write, and where there is an IOMMU the device gets no other. The last
part of layer 4 in "Userspace, drivers and the GPU" below, and what every
driver in M14 needs. By what was tried it needs no kernel change.

What it starts from, tried with throwaway root tasks in QEMU, on the reference
and on zeL4 (2026-12-23), the same on both unless it says otherwise:

- With no IOMMU a device takes physical addresses and reaches all of memory.
  Frames made one after the other from one untyped lie one after the other.
- **A device with fewer address bits writes to the wrong memory.** `edu` has 28
  bits unless told otherwise. Given an address with a higher bit set, it drops
  the bit and writes there. Nothing reports it.
- With an IOMMU nothing gets through until it is mapped, and a page unmapped
  with a transfer under way is not written.
- **A device behind a PCI bridge does DMA under another ID.** `edu` at 02:03.0,
  behind `pcie-pci-bridge` at 01:00.0, goes by the tables of 02:00.0: the
  bridge's secondary bus, device 0. Tables for its own ID or for the bridge's
  do nothing. So all devices behind such a bridge share one set of tables. The
  same with `amd-iommu` on zeL4.
- The kernel maps 4 KiB frames only for a device; a 2 MiB one is refused. A cap
  has one mapping, so a page has one cap for the CPU and one for the device.
- The kernel maps a page at 0xfee00000, but a write there does not reach it, and
  there is no fault: those addresses are interrupts (M12).
- Whether there is an IOMMU is seen from the IOSpace cap, which is null without
  one. `numIOPTLevels` is 0 then in the IOMMU configuration, and all ones in the
  others.
- QEMU's `amd-iommu` writes ID 0 into its report for the `edu` behind the
  bridge, though it translates for 02:00.0 (seen in its trace and in the log's
  raw words). zeL4 prints what the log says.

**What protects memory without an IOMMU: nothing.** All that is left is to
keep bus mastering off, or to trust the driver.

| Kernel and machine | Bus mastering off | Bus mastering on |
|---|---|---|
| no IOMMU, or a kernel without it | the device reaches nothing | it reaches all of memory: its driver is trusted like the root task |
| an IOMMU in use | the device reaches nothing | it reaches the pages mapped for it, and can still raise any interrupt |

A trusted driver in a process of its own is still worth having: its stray
pointers hit its own memory only. Its mistakes with the device don't.

Steps, each with its own commit:

1. **DMA memory without an IOMMU** (`user/dma`). A buffer: contiguous frames,
   mapped for the CPU, with the address the device uses. The caller says how
   many address bits the device has, the alignment, and a boundary the buffer
   may not cross; memory that doesn't fit is refused, not cut short. Buffers
   given back are used again. *Check: `edu` copies from one buffer to another,
   over a page's end, on all configurations; a buffer above 28 bits is refused
   for a device with 28. Host tests of placement and of each refusal.*
2. **DMA memory through the IOMMU.** The same interface with I/O addresses: an
   allocator for them, the I/O page tables, and the ID the device goes by, from
   the walk of the buses. `Bus` gets a call that allows bus mastering for a
   device that has such a space, and refuses without an IOMMU;
   `allowAllMemory` stays the only other way. *Check: step 1's test unchanged,
   with `intel-iommu` and `amd-iommu`; blocked: the page after a buffer, a
   buffer's physical address, a read-only buffer written to, another device's
   buffer. `edu` behind the bridge too, and its tables under its own ID as the
   planted bug. Host tests of the IDs.*
3. **DMA for a process.** The child gets its buffers in its address space and
   their device addresses. It gets no IOSpace cap and no frame caps. *Check: a
   child moves data through `edu`, woken by its interrupt; with an IOMMU its
   attempts at its parent's memory and at an address it was not given are
   blocked. Without one the child runs only by `allowAllMemory`, and the test
   shows it reaches the parent's page.*
4. **Taking it back.** After `Bus.stop`: the device's mappings, then the
   child's, then the IOSpace cap; the memory is cleared and free. Without an
   IOMMU the device still holds the old addresses, so the memory is held back
   until the device was reset: by a function level reset where it has one,
   otherwise when its next driver has done it. *Check: a child is stopped with a
   transfer under way, its memory goes to another owner, bus mastering comes on
   again, and the memory is as it was. Counts of frames, I/O addresses and
   slots before and after. The stick's `devices` entry prints whether the
   firmware reports an IOMMU, and under which ID each function does DMA.*

Decisions proposed:

- Drivers are written once. They get a CPU address and a device address and
  can't tell which kind it is.
- The parent maps, the child never does, as with the MSI-X table. The kernel
  does not check which device an IOSpace cap is made for: whoever holds the
  master cap can open memory to any device.
- Devices that share an ID have one owner. Handing over the second one while
  the first has another owner is refused.
- I/O addresses start at 1 MiB, so that 0 is never valid, leave a page free
  after each buffer, so that running over the end is a fault, and never include
  0xfee00000 to 0xfeefffff. They stay below 4 GiB unless the device says it has
  more bits.
- Buffers are normal cached memory. PCI DMA on x86 is coherent; a device told
  to skip that (the no-snoop bit) is out of scope.

What to watch for:

- An I/O address or a physical address in the output would differ between
  kernels or configurations. Print outcomes.
- A refused transfer is reported by the kernel at a time of its own: print
  nothing between starting one and seeing it end (M9).
- zeL4 and the reference differ in what an I/O page table holds once it is
  mapped again (M9). The checks here must not look at it.
- Firmware may have reserved regions for a device. The kernel maps them before
  the root task runs, so an address can be in use already: the kernel says
  "delete first", and the allocator must go past it.
- A PCI bridge may also pass on the device's own ID, or use its own (PCI
  bridges that are not PCIe do). Host tests cover the forms; QEMU has one here.
- Plant: the wrong ID, a mapping left after the memory is given back, a buffer
  over the boundary, the address bits ignored, read and write swapped, the
  interrupt addresses given out, memory free before the device was reset.

Not in M13, and what is still open with an IOMMU in use:

- Interrupt remapping, as in M12: a device can raise any vector.
- Devices behind one switch can reach each other's registers without going
  through the IOMMU, unless the switch is told not to allow it (ACS).
- A device allowed to translate addresses itself (ATS) is believed. The kernel
  never allows that in the IOMMU's tables.
- **An IOMMU together with several cores, or with the SKIM window.** Each is a
  configuration of its own. The stick's kernels have the SKIM window and so no
  IOMMU; an Intel laptop that needs the window can't have isolated drivers until
  the two are put together. That is kernel work for a milestone of its own.
- 2 MiB mappings for devices, and DMA into memory a program already has.

*Status: done (2026-12-23).*
- Step 1, DMA memory without an IOMMU: `user/dma`.
  - `Pool` is one untyped made into frames in order, and nothing else is made
    from it. So page n is n pages after the first, and a buffer is in one piece
    for the device. Frames are made and mapped as they are first needed.
  - `Pool.alloc` takes a length and the device's limits: address bits,
    alignment, a boundary. `error.OutOfReach` means that no place in the pool
    will ever do, `error.OutOfPages` that one is taken now. Whole pages are
    cleared, also behind the buffer's end, when a buffer is given out.
  - `user/devices`: the second `edu` copies from one buffer to another over the
    ends of pages, and nothing beside the copy changes. Where there is an IOMMU
    in use this is left out until step 2. ZEL4-DMAMEM-OK is required in
    `test-pci`, `test-pci-grub` and `test-ref-smp`.
  - How many address bits a device has, only its driver knows. For `edu` the
    test says 28, QEMU's default.
  - Planted, 24 bugs: 13 for the host tests and 11 for the root task, all
    caught.
  - Not tested: a pool above 4 GiB, and a device that skips the caches.
- Step 2, through the IOMMU: `Iommu` and `Space` in `user/dma`, and
  `Function.requester` in `user/pci`.
  - A `Space` is what the devices behind one requester ID reach. A second one
    for the same ID is refused. `Pool.alloc` is told who a buffer is for, and
    what the device may do with it: read, write or both. With a `Space` it maps
    the buffer and gives the I/O address, without one the physical address.
  - `Space.allow` lets a device be a bus master, and refuses one with another
    ID. A `Space` exists only where the kernel uses an IOMMU, so without one
    `Bus.allowAllMemory` is the only way.
  - The walk of the buses finds the requester ID. Behind a PCIe-to-PCI bridge
    it is device 0 of the bus behind it, behind any other PCI bridge that
    bridge, and of several the one nearest the root counts. Ports and switches
    don't change it. If a real bridge does otherwise, its devices are blocked.
  - Each `Space` has a domain number of its own, because the IOMMU keeps
    translations by it. The lowest are the kernel's if the firmware reserves
    regions, so refused ones are skipped.
  - An address the kernel says is in use is left out for good. The test maps a
    page there itself; no run has a region reserved for an `edu`.
  - `user/devices` does step 1's copy by I/O addresses and then what must be
    blocked: writing to a buffer it may only read, past a buffer's end, to a
    physical address, and to a buffer given back. That another device's buffer
    is out of reach follows from each having its own tables; the test shows two
    spaces with the same addresses, but only one device drives DMA there
    (`user/tests/dma.zig` has two).
  - `test-ref-iommu` and `test-bootlog-iommu` run it on `test-pci`'s machine too,
    where that `edu` is behind a PCI bridge, and `test-amd-iommu` runs both
    machines on zeL4. That one is not compared with `intel-iommu`: the IOMMU is
    one more PCI function in the list, and QEMU's reports lack the bus.
  - Planted, 25 bugs, all caught: 9 by the host tests, 16 by the root task. Three
    were missed at first: a page left mapped when a buffer fails half way, an ID
    not given back, and one domain number for all.
  - Not tested: a conventional PCI bridge other than on the host, and a real
    machine.
- Step 3, for a process: `Pool.share` maps a buffer into a process too, and
  `Pool.unshare` takes it out again.
  - The process gets the pages, and the device's addresses in a message. The
    caps stay with the parent, a third for each page, because a cap has one
    mapping.
  - **The kernel maps a page over another one without a word** (x86, both
    kernels): the first is then not mapped any more, though its cap says so.
    `share` can't see that; whoever gives the address must know that it is
    free. The first version of the test did this by mistake.
  - `user/devices`: `edu`'s child has the device copy from one buffer to
    another, asleep until the interrupts. Then it has it write behind its second
    buffer, where a buffer of the parent's follows, and to a page of the
    parent's. With an IOMMU neither arrives, without one both do.
  - Both `edu` go to a child, one after the other, because on the machine with
    bridges the second one does DMA under the bridge's ID.
  - `edu` drops address bits above 28, so a write to a page higher up would miss
    it and prove nothing. The test checks that the parent's page is below that,
    and that the child's own data did not change.
  - Planted, 9 bugs, all caught, 5 of them only with an IOMMU.
  - Not tested: two devices with one ID, handed to two owners. The second is
    refused, because a second `Space` for an ID is (step 2).
- Step 4, taking it back: `Pool.takeBack`, and `pci.Bus.reset`.
  - Buffers behind an IOMMU are free at once. Without one `takeBack` answers
    false and they stay taken, until the caller says that the device was reset.
    The caller's word is all there is: nothing can check it.
  - Not every device keeps to that. QEMU's `virtio-gpu` translates the addresses of
    memory once, when it is attached, and read it after it had been unmapped (tried
    for M15). Such a device has to be reset first, with an IOMMU too.
  - **Holding them back is needed.** The test stops the child with a transfer to
    its buffer under way and makes the device a bus master again before the
    transfer ends. Without an IOMMU the bytes do arrive in the old buffer.
    With one they don't, and in both cases the next owner's memory is unchanged.
  - `Bus.reset` is the function level reset of PCI Express. It wipes the
    function's registers, so the BARs, the ROM's address, the interrupt line, the
    cache line size and the PCI Express controls are put back. The function is
    then no bus master, and MSI and MSI-X are off. What was set in the extended
    capabilities (error reporting, access control) is not put back.
  - It answers false for a function that has no such reset, like `edu`, and for
    bridges. The similar reset of conventional PCI (the "advanced features"
    capability) is not done, nor resetting everything behind a bridge.
  - `user/devices` resets QEMU's `virtio-net-pci`, and no other device: on a
    real machine it resets nothing. ZEL4-RESET-OK is required where there is one.
  - `user/devices`, so the stick's entry too, prints which IOMMU the firmware
    reports, whether the kernel uses one, and the ID a function does DMA under if
    it is not its own.
  - The test's own slots overlapped the 64 that two of its checks borrow. It
    went unnoticed until step 4 used enough of them.
  - Planted, 21 bugs: 13 for the host tests and 8 for the root task, all caught.
  - Not tested: a reset on a real device, and one that takes longer than 100 ms
    or has reads under way (host tests only).

**M14. Drivers** (planned 2026-12-23). The first drivers that do a machine's
work: disks and a network card, each a process with only its device. Layer 5 in
"Userspace, drivers and the GPU" below, but for USB and the GPU. By what was
tried it needs no kernel change.

What it starts from, tried with a throwaway root task in QEMU (2026-12-23), with
`intel-iommu` on the reference and on zeL4, with `amd-iommu` and without an
IOMMU on zeL4:

- One read of a sector works by polling: from `virtio-blk-pci` with a queue of
  eight, and from `nvme` with an admin queue and one I/O queue.
- **QEMU's virtio devices go past the IOMMU unless told not to.** Such a device
  takes physical addresses and reaches all of memory, though the kernel uses an
  IOMMU. It says so: it does not offer the feature ACCESS_PLATFORM. With
  `disable-legacy=on,iommu_platform=on` it offers it, is confined, and refuses a
  driver that does not accept it.
- **A device may say "done" though its DMA was blocked.** `nvme` reports success
  for a read whose data the IOMMU stopped; the buffer stays as it was. `virtio-blk`
  does not answer at all when it can't reach its queue.
- With `amd-iommu` one blocked transfer of `nvme`'s fills the log with hundreds of
  lines, with `intel-iommu` it is one.
- `virtio-blk`, `nvme` and `virtio-gpu` have a function level reset, virtio only
  behind a PCIe port. `e1000e` and `qemu-xhci` have none: their drivers reset them.
- The firmware leaves `nvme` running, with queues of its own in memory.

Steps, each with its own commit:

1. **virtio, and reading a disk** (`user/virtio`). Finding the registers, the
   features, and the split queue, for all virtio devices: M15's `virtio-gpu` uses
   it too. On it `virtio-blk` reads sectors, in the root task. *Check: the
   sectors of an image a tool of ours writes, over the end of the queue, several
   at once, on all configurations; reading past the disk's end is an error. Host
   tests of the queue with a device that answers wrongly.*
2. **A disk driver in a process.** The child has the registers, its interrupt and
   DMA buffers, and answers requests to read and write blocks. Another process is
   its client and has neither. *Check: the client writes and reads back, and what
   is beside it is unchanged; the driver is stopped with a request under way, a
   second one starts on the same device, and the client goes on. With an IOMMU,
   the driver has the device write where it may not, and nothing arrives.*
3. **NVMe.** The same requests, so the same client. Admin and I/O queues, MSI-X,
   and stopping what the firmware left running. *Check: step 2's, unchanged, on
   `nvme`; an error from the device reaches the client as one.*
4. **A network card**, `e1000e`. Rings for sending and receiving, by interrupt.
   *Check: two cards on one QEMU hub, a process for each, send each other frames
   of the shortest and the longest length and more than a ring holds; each
   arrives once, in order, with its contents.*

xHCI is not among them. It is the largest of these drivers, with little that the
others share, and gets a plan of its own, with a keyboard as its aim.

Decisions proposed:

- **Whoever hands over a virtio device looks for ACCESS_PLATFORM first.** Where
  the kernel uses an IOMMU and the device doesn't offer it, the driver is trusted
  with all of memory, and handing it over takes the call that says so. The driver
  can't be asked: it is the one not trusted.
- Queues are pure code with host tests, apart from registers and memory. What the
  device writes there is checked like any other input: an index that jumps, an
  entry never given out or given back twice, a length above the buffer's.
- A client reaches the driver's data through a buffer mapped into both. The
  driver checks each request's place and length, once, on its own copy.
- One request format for all disks: read, write, flush, size. No partitions and no
  file system.
- One queue for each device and one core.
- `e1000e` and not `virtio-net`: virtio is covered by then, and `user/devices`
  has some of its registers. Real machines have relatives of it, not this one.

**Nothing here touches a real disk.** The new root task is not on the stick, and
takes only QEMU's devices, by their IDs. The stick's `devices` lists real ones, as
before. Images are made by the build, and QEMU runs on them with `snapshot=on`, so
that runs side by side don't share one and nothing is written to them.

What to watch for:

- A blocked transfer shows in the memory, not in what the device says. The test
  fills a buffer first and looks at it afterwards.
- A blocked read of the driver's data may end up on the disk as other bytes. Try
  it before writing the check.
- With `amd-iommu` no test may depend on how many reports there are.
- Print outcomes. No addresses, serial numbers or sizes QEMU chose.
- The registers a driver gets must not share a page with the MSI-X table.
- Queues need barriers: the entry before the index, the index before the doorbell,
  and the other way round when reading. The emulator and KVM on one core may
  forgive a missing one, so it is a matter of reading the code, not of a test.
- Every new build step goes into the list of steps in `AGENTS.md` and into the
  matrix with the commit that adds it.
- Plant: ACCESS_PLATFORM not looked at, an answer taken twice, an index not
  wrapped, a request one block past the end let through, the second driver
  without a reset, the firmware's queues left on, a length off by one.

Not in M14: xHCI, partitions and file systems, TCP/IP, several queues, power
management, and disks or network cards of real machines.

*Status: done (2026-12-23 to 2026-12-24), steps 1 to 4.*
- Step 1, virtio and reading a disk: `user/virtio` and `user/disk`.
  - `Queue` keeps what the driver goes by, which entries are free and what was
    asked, beside the memory the device can write. An answer to nothing, one given
    twice, or one longer than there was room for breaks the queue: from then on
    only a reset helps.
  - `Device.begin` takes ACCESS_PLATFORM from any device that offers it.
    `Device.offers` is for whoever hands the device over, and `user/disk` refuses
    a disk that lacks it where the kernel uses an IOMMU.
  - `blk.Disk` reads, writes and flushes sectors; only reading is tested on a
    disk so far. A request past the end is refused by the driver, and by QEMU's
    disk if it is asked all the same.
  - `user/disk` reads all of the disk with five requests under way, resets it with
    one under way and reads again, and behind an IOMMU has it write to a physical
    address, which does not arrive. ZEL4-DISK-OK, in the new step `test-disk`.
  - Its first version agreed on features wrongly: `|` and `&` bind alike in Zig, so
    `need | has & wanted` lost version 1, and QEMU did not mind. A planted bug that
    was not caught showed it. The registers now have host tests of their own.
  - Planted, 46 bugs, all caught in the end: 34 by the host tests and 12 by the
    root task. Seven were missed at first, and have tests now.
  - Not tested: a real virtio device, a disk that changes its size, one that can
    only be read, and a missing barrier.
- Step 2, a disk driver in a process: `driver.zig`, `client.zig` and
  `protocol.zig` in `user/disk`.
  - The driver has the registers, its interrupt, its queue's memory and the data
    buffer, and answers an endpoint. The client has that endpoint and the data
    buffer. The parent keeps configuration space, the MSI-X table and all caps of
    memory, and has looked for ACCESS_PLATFORM before.
  - One request at a time, asleep until the disk interrupts. The driver checks
    place and length on the words the kernel copied, so that a client can't change
    them afterwards. What the client does to the data meanwhile only hurts itself.
  - **A driver can be replaced under its client.** The first one crashes with a
    write under way. Its parent stops it, resets the disk, and gives the disk and
    the same data buffer to a second one. The client is still waiting for the
    answer; resuming its thread makes the kernel start its call again, and it asks
    the new driver. It does not notice. This works since every request can be done
    twice with the same outcome, which a new kind must keep to.
  - A driver told to have the disk write to a page it was not given: it arrives
    without an IOMMU and does not with one. So without one the process keeps out
    its stray pointers, not its bad intentions.
  - The reset is before the disk may be a bus master again. Its next driver resets
    it too, but between the two the disk could go on with the old requests.
  - Planted, 15 bugs, all caught, one only after a check was added for it.
  - Not covered: a driver that hangs rather than crashes (nobody has a time limit),
    several clients, and requests side by side in a process.
- Step 3, NVMe: `user/nvme` (`queue.zig` a pair of queues and lists of pages, pure;
  `nvme.zig` a controller with one pair for namespace 1) and
  `user/disk/nvme_driver.zig`.
  - Step 2's test runs on it unchanged, with the same client: `serve.zig` is what
    both drivers have in common, and `Target` in `main.zig` what their parent
    needs to know of a disk.
  - The firmware leaves the controller on, with its queues in memory it chose. The
    root task takes it over in that state, by switching it off through its
    registers; before a driver process gets it, it has a function level reset.
  - Blocks other than 512 bytes, or with metadata, are refused.
  - **An error from the device.** QEMU's `blkdebug` fails reads of one sector
    (4003, in `build.zig` and `pattern.zig`). The client is told `io_error`, and
    the sector before it can still be read.
  - A read whose data the IOMMU stopped is reported as done, so the test looks at
    the memory.
  - Planted, 28 bugs, 27 caught, two of them only after tests were added: old
    completions in the queue's memory, and one list of pages for all commands.
    The other one: not waiting until the controller is off. QEMU's is off at once.
  - Not tested: a real NVMe disk, a controller that is slow to start or fails, and
    a doorbell stride other than 4 bytes.
- **One refused transfer, reported twice** (2026-12-24). Step 3's first matrix
  failed in one comparison: the reference had reported a blocked write twice, zeL4
  once. QEMU's `intel-iommu` does that now and then on a busy host, on either
  kernel, with the virtio disk too. With 20 machines at a time 24 of 200 runs on
  the reference and 23 of 200 on zeL4 had such a pair, with 2 at a time none of 60
  on each; never more than two in a row.
  - `bootlog-diff` therefore drops the second of two equal reports in a row, in
    both logs, and keeps a third. Of the 200 pairs of logs 44 differed before, none
    does now; a missing report and another reason code still differ.
  - What it no longer sees: a kernel that reports each refused transfer exactly
    twice.
- Step 4, a network card: `user/e1000e` (`ring.zig` the rings, pure; `e1000e.zig`
  the card) and the root task `user/net`, with a driver process for each of two
  cards on one QEMU hub. `zig build test-net`.
  - Each sends the other 500 frames, of 60 to 1514 bytes, through rings of 32. They
    arrive once, in order, with their contents. A frame for a third address does
    not arrive: the card filters it.
  - **A card drops frames when it has no buffer**, so `talk.zig` lets at most 8 be
    unacknowledged. Nothing is sent again: here a lost frame is an error, and the
    test stops until its time is up.
  - It has no function level reset, so stopping a driver leaves the card on, and
    not a bus master. The next driver resets it by its registers before the parent
    lets it use memory again. The test does all of it twice, on the same cards.
    Without an IOMMU the parent has to believe the driver that it did the reset.
  - Planted, 21 bugs, all caught, a missing reset only since the second round.
  - Not tested: a real card, a link that goes down, checksums and segmentation
    done by the card, multicast, VLANs, and a card shared by several clients.

**M15. A display** (planned 2026-12-23). What a program needs to show something: a
`virtio-gpu` driven in 2D, as a process, and text on it. The first part of the GPU
in "Userspace, drivers and the GPU" below. It needs no kernel change and no new
kind of configuration.

Not in it: 3D. Neither QEMU's Vulkan (Venus) nor a real GPU; both need plans of
their own, and the second one a choice of card.

What was tried first, with a throwaway root task on QEMU 11.1.3 (2026-12-23):

- `virtio-gpu-pci` works with `user/virtio` as it is: two queues (64 and 16
  entries), one screen, 1280x800 unless told otherwise. With `iommu_platform=on`
  it is confined like the other virtio devices.
- A picture takes five commands: make a resource, attach memory to it, make it the
  screen's, copy, and flush. `screendump` shows it with `-display none`, every
  pixel as drawn. So a test can look at the screen, on any host.
- Wrong commands are answered with errors: an unknown command, an unknown resource,
  a rectangle outside, an identifier used twice.
- **"Done" does not mean that it could read the memory.** When the IOMMU stopped it
  from reading a small buffer it reported success, and for one of a screen's size
  an error. Only the screen tells.
- **It goes on reading memory that was taken from it, IOMMU or not.** A buffer was
  attached, unmapped from the IOMMU, and changed: the next copy showed the change.
  QEMU translates the addresses once, when the memory is attached, and keeps the
  result. A real IOMMU would stop a real device here. So memory given to this
  device is free again only after it was detached or the device was reset, and
  `dma.Pool.takeBack`, which holds that with an IOMMU it is free at once, must be
  told of such devices.
- `virtio-gpu-gl-pci` with `venus=on` did not answer a single command. The cause,
  found on 2026-12-24: the host's `virglrenderer` is built without Venus (M16).
  Without Venus it answered, but there was no screendump, and it accepts some of the
  wrong commands. It also depends on the host's GPU.

Steps, each with its own commit:

1. **A picture on the screen** (`user/virtio/gpu.zig`, root task `user/gpu`). The
   commands and their answers, the screen's size from the device, and a picture
   drawn by us. *Check: a tool compares QEMU's screendump with the same picture,
   pixel for pixel, on all configurations; the colours can't be swapped unnoticed;
   an update of one rectangle changes that one and nothing else; each wrong command
   gets its error; host tests with a device that answers wrongly.*
2. **A display driver in a process.** The driver has the registers, its interrupt
   and its queue; the client has a buffer to draw in and asks for rectangles to be
   shown. *Check: the client's picture is on the screen; rectangles outside are
   refused; the driver is stopped and a second one goes on for the same client;
   memory is given back only after a reset, and what is written there afterwards
   does not show.*
3. **Text, and whole frames.** A terminal as a client: the font of the kernel's
   console, lines that scroll, and two buffers in turns, so that no half-drawn frame
   is shown. *Check: the text read back from the screendump, as `tools/fbcon-check`
   does, is what was written, after scrolling too.*

Decisions proposed:

- 2D only, and `virtio-gpu-pci` only: the tests must run on both hosts and without
  a GPU.
- The picture is made by one module, for the root task and for the tool that checks
  it, as the disk's sectors in M14. The tool has its own tests.
- A new step `test-gpu`, with the configurations and CPU models of `test-disk`. The
  screen is compared with the picture on both kernels, the output with each other.
- One client and one screen. No cursor, no change of size, no input devices.

To decide by the user, not needed for these steps:

- **Who owns the boot loader's framebuffer.** The kernel's console draws there on a
  real machine. A userspace driver for the same screen needs the console to stop
  first, and there is no call for that. In QEMU they don't meet.
- **What comes after:** Venus, which would let a backend for `zig-nographicsapi` be
  written before there is a native driver, or a native driver, and for which card.

Not covered: a real GPU, more than one screen, and what a display server would add.

*Status: done (2026-12-24), steps 1 to 3.*
- Step 1, a picture on the screen: `user/virtio/gpu.zig`, the root task `user/gpu`,
  and `tools/screen-check`. `zig build test-gpu`.
  - The root task shows one picture on all of the screen, writes another one over all
    of the memory, and has one rectangle of it copied. Then come eleven commands of
    which nine are refused. `screen-check` computes the same pixels
    (`user/gpu/picture.zig`) and compares all of them, on a screen of 1280x800 and,
    with the SKIM window, of 800x600.
  - Both kernels print the same and show the same, in all configurations.
  - **Only the screen shows most mistakes.** With the colours swapped, a wrong
    offset, or a column missing, the device said ok to every command.
  - The memory is detached before the end, so that nothing of ours is read when
    the picture is looked at.
  - QEMU 11.2 (on all hosts since 2026-12-28; 11.1.3 before) refuses a copy from a resource without memory with
    another error than before. The test expected the old one, and failed on both kernels. It takes either now, and
    prints `refused`. Everything before M18 step 5 ran on 11.1.3.
  - Planted, 17 bugs, 16 caught, one of them (a command written behind the memory of
    a small queue) only after a test was added. The other one is a missing flush:
    QEMU's screendump shows what was copied without it.
  - Not tested: a real device, a screen that changes its size, more than one screen,
    and memory in several pieces.
- Step 2, a display driver in a process: `user/gpu/{driver,client,protocol}.zig`.
  - The client draws in its buffer and asks for rectangles to be shown. The driver
    has the registers, its interrupt and its queue, and does not map the buffer.
  - The first thing a driver shows has to be all of the screen. A second driver
    starts with an empty one and answers `empty`, and the client draws again: a
    display, unlike a disk, forgets.
  - A driver is stopped, the memory given back after the reset, a part of it used
    for something else, and all of it done again with a driver that crashes while
    the device copies, and one that goes on. The last picture stays on the screen.
  - Step 1's own picture is on the screen only until the first driver comes:
    `screen-check` now sees the client's.
  - Planted, 18 bugs, all caught.
  - Not tested: a driver that has the device read memory it was not given, and two
    clients.
- Step 3, text and whole frames: `user/gpu/{terminal,lines,text}.zig`, and
  `Op.frame` of the driver.
  - The terminal is a client with two buffers. It draws all of the screen in the one
    that is not shown and asks for that one. The driver has a resource for each, and
    changes over once the device has copied all of it.
  - It writes 64 lines, over twice what fits, in twelve frames, and its driver
    crashes at the fifth. The next one goes on, and the terminal does not notice.
    In the end it writes over both buffers, which is not seen.
  - `screen-check --text` reads the screen back with the decoder of
    `tools/fbcon-check`, and works out which rows are to be there in a way of its own.
  - A second build of the root task, `gpu-text-roottask`, on a screen of 800x600: two
    buffers of 1280x800 would take more slots than its CNode has.
  - Planted, 10 bugs, 9 caught, one of them only after the driver crashed one frame
    earlier. The other one draws in the buffer that is shown. With this device that
    is not seen, since it copies only when told to: the two buffers matter for a
    device that reads its buffer all the time.
  - Not tested: input, colours, a cursor, and how fast it is. The terminal runs only
    on the plain kernels and on the IOMMU ones behind `intel-iommu`: not with several
    cores, the SKIM window or `amd-iommu`, nor on the IOMMU kernels without an IOMMU.
    The pictures of steps 1 and 2 are tested on all of those.

**M16. Vulkan commands through Venus** (planned 2026-12-24). A program on zeL4 has the
host's GPU do something, by Vulkan commands that QEMU's `virtio-gpu` passes on. The
second part of the GPU in "Userspace, drivers and the GPU" below. It needs no kernel
change.

Not in it: a Vulkan library, a backend for `zig-nographicsapi`, shaders, pictures on
the screen, and a native driver.

What was tried first (2026-12-24, QEMU 11.1.3, `virglrenderer` 1.3.0):

- **Why the device was silent (M15):** Void builds `virglrenderer` without Venus, and
  without the program `virgl_render_server` that it needs. The library then refuses to
  start, QEMU says so on its standard error and goes on, and no command is answered.
  Both hosts have that package.
- The same version built with `-Dvenus=true` starts, and offers Venus (capset 4). With
  it `user/gpu` gets answers with `venus=on`. Its 2D test fails as it does on this
  device without Venus: that accepts commands `virtio-gpu-pci` refuses.
- Mesa's own Venus driver, on the host and without QEMU, finds the host's GPU through
  that build. zeL4 has not sent a Vulkan command yet.
- QEMU wants `blob=on` and `hostmem=` with `venus=on`. The memory is BAR 4 of the
  device (256 MiB, 64-bit, prefetchable), and `user/devices` lists it.
- `screendump` says "no surface" with `-display egl-headless`. So what the GPU did
  has to be read back by the guest.
- QEMU crashes when it is told to quit with this device, also with the host's own
  library and without Venus. A test can't go by its exit code.

What `virglrenderer`'s source says, not tried:

- Commands may come through the virtio queue. The ring that Mesa's driver uses is not
  needed for the first ones.
- Answers go to memory that the host allocates (a blob with the number 0) and the guest
  maps in BAR 4. Memory of the guest is refused for that.
- **An ok for a submission says that it was sent, not that it was done.** After a
  command it can't read, the host ignores all further ones of that context.

Steps, each with its own commit:

1. **The library for the tests.** A script in `tools/ref` fetches `virglrenderer` 1.3.0
   by its checksum and builds it with Venus into `.ref/`. Only the QEMU of these tests
   uses it. *Check: a small host program finds that the library offers Venus, and fails
   with the host's own.*
2. **One answer.** `user/virtio` learns the features and the shared memory of this
   device, `user/virtio/gpu.zig` the commands for a context, blobs and submissions, and
   a new module `user/venus` writes and reads Vulkan commands. The root task asks for
   the version of Vulkan. *Check: a version comes back in the memory that held something
   else before; a broken command is noticed within a bounded time and not waited for;
   host tests for every encoded command and for answers that are cut short or wrong.*
3. **Which GPU.** An instance, the physical devices, and their names and IDs. *Check: a
   tool compares the PCI IDs with those the host has in `/sys/class/drm`.*
4. **The GPU writes memory.** A device, a queue, a buffer in memory both can reach, and
   a command buffer that fills a part of it; then a fence. It needs no shader. *Check:
   the pattern is there after the fence, and nothing before and behind that part has
   changed; a second pattern replaces the first.*

Decisions proposed:

- **A small encoder of our own,** for the commands that are used, about twenty. Mesa's
  driver is a large C library and would need a C library on zeL4. The host's side alone
  has 108,000 lines, nearly all generated.
- One root task, `user/vulkan`, not for the USB stick, and a new step `test-venus`: both
  kernels, on the plain, the SMP and the SKIM configuration, one CPU model, under KVM
  and the emulator. What differs between hosts, such as names, is masked or not printed.
- Every wait has a limit, and says what it waited for.

To find out in the steps: how BAR 4 has to be mapped so that both sides see the same;
whether fences on submissions tell when a command was done; whether any of it works with
`iommu_platform=on`, which the IOMMU configuration would need.

Decided by the user (2026-12-24):

- **Where the library comes from:** step 1, not a package with Venus on both hosts.
- **`test-venus` is not one of the steps every change has to pass,** only changes to what
  it tests. It needs a GPU with a Vulkan driver on each host.
- **The licence of the encoder:** written by hand as BSD-2-Clause, as the rest of
  `user/`, with no code copied. The description of the protocol and Mesa are MIT.

Not covered: speed, the ring, several programs that share the GPU, a driver in a process
that crashes, and what `zig-nographicsapi` needs beyond this.

*Status: done (2026-12-25), steps 1 to 4.* What was to be found out:
- BAR 4 is mapped cached (write-back), as the device says, and both sides see the same.
- A fence on a submission tells that the renderer has done the commands, not that the
  GPU is done with its work. Vulkan's own fence tells that.
- `iommu_platform=on` works without an IOMMU; behind one it was not tried.

The steps:
- Step 1, the library: `tools/ref/virglrenderer.sh` and `tools/venus-check`.
  `zig build test-venus`.
  - The script checks the hash of the unpacked archive. Two servers have the same
    archive compressed in different ways, one of them with bzip2 under a name in
    `.gz`, so the hash in Void's template does not fit both.
  - `venus-check` starts the library as QEMU does and has it make a context for Venus.
    Without its render server the library starts, and offers Venus, all the same: only
    the context shows that.
  - It refuses the host's own library, one whose render server is missing, and another
    library; the script refuses an archive with another hash.
  - A copy of this host's build runs on `weak-agent`, which lacks what is needed to
    build it. The path of the render server is given in the environment for that.
  - Not tested: a host without a Vulkan driver.
- Step 2, one answer: `user/vulkan` gets the version of Vulkan from the host's GPU
  driver, on both kernels. `virtio.sharedMemory` finds the memory in the BAR,
  `user/virtio/gpu.zig` has the commands with contexts, and `user/venus` writes the
  Vulkan commands.
  - **When an answer is there:** a submission with a fence is answered when the
    renderer is done with it, and Vulkan's answer is in the memory then. Without a
    fence the answer has to be waited for in the memory.
  - **After a command the renderer can't read,** its process for that context ends. A
    fence submitted later was not reached in 10 seconds, on either kernel; by the
    library's source that depends on timing. So the test submits without a fence there,
    and waits a second for an answer in the memory. The same wait, with a limit of ten
    seconds, finds the answer of a good context. A new context works at once.
  - The memory for answers is the host's ordinary memory, and the device says to map it
    cached. The test does. Mapped uncacheable it passed too, once under KVM and once in
    the emulator, both on `weak-agent`.
  - Only the major version (1) and that the minor is at least 1 are checked; the version
    itself is not printed, since it differs between hosts.
  - `test-venus`: both kernels print the same on the plain, SMP (four cores) and SKIM
    configurations, `-cpu EPYC`, KVM and emulator. By hand once under KVM on the other
    three CPU models. It passes with AMD's cards (`weak-agent`, the dev host) and with
    NVIDIA's own driver (`bellatrix-agent`).
  - Planted, 18 bugs, all caught: 13 by the host tests, 5 by `test-venus`.
  - Not tested: `iommu_platform=on`, interrupts from this device (the root task polls),
    a device with less memory in the BAR, more than one context at a time, and a
    submission longer than 120 words, which is refused.
- Step 3, which GPU: `user/vulkan` makes an instance, lists the GPUs, and prints the
  IDs, kind and name of each. `tools/gpu-check` compares the IDs with those of the
  host's `renderD<n>` in `/sys/class/drm`, for every run of `test-venus`.
  - It passes with a Radeon RX 6500 XT (1002:743f, `weak-agent`) and a GeForce RTX 3060
    (10de:2504, `bellatrix-agent`).
  - The names and IDs differ between hosts, and are printed all the same, unlike what
    was decided above: `gpu-check` needs them. Both kernels run on one host and print
    the same, so no mask is needed.
  - A GPU of the host that Vulkan does not list is no failure: it may have no driver. A
    driver that computes on the processor is not looked for on the host.
  - The answer about a GPU has 220 words, of which the limits (135) are skipped, not
    read. That it is as long as expected is checked by the five words behind them,
    which are 0 or 1, and by the memory around it, which must not change.
  - The instance is given back only by ending the context.
  - Checked before the matrix: `weak-agent` under KVM and the emulator, Debug and
    ReleaseSafe, and the other three CPU models under KVM.
  - Planted, 17 bugs, all caught: 13 by the host tests, 5 by `test-venus`, one of them
    by both. `gpu-check` is what catches a vendor and device that are swapped.
  - Not tested: a host with several GPUs, or with a driver that computes on the
    processor; those are only in the host tests.
- Step 4, the GPU writes memory: `user/vulkan` opens the first GPU, makes a buffer with
  memory that both see, and has the GPU fill a part of it with `vkCmdFillBuffer`, twice,
  with a fence each time. All 64 KiB are compared: before the GPU is told to, and when
  the fence is reached.
  - **Memory both see** is memory of a Vulkan object: `virtio-gpu` allocates a resource
    with the object's number and maps it in the BAR. A kind of memory is chosen that the
    processor sees through its cache and that is coherent, so nothing has to be flushed.
    AMD's and NVIDIA's drivers both have one, and the device says to map it cached.
  - The wait asks for the state of Vulkan's fence until it is reached, for at most ten
    seconds. A command that waits on the host would hold up the renderer's process.
  - The renderer wants a line of its own (`ring_idx`) for each queue. Fences on the
    submissions of `virtio-gpu` could wait for the GPU by that; not used.
  - `iommu_platform=on`: by hand, both kernels on `weak-agent` under KVM, without an
    IOMMU in the machine: it passes, and the driver takes the feature that this adds.
    Behind an IOMMU it was not tried.
  - Checked before the matrix: NVIDIA under KVM; AMD (`weak-agent`) under KVM and the
    emulator, Debug and ReleaseSafe, the other three CPU models under KVM, and four
    more times in the emulator.
  - Planted, 22 bugs, 20 caught: 13 by the host tests, 7 by `test-venus`. Not caught,
    and tried on NVIDIA only: a list without the barrier that makes what was written
    ready for the processor, and not waiting for the fence. The GPU is done before zeL4
    can look, so this test does not show that the fence is needed.
  - Not tested: memory that is not cached or not coherent, a buffer larger than 64 KiB,
    the emulator with NVIDIA's driver by hand, and giving back the device's objects one
    by one: the end of the context does that, and the renderer notes it on its standard
    error.

**M17. Shaders and pictures through Venus** (planned 2026-12-25). The host's GPU runs
programs that zeL4 gives it and draws pictures, and `zig-nographicsapi` gets a backend on
zeL4 that draws its first example. More of the second part of the GPU in "Userspace,
drivers and the GPU" below. It needs no kernel change.

Not in it: a native driver (M18), speed, windows, input, and changes to
`zig-nographicsapi`.

What was tried first (2026-12-25, QEMU 11.1.3, both hosts under KVM, in a scratch copy):

- **The screen can be checked.** `screendump` says "no surface" also when a picture is
  shown, and by QEMU's source always does with this display. A VNC server beside it
  (`-vnc unix:...`) has the picture: 128 x 128 pixels, all right.
- **Showing the memory of a Vulkan object directly** (`SET_SCANOUT_BLOB`) works with
  AMD's driver. With NVIDIA's the device says ok and the screen stays black.
- **Copied by the processor** into a 2D resource of the same device, as `user/gpu` does,
  the picture arrives with both.
- **`NoGraphicsAPI.zig` compiles for zeL4 as it is,** with a file of ours in the place of
  its `vulkan.zig` and an empty `metal.zig` beside it. Only one function and one draw were
  tried, compiled and not run.

What the sources say, not tried:

- **Descriptor heaps** (`VK_EXT_descriptor_heap`), which the library's Vulkan backend
  needs, are not in `virglrenderer` 1.3.0. Upstream has them since February 2026, days
  after that release, and there is no later one.
- **`VK_KHR_device_address_commands`,** which it needs too, is in no version of Venus. So
  a backend on zeL4 has to find the buffer that an address belongs to.
- The library's triangle uses neither: no textures, no data, no copies.

Steps, each with its own commit:

1. **A compute shader.** Longer submissions (120 words are too few for a shader), a
   shader module, a pipeline, and the address of a buffer given to the shader, as the
   library does it, so without descriptors. *Check: each word of the buffer is what the
   shader has to compute from its place and from a number given with the call; a second
   call with another number changes all of them, and nothing around the part changes.*
2. **A triangle into an image.** An image, a graphics pipeline and dynamic rendering, then
   a copy into memory that zeL4 sees. *Check: the background is exact; inside the triangle
   the colours are those between its corners, within a small tolerance; the edge is where
   it has to be, within a pixel; nothing behind the picture changes.* GPUs may round
   differently, so the picture is not compared with a stored one.
3. **On the screen.** The same picture on `virtio-gpu`'s screen, by both ways above.
   *Check: a tool reads the screen through VNC, and compares it pixel for pixel with what
   zeL4 read back. The copied one has to be right on every host, the direct one with
   AMD's driver; with NVIDIA's it is reported and not required.*
4. **The library's triangle.** In two parts:
   - **First part:** a backend for the functions that the triangle example calls: device,
     pipeline, command pools, timeline semaphores, frames, render pass and draw. A root
     task makes the example's calls in the same order. Its window, its loading of files
     and its endless loop have no counterpart: the frame goes to the screen of step 3,
     the shaders are in the image, and it stops after some frames. *Check: the picture on
     the screen, as in step 3, after several frames.*
   - **Second part, to be decided after the first:** memory, copies, textures and the
     cube. It needs descriptor heaps, so a later `virglrenderer`, or a table of textures
     in their place and shaders compiled for that.

How zeL4 uses the library:

- By its public API, from a copy beside this repository (`../zig-nographicsapi`, or
  `-Dnographicsapi=`), as upstream's seL4 is. The build puts `NoGraphicsAPI.zig` and our
  backend into one generated directory. Nothing of it is in this repository, and it is
  not changed.
- The backend is `user/nographicsapi/`. What needs the library has a step of its own,
  `test-nographicsapi`: without the library the rest builds as before, and that step says
  what is missing.
- For a later move into the library: a way to choose the backend in `NoGraphicsAPI.zig`,
  which now knows two by the operating system, and a licence notice, since it is MIT and
  this is BSD-2-Clause.

Decisions proposed:

- **Shaders** are written in Slang, as the library's, with the compiled SPIR-V beside them
  in the repository. A step compares the two where `slangc` is found. So neither the
  build nor the other hosts need it.
- Steps 1 to 3 extend `user/vulkan`, `user/venus` and `test-venus`. As that,
  `test-nographicsapi` is not one of the steps every change has to pass.
- `virglrenderer` stays 1.3.0 up to and including the first part of step 4.

For the user to decide, none of it before the second part of step 4:

- **Whether to do that part at all** before a native driver, which would need none of
  Venus.
- **Which `virglrenderer`:** a commit of February 2026, just after 1.3.0, or a table of
  textures and no new library. A commit has to be built on a host that has what that
  needs, which so far only the development machine has, and `test-venus` run again.

To find out in the steps: whether both hosts' drivers offer descriptor heaps through
Venus; whether timeline semaphores work with a poll from zeL4; how large a submission may
be.

*Status: steps 1 to 3 and the first part of step 4 done (2026-12-26).*
- Step 1, a compute shader: `user/vulkan` gives the GPU a program of 206 words
  (`fillwords.slang`), which writes a number of its own into each of 2048 words, twice,
  with another number given each time. All 64 KiB are compared, as in M16.
  - The program gets the address of the buffer with the call (push constants), as
    `zig-nographicsapi` does it. For that the instance is for Vulkan 1.3, the device is
    opened with addresses of buffers, and the memory is allocated for them.
  - A submission can have 1016 words in `user/vulkan` (`gpu.GpuFor`). `user/gpu` keeps
    its 120, and its memory.
  - The compiled program is in the repository. `test-shaders` compiles it again and
    compares; `slangc` 2026.20 made it. Another version may make another one.
  - Checked before the matrix: NVIDIA (`bellatrix-agent`) under KVM; AMD (`weak-agent`)
    under KVM and the emulator, Debug and ReleaseSafe, the other three CPU models under
    KVM, and four more times in the emulator.
  - Planted, 28 bugs, 26 caught: 17 by the host tests, 8 by `test-venus`, and a changed
    byte of the compiled program by `test-shaders`. One of these,
    not waiting for the fence, only with AMD's card: with NVIDIA's the GPU is done before
    zeL4 looks. Not caught with either: a list without the barrier that makes what was
    written ready for the processor, and a layout that gives the program 8 bytes where it
    takes 12, which Vulkan forbids and both drivers let pass.
  - `test-shaders` ran on the development machine only, which has `slangc`, and is not
    part of the matrix.
  - The full matrix passes but for one failure, in ReleaseSafe under KVM
    (`bellatrix-agent`): in `test-sel4test-smp` the reference's run failed, so the results
    were not compared. The log kept is cut off and does not say why; probably the
    reference hung, as it did in 2 of 80 runs before (M9 step 1). That step alone, run
    again on the same sources, passes (130 tests agree); the rest was not run again.
  - The GPU has to have Vulkan 1.3. Whether it has addresses of buffers is not asked:
    a device without them is refused when it is opened.
  - Not tested: NVIDIA's driver in the emulator by hand, a program with textures or
    other descriptors, one that never ends, one that writes where it has no memory, and
    how large a submission the device takes (1016 words is our own limit).
- Step 2, a triangle into an image: `user/vulkan` has the GPU draw into a picture of
  128 x 64 pixels in its own memory (`triangle.slang`) and copy that into the 64 KiB
  zeL4 sees, twice, with other corners each time. All 64 KiB are compared, as in step 1.
  - **What may be there** is in `user/vulkan/triangle.zig`, in whole numbers: the
    background exactly, also its alpha, which no triangle has; in the triangle the colour
    between its corners, at most 2 of 255 off; and within an eighth of a pixel of an
    edge either of them, since Vulkan lets a GPU round corners to a sixteenth. That is
    narrower than the pixel planned, and both cards keep to it.
  - **An array in push constants** may only be read with an index that is the same for
    all corners placed together (Vulkan's "dynamically uniform", in "Push Constant
    Interface"; `VK_KHR_maintenance12` lifts it). A first `triangle.slang` used the corner's number: right
    with NVIDIA's driver, nothing drawn with AMD's. Now the corners have names there.
    Step 4 has to look at this in the library's shaders.
  - The program takes Vulkan's number of a corner. Direct3D's (`SV_VertexID`), which the
    library's triangle has, would need a feature of the device (`shaderDrawParameters`):
    `slangc` compiles it to one number less another. The library turns that feature on.
  - The picture has the bytes blue, green, red, alpha, for the screen of step 3. The
    queue now has to be one that draws and computes, which both cards have.
  - Checked before the matrix: as for step 1, but the emulator runs with AMD's card only.
  - Planted, 40 bugs, 36 caught: 22 by the host tests, 13 by `test-venus`, two of these
    with AMD's card only (not waiting for the fence, and copying from a picture that was
    not made ready for that), and a changed byte of `triangle.spv` by `test-shaders`.
    Not caught with either card: a picture not made ready to be drawn, the missing
    barrier for the processor, as in step 1, and two changes of which side of a triangle
    is its front, which show nothing as both sides are drawn (the host tests compare
    that word, but were not run with these two).
  - Not tested: other sizes and formats, pictures larger than the memory for them, depth,
    blending, several triangles, and a GPU whose kind of queue that draws is not the
    first.
  - The full matrix passes but for one failure, in Debug under KVM (`bellatrix-agent`):
    in `test-sel4test-smp-grub` zeL4's run did not finish. The log kept is cut off and does
    not say in which test. That step alone passed three times after, on the same sources
    (twice there, once on `weak-agent`); the rest was not run again. ReleaseSafe under KVM
    ran on `weak-agent`.
  - **sel4test on four cores hangs on a busy host, on both kernels.** Step 2 changes
    neither the kernel nor `libsel4`, so that run (Debug zeL4, the patched reference) was
    repeated. Runs that hung (no end after 300 s, where one takes 20 to 40 s):

    | Host | At a time | zeL4 | Reference |
    |---|---|---|---|
    | `weak-agent`, idle | 1 | 0 of 25 | 0 of 25 |
    | `weak-agent`, idle | 4 | 0 of 5 | 1 of 5 (after 900 s) |
    | `bellatrix-agent`, beside a server using 3 of 12 threads | 4 | 15 of 32 | 18 of 32 |

    They stopped in `FPU0002` (10 times on each kernel) or `MULTICORE0003` (zeL4 4 times,
    the reference 9), and once, on zeL4, in `IPC1004`. The reference was not seen to hang in
    that one, but it was in `IPC1002` and `IPC1003` before (M9 step 1). Why these tests hang
    is not known. It fits the failure in step 1's matrix too, but does not prove
    that a hang was the cause of either. A failed run now leaves its sel4test logs behind.
- Step 3, on the screen: after the context that ends with what is no command, a new one
  draws both triangles again and leaves them on two screens of the device
  (`max_outputs=2`), so that nothing depends on when they are looked at. The first triangle
  is copied by the processor into a 2D resource, the second is shown straight from the
  Vulkan memory (`SET_SCANOUT_BLOB`).
  - `qemu-check --vnc=` adds a VNC server for each screen, reads it after the markers until
    it looked the same three times in a row, half a second apart, and saves it.
    `tools/shown-check` compares each row with a number (CRC-32 of its colours) that the
    root task printed for what it read back, and each pixel with what `triangle.zig` allows.
    So "pixel for pixel" is by a number for each row, not by the pixels in the log.
  - Both screens are right with AMD's card. With NVIDIA's the copied one is right and the
    direct one black, though the device says ok, as in the trial; it is reported only.
  - **QEMU shows such memory from its start,** whatever offset or part of a larger picture
    it is told: it checks the offset, says ok and ignores it (11.1.3, `egl-headless`, AMD).
    So the second screen shows the 16 rows of memory in front of the picture too, and the
    rows are compared there as well. In step 4 a picture to be shown has to be at the start
    of its memory.
  - The numbers of the rows are the same on both kernels, in the three configurations, in
    Debug and ReleaseSafe, under KVM and in the emulator, and in three more runs, on each
    of the two cards; with AMD's also on the three other CPU models. They differ between
    the cards.
  - Planted, 27 bugs, all caught: 14 by the host tests, 13 by `test-venus` with AMD's card,
    three of these only with it, as they spoil the second screen alone (not flushed, other
    memory shown, the first screen read twice). At first
    five in the VNC reader were not: its tests were not run, as its file was not named in a
    test of `qemu-check`.
  - Not tested: a change of what a screen shows while it is looked at, a screen of
    another size than the picture, other formats, and destroying what is shown.
- Step 4, the first part, the library's triangle: `user/nographicsapi/vulkan.zig` is a
  backend with the functions that the triangle example of `zig-nographicsapi` (commit
  `1b8a157`) calls, and `user/nographicsapi/main.zig` makes the example's calls in their
  order. `test-nographicsapi` runs it on both kernels, in the configurations of
  `test-venus`: every frame is the picture it has to be, and so is the screen at the end.
  - **The library is used as it is,** by its public API, and none of its files are in this
    repository, also not its shaders compiled: the step compiles them from the library's
    source, so unlike the steps before it needs `slangc`. It says so if that or the library is
    missing; `zig build` and `zig build test` need neither.
  - Two pieces of text do come from the library, which is MIT: the function `triangle` in
    `main.zig`, which follows the example, and two small functions in `vulkan.zig`. Both files
    have its notice.
  - `DeviceDesc.window` points to a `Window` of ours (`window.zig`), which has the device
    and its memory. So the backend needs nothing global to find them, and the library's API
    no change.
  - **A frame is shown before `submitAndPresent` returns:** the backend waits until the GPU
    has drawn it, and the processor copies it to the screen, the way that is right with
    both cards. So frames never overlap, and the example's own wait for the frame before
    finds it done. To show a frame later somebody would have to be woken when the GPU is
    done, by an interrupt or in a thread; that is left for when speed matters.
  - **Timeline semaphores work with a poll,** on both cards. Each submission sets the one it
    is told to and one of the backend's, by which `waitIdle` knows when all is done: Vulkan's
    own commands for that are refused by the renderer or would hold it up.
  - What the backend does not have is `error.Unsupported`, or a panic where the API has no
    errors, or does not compile. That is: memory, data and textures for programs, depth,
    blending, culling, more than one colour target or queue, a window that changes its size.
  - `newDevice` in `user/venus` now also turns on timeline semaphores and
    `shaderDrawParameters`, for `user/vulkan` too, whose test was run again on both cards.
  - **The check** (`picture.zig`): the picture is 192 x 128, so that its slanted edges go
    through the middles of no pixels, as they would at twice as wide as high. The example's
    target is in sRGB: the colours are mixed in equal steps and then converted, and may be off by
    0.002 before and one step of 255 after that. Each frame has another colour around
    the triangle, the only change to the example's arguments, as otherwise all frames would
    be the same and one that was not drawn would not show. The last has the example's black.
    All is made and given back twice, and once more before, for what is refused.
  - Checked before the matrix: Debug and ReleaseSafe, KVM and emulator, and three more runs,
    on both cards, with AMD's (`weak-agent`) also the other three CPU models. What the root task
    prints is the same in all of these for each card. The two machines that run the tests have
    no `slangc`: in its place they had a script that hands out the shaders made on the
    development machine, by the commands of this step.
  - Planted, 43 bugs, 40 caught: 22 by the host tests, 18 by `test-nographicsapi` on each of
    both cards. One of the first was only caught after a test was added (a pixel just outside
    the triangle in the colours of its edge). Not caught: the missing barrier for the
    processor, as in the steps before; memory that is not given back to Vulkan, as the end
    of the context does that; and another first corner in `draw`, which the
    library's shader does not see, as it subtracts it (the host tests compare that word).
    Without the wait in `submitAndPresent` the picture is wrong with both cards, so here the
    test does show that the wait is needed.
  - Not tested: `waitTimeline` for something that takes long (see above), `setViewport` and
    `setScissor` as the caller's own, a format in equal steps, other than two pictures, a GPU
    that is lost, full tables of objects, `submit` with command buffers (only one without any
    is), several of them in one submission, one with more than its 512 words,
    `createDevice` failing half-way, and `getDrawableExtent`.
  - Of what was to be found out in the steps, two things are open: whether both hosts'
    drivers offer descriptor heaps through Venus (`virglrenderer` 1.3.0 does not know them, so
    that needs a later one; it matters for the second part), and how large a submission may be
    (the largest here, with a shader in it, has about 300 words; our own limit is 1016).

**Later, as wanted:** MCS, a Zig UEFI loader, virtualisation (AMD SVM,
Intel VT-x), other architectures.

**M18. The AMD card: found, started, and copying** (planned 2026-12-26). The first part of a
native driver, for AMD's RDNA2 cards: a root task finds the card, starts the processors on it
with AMD's firmware, and has it copy memory. No Vulkan and no Linux below. The card is the
Radeon RX 6500 XT (1002:743f, Navi 24, "Beige Goby" in Linux) of `weak-agent`, the machine
that boots the USB stick. It needs no kernel change.

Not in it: drawing, programs for the GPU, setting a screen's mode, clocks and fans, and
other cards. What comes after: the graphics and compute engines, a compiler from SPIR-V to
the GPU's instructions, and the display, each a milestone or more.

**QEMU has no such card.** So the steps that every change has to pass can show that the driver
finds nothing and says so, and that what it reads and builds is right by host tests, but
not that the card does what it is told. That only the machine can show, from the stick. Hence:

- What only reads comes before anything that writes to the card, and a step that writes
  is only relied on after it ran on the machine. Until then its commit and this
  file say that the check is open.
- Every wait on the card has an end. A line is printed before each thing it is told,
  so that a photo of a screen that stopped shows where, and the last line sums up.

What the sources say (Linux's `drivers/gpu/drm/amd`, read 2026-12-26; not tried):

- **Its files may be used:** the 20 looked at, with the main ones for these steps, have a
  permissive licence (MIT's terms); any other is looked at before it is used. Code that follows them keeps AMD's notice, and
  `AGENTS.md` names it. Nothing is taken from the rest of Linux, which is GPL. The
  version to follow is `v7.3`, as `weak-agent` runs 7.3.10.
- **The card describes itself:** a table in the last 64 KiB of its memory lists its parts, their
  versions and where their registers are. Linux shows it in `/sys` without
  root (`ip_discovery`), so there is something to compare with.
- **The table may be out of reach.** Under Linux all 4 GiB of the card's memory are in BAR 0,
  but Linux may have enlarged it; the firmware may leave 256 MiB, by its Resizable
  BAR setting. Then the table is read through a pair of registers, and the
  place to read is written to one of them.
- **The security processor starts everything.** It takes AMD's signed firmware: first its own
  (a boot loader on the card loads that), then by a ring of commands the rest.
- **The copy engine can't be started alone:** on this chip Linux hands over the power
  controller's firmware first and then that of all engines, and one command
  starts them together. So the last step needs nearly the whole set.

Steps, each with its own commit:

1. **Find it.** `user/amdgpu` finds the card, maps its registers and prints its
   memory's size and the table. It writes nothing to the card, but for the
   place to read if the table is out of reach. *Check: host tests with tables made for
   them, also broken ones; without the card both kernels print the same. On the machine:
   the list is Linux's, compared by a tool or by eye from the photo.*
2. **The firmware files.** A step fetches them in one fixed version, and a reader takes them
   apart. They are not in this repository. Nothing here touches the card. *Check: sums; the
   versions are those that Linux reports on `weak-agent`; broken files are refused.*
3. **What state it is in.** Still reading: whether the security processor's boot loader
   waits and its system already runs, where the card's memory is in its own addresses, and
   which part the screen shows. *Check: host tests against a model of the registers. On the
   machine: the values make sense together, and the screen is where the boot loader said.*
4. **The security processor.** The first writes: firmware into the card's memory, away from
   the screen's; its system started; the ring, and one command that changes
   nothing. *Check: the model again, in which the order of writes is compared with that of
   Linux's code. On the machine: the processor says that it runs and answers.* This is written
   after steps 1 and 3 ran on the machine.
5. **The engines.** The rest of the firmware: the power controller's, and that of the engines, which
   then have to say that they have it. *Check: as in step 4.*
6. **A copy.** The copy engine and its ring; it copies
   memory of the card, as in M16 step 4: all is compared, before and after, and what is
   around it. *Check: as in step 4, and the copy on the machine.* (Steps 5 and 6 were one in the first
   plan, to be split if it turned out too much.)

*Status: steps 1 to 3 done (written 2026-12-26, on the machine 2026-12-27); step 4 done, without the memory's training
(2026-12-27); steps 5 and 6 done (2026-12-28).*

- **On the machine** (2026-12-27, the stick with step 3's files, `weak-agent`, a Ryzen 5 3600, SKIM-window kernels): all
  eleven entries passed. `amdgpu` gave `34 parts, digest 0x7a93afd3`, the list Linux has; the table was read
  through BAR 0, which is 4096 MiB from the stick too; memory of 4080 MiB, at 0x8000000000 to 0x8100000000 in the card's
  addresses; the security processor's boot loader waits, after 0 ms; the screen shows 800x600 from the
  memory's start, 3328 bytes a line, "the same place" as the boot loader's; `ZEL4-AMDGPU-CARD-OK`. Only the last screen
  of it was photographed. sel4test: 127 passed on one core, 130 on four; `races`, `tests`, `kwindow` and `devices`
  without a failure. IPC benchmark, the two entries in the menu's order (ReleaseFast, ReleaseSafe): `call0` 2382.0
  and 2391.4 ticks, `call4` 2388.8 and 2399.1, `call10` 2654.3 and 2685.4, `yield` 764.8 and 839.1.

- Step 1: `user/amdgpu` finds the card, reads its table and lists its parts; `tools/amd-parts`
  (`zig build amd-parts`) lists them as Linux has them, in the same lines, and both print a
  digest of the list. So a photo of the last lines is enough to compare.
  - **The machine** (done, see above). From the stick, "zeL4 SKIM: amdgpu" has to end with `34 parts,
    digest 0x7a93afd3` and `ZEL4-AMDGPU-CARD-OK` on `weak-agent`. Nothing else shows that the
    card is read right. Of the later steps, 3, 4 and 5 rely on it; 2 does not.
  - **Two ways to the table.** First through BAR 0, which writes nothing to the card. If the table
    is not seen there, by the index registers: one page is mapped for writing, for the two
    registers that say which word is read, and a line says so before. Linux only uses the
    second way for the table on a real machine, so the first may fail there. The last lines
    say which it was.
  - Nothing else is written, also not to size its BARs, as `user/devices` does: the
    Resizable BAR capability says how large BAR 0 is (`Bus.resizableSize` in `user/pci`), and
    of BAR 5 the first 512 KiB are used, which its address has to be a multiple of.
  - For a photo of a run that fails: the card's configuration space and the registers that were
    read are printed before anything is made of them.
  - The table's form and checks follow Linux (`v7.3`): two sums, places inside it, versions.
    What Linux does not check, that every part lies within the table, is checked too.
  - The first 64 bytes of the card's configuration space, which Linux shows without root, are as
    the driver expects (a host test has them): BAR 0 is 64-bit memory, BAR 5 a 32-bit one.
  - **In QEMU** (`test-amdgpu`): no card; another card of AMD's (`ati-vga`), which is left alone;
    and shared memory (`ivshmem-plain`) in the place of a card, for root tasks built to take
    it: a file with a table made of Linux's list, so that mapping, reading and printing are tried
    on both kernels, behind a bridge. The registers there are only memory. With BAR 0 made to look too small
    the writes are done and nothing can come of them: that way has only host tests, with a
    model of the card.
  - The digest is of 34 parts that Linux lists for the card of `weak-agent` (graphics 10.3.5). The
    table in the tests is made from that list; the card's own bytes were not seen. A mark in the
    table for parts that are not there is printed and not in the digest, as Linux finds that
    out in other ways.
  - On the stick there is one more entry, after "devices".
  - Planted, 41 bugs, 40 caught: 32 by the host tests, 8 by `test-amdgpu` (one of each only
    after the check was made stricter). Not caught: that functions of AMD's that are
    no displays are passed over, as QEMU has none; they would be listed as another card.
  - Not tested: a real card, and of Navi 22, which the driver accepts too, nothing was seen; a table of a version from 2 on, but for host tests; two cards;
    and a card that is not at bus addresses the firmware set.
- Step 2: `tools/ref/amd-firmware.sh` fetches the card's twelve files and their licence into
  `.ref/amd-firmware`, and `user/amdgpu/firmware.zig` takes them apart into the pieces that Linux
  hands to the card one by one. It needs no memory of its own, so that the driver can use it as it
  is. `zig build test-amd-firmware` does both and compares versions, places and lengths.
  Nothing of the driver uses it yet, and nothing of it needs step 1's check.
  - **The version** is `linux-firmware` 20260810, the one `weak-agent` has installed. The four files
    first fetched to try it, and then all twelve and the licence, are byte for byte those of that
    machine, and the versions in them are those Linux reports there (`fw_version`, all of
    them). Two servers have it; a sum for each file says that it is the right one.
  - **The licence** (AMD's, `LICENSE.amdgpu`) lets anyone copy the files, as they are, if its text goes
    along. It forbids taking the programs in them apart, and has a notice on export
    laws. So: the files may be on the stick, with the licence beside them, and are not in this
    repository; only their headers, whose form Linux publishes, are read, and the tests' files
    are made up.
  - The header has a field `crc32`. It is the usual CRC of the payload in `vcn` alone; what it is
    in the others was not found, and Linux doesn't look at it. The sums above take its place.
  - Refused, where Linux looks only at a file's length: forms of the header not known here, and
    pieces that are not between the header and the file's end. Known are the forms this card's files
    have, and the older ones of `rlc`. Navi 22's files were not tried.
  - Read but perhaps never handed over: `dmcub` (the display), `vcn` (video), and `ta`'s `hdcp`, `dtm` and `rap`.
    The tables behind `smc`'s payload are left out: Linux uses them only if the board's own
    firmware names one, which steps 4 and 5 have to look at.
  - Planted, 21 bugs in the reader, 19 caught by the host tests (two after a test was added). The
    others change nothing: an offset that wraps round ends in the header, where it is refused
    as well, and no file can have more pieces than there is room for.
- Step 3: `user/amdgpu/state.zig` reads 21 registers and says what they mean; `main.zig` prints them
  all first, five to a line, then the meaning, after what step 1 prints. It writes nothing.
  - **The machine** (done, see above). From the stick, "zeL4 SKIM: amdgpu" has to say that the security
    processor's boot loader waits, where the card's memory is in the card's addresses, and
    that the screen shows the place the boot loader handed over ("that is the same place"), and
    end with `ZEL4-AMDGPU-CARD-OK`. That the register numbers are right only this shows. Steps 4 and 5
    rely on all of it.
  - **The security processor:** `waits` (bit 31 of one register, and no error from the last
    command), `runs` (another is not 0: a driver was here since the last reset, as after Linux
    and a warm restart), or `silent`, after two seconds. Each is an answer and none a failure
    here; step 4 needs `waits`. On `runs`, Linux resets the card first.
  - **The memory:** the graphics engine and the others have to agree on where it is, and it has to
    have at least the size that step 1 read. What the display has is printed only.
  - **The screen:** the card's two units that fetch pictures are looked at in turn; the first that is
    on, with a size, counts. The place is compared with the framebuffer in the bootinfo, if that is in
    this card's BAR 0. The length of a line and the size are printed and not compared.
  - Where the registers are comes from the card's table: a part and one of its bases. A register
    that would lie outside of what is mapped is refused.
  - **In QEMU** the stand-in for a card holds the values of one just started (made up, not seen on a
    card), so both kernels print the same lines there; no screen is handed over in those runs. The
    comparison with it has host tests only.
  - Planted, 23 bugs, all caught by the host tests (one after a test was corrected).
  - Not tested: a real card; Navi 22, whose display has more of those units than two; a card whose
    screen is not the first one's.
- Step 4: `user/amdgpu/psp.zig` starts the security processor, and `user/amdgpu/vbios.zig` reads what the card's BIOS
  says about its memory. Only the stick's `amdgpu` does it (`start` in `build.zig`), with AMD's
  `beige_goby_sos.bin` in it, unchanged; `zig build` alone and the other images do without the file.
  - **On the machine** (2026-12-27, from the stick, by photos): four pieces taken, each after 3 ms, the last after 27 ms;
    the ring after 20 ms; "the security processor runs, and wants 0xa00000 bytes" (what Linux is told there), no fault, and
    `ZEL4-AMDGPU-STARTED-OK`; the picture stays. That was a trial image that leaves out the training below, as the driver
    does since. With the training the screen went dark in each of three cold starts and did not come back.
  - It has to be a cold start: after Linux and a warm restart the system runs already, and then nothing is
    written. Afterwards the machine is to be switched off, before Linux uses the card.
  - **The order:** the hub to the card's memory is set as Linux does (no page tables); the memory for the firmware is
    tried, with a pattern; the memory is trained; the pieces `kdb`, `spl`, `sys` and `sos` are handed over, each by a
    zeroed MiB in the middle of the card's memory; the ring is made; and one command, Linux's first too, asks
    how much memory the rest of the firmware needs.
  - **The training** was not in the plan. The card's BIOS trains the memory in a first stage and leaves the second
    to the driver (a bit in its `firmwareinfo`); Linux does it on this card at every cold start. It overwrites the first
    32 MiB, where the screen is, so these are kept in the machine's memory and put back, also if no answer comes, and
    nothing is printed meanwhile.
  - **The training is left out on a real card.** The last line seen is the one just before it; whether it was answered, or
    the program went on, is not known, as that machine has no serial port. Stopping the units that fetch the picture
    before it, and starting them after it, did not help (the monitor then had no signal). Linux sets the
    display up anew later, which this driver does not do. The code stays, for the stand-in in QEMU and the host tests.
    What may need the training is a faster memory clock, so the driver must not ask for one: to keep in mind in
    step 5, which loads the firmware that sets the clocks.
  - **The BIOS** comes from the ACPI table `VFCT`, as in Linux on that machine. Without it, or with a form not known
    here, nothing is started. The reader was tried on the machine's own table, which is not in this repository: training
    needed, 3 MiB kept by the firmware, the training's place 0xfec00000.
  - **Unlike Linux**, the firmware is handed over in the card's memory (Linux can do that too), so what is written is
    flushed first. The hub's second-level cache and page tables are left as the BIOS had them: if a piece is not taken,
    look there first. The registers are printed before they are changed, and the fault register at the end.
  - **In QEMU** the stand-in for a card never answers: one image gives up on the training, one on the first piece, with the
    same lines on both kernels. What an answer does has host tests only, with a model that has two views of the memory,
    so that a missing flush shows, and that compares every write with the order Linux has.
  - Decided: AMD's firmware and its licence are on the stick (`boot/zel4/LICENSE.amdgpu`), and in no other place.
  - Planted, 33 bugs, 30 caught (29 by the host tests, one by `test-amdgpu`); of these, a missing restore of the first
    32 MiB only after the model was corrected. Two of the others change nothing: the ring's pages are zero already, and
    keeping nothing instead of 64 KiB gives the same place. The third waited 1 ms less for the training: if no answer
    comes, the limit is printed, not what was waited.
  - Another kind of card, such as Navi 22, needs another file: it is refused by its security processor's version (it
    has to be 11.0.13) before anything is written.
  - Not tested: the training on a real card, but for what is said above; that refusal, as the stand-in has the right version; a card whose BIOS wants no training, but for host tests; that the training
    is left out, as QEMU has no real card (step 5's image did that on the card).
- Step 5: `psp.zig` goes on: by the ring, one command each, the firmware of the power controller and of the engines is
  given to the security processor, which checks it and keeps it in memory of its own; the last command has the engines take
  theirs. The stick's `amdgpu` has eight more of AMD's files in it, unchanged.
  - **On the machine** (2026-12-28, from the stick, by a video): 15 pieces loaded, each within 10 ms and with status 0; `booted` was
    0 before and is c0000001 right after the last command, `CP_STAT` is 0; no fault on either hub; `ZEL4-AMDGPU-ENGINES-OK`,
    `failures=0`. The picture stayed all the time. A cold start, and to be switched off afterwards, as in step 4.
  - Where the pieces went: all in the memory given, but for `smc`, loaded before that, and `rlc_list_cntl`, for which
    the answer is 0. Linux doesn't look at that. `GCMC_VM_FB_OFFSET` is 0, so both addresses of that memory differ by the base only.
  - **The order is Linux's** for this card: the hub of the engines is set first, then the other one; the power controller's
    firmware is loaded; then the security processor is given its memory; then the 14 pieces, `rlc` last; and the start.
    Then `CP_STAT` has to be 0 and `RLC_RLCS_BOOTLOAD_STATUS` has to have bit 31. Linux looks at that later, after
    it has talked to the power controller, and waits 100 ms; here it is two seconds, at once.
  - **Left out:** the firmware for video and the display's processor, the programs for the security processor's system
    (`ta`), and the tables of `mec` and `mec2`, which Linux leaves out too for this card.
  - **The security processor's memory:** 0xa00000 bytes, 32 MiB before the end of the card's memory: where Linux puts it on
    this card. It is tried with a pattern first, as the memory is not trained, and is not touched afterwards.
  - **A status that is not 0** ends it for the first command and for that memory. For a piece of firmware Linux only warns,
    as some versions of the system don't write it; so it is counted and printed here, and what counts is whether the engines start.
  - **If the engines don't start** on another card, look first at: the hubs' second-level caches and page tables (Linux sets them, here they
    stay as the BIOS had them), the graphics engine's settings, which Linux writes first, and what Linux tells the power controller.
  - No clock is changed by this driver (see the training above). Whether the power controller changes one by itself is not known; the picture did not suffer.
    The screen is given five seconds before each step that may take the picture away, so that it shows which it was.
  - Planted, 22 bugs, all caught by the host tests; two (a wrong number for a piece, and a wrong order) only after a list written by
    hand was added, as the model took both from the driver's.
  - Its first matrix was stopped: QEMU had been updated to 11.2 that morning, and `test-gpu` failed with it on both kernels (M15, step 1).
    The matrix was started again with that test changed, and failed in its second long run (Debug, KVM): two comparisons of one boot of
    zeL4, for the RTC's rate in `user/tests` (M4), and the reference's `devices` with `-smp 8` on `Skylake-Server`, once. Why that
    one failed is not known: its log was lost, and 185 more boots passed. Then it was started a third time.
  - The third one, with its reruns: the Debug quick run failed first, when seven of its disk steps hung in QEMU's BIOS on a busy
    machine; those steps passed again (123 of 123), and then the whole run (1293 of 1293). In the first long run (ReleaseSafe, KVM) the reference
    hung in `devices` with `-smp 8` on EPYC, after "the device has the physical address: 0x1" (M8, upstream bug 5); `test-ref-smp`, run again,
    passed. The ReleaseSafe quick run had four timeouts, one of them zeL4's (`tests`, `-smp 4`), on a machine with a load of 65 from other
    work; run again on the other machine, all of it passed. The other four long runs passed at once.
  - Tried once in QEMU (2026-12-28), with an image for that alone: AMD's nine files are read as the stick's `amdgpu` does, all 20 pieces
    are there, none more than the MiB by which they are handed over, and 0xa00000 bytes of the stand-in's memory can be mapped and written.
  - Not tested: what an engine does with its firmware (step 6 has the first one work), and a piece that is refused, but for host tests. In QEMU the
    stand-in never gets this far.
- Step 6: `user/amdgpu/sdma.zig` starts the card's copy engine (SDMA 5.2.5) after step 5. It gets a ring in the card's memory,
  writes a word by it, and makes two copies: 1 MiB, and 0x12344 bytes that neither start nor end at a page, from inside
  the first one's source.
  - **On the machine** (2026-12-28, from the stick, by a video): the word was there after 1 ms, and so was each copy; 0 of 786432 words
    wrong after each; the ring read to its end, 192 bytes, by memory and by register; no fault; `ZEL4-AMDGPU-COPY-OK`,
    `failures=0`. The picture stayed all the time. A cold start, and to be switched off afterwards, as in step 4.
  - So the engine works with the page tables off (`GCVM_CONTEXT0_CNTL` was 007ffe80, bit 0 clear) and without a word to the power
    controller. Before this step the engine was halted (`f32_cntl` 1).
  - If the word or a copy fails, the registers are printed before the engine is stopped.
  - **What is compared:** 3 MiB, before the first copy and after each: the copies, what they were made from, and all
    around them, with a pattern that has another value in each word.
  - **The order is Linux's:** the hub's settings are written again, in case the engines' start changed them, and its cache is set up; the
    engine is reset, let go, and given its ring.
  - **Unlike Linux:** no page tables, as all is in the card's memory, which the hub reaches without; no doorbell, the
    registers say how far the ring is written, and also the place in memory where the engine may look; no time slices
    (`PHASE0_QUANTUM`), as there is one ring; and the graphics engine is not set up first.
  - **If the engine does not answer** on another card, look first at: the page tables (`GCVM_CONTEXT0_CNTL`, which Linux turns on), the fault register,
    and whether the engine has a clock without what Linux tells the power controller.
  - Planted, 24 bugs, all caught by the host tests. One mistake found by reading: the engine's status was read only after it was stopped.
  - Tried once in QEMU (2026-12-28), with an image for that alone: the area is mapped, written and compared, the stand-in's silent
    engine reported (`EngineSilent`) and stopped.
  - Not tested: an engine that fails on a real card; a ring that wraps, as 192 bytes of it are used; copies between the card's and the machine's memory.
  - Its matrix was interrupted: `weak-agent` was restarted by accident in the first emulator run. After that Linux's driver was not on
    the card, and `test-venus` failed on both kernels ("no drm render node available") until the machine had been switched off
    fully. The three emulator runs were then done again from the start, and passed; the others had passed at once.

Decisions to confirm; until then as proposed:

- **Lending the card to QEMU** (VFIO) would let every step run on the real card without the
  stick, from here, many times a day. The card is alone in its IOMMU group, so it may work;
  not tried. It needs root on `weak-agent`, its screen is dark while the card is lent, and
  `test-venus` can't run there then. The stick stays the last check, as a lent card may have
  been started by Linux before. *Proposed: yes, before step 4; steps 1 to 3 do without.*
- **Firmware on the stick:** from step 4 on the stick's files have AMD's firmware in them. They
  are not published. *Proposed: yes, after its licence was read in step 2.*
- **The stick's menu** gets one more entry at the top level, for `user/amdgpu`, with the kernel
  of the others (SKIM window, one core).
- **A screen that goes dark:** if starting the firmware disturbs the picture, nothing can be
  read. *Found out in step 4: the firmware does not, the memory's training does, so that is left out. The
  machine has no serial port.*

What to find out in the steps: how large BAR 0 is at boot (4096 MiB, seen 2026-12-27); whether the picture survives the
firmware (yes, 2026-12-28, but not the memory's training); whether the copy engine needs the page tables (GART) if all is in the card's memory (no, 2026-12-28);
and whether a card that Linux used before a warm restart differs from one just switched on.

**M19. The AMD card: programs on it** (planned 2026-12-28). The second part of the native
driver: `user/amdgpu` gives the card page tables, starts its compute engine, and has it run
programs of ours, whose results are compared word for word. Still no Vulkan and no Linux
below, the same card (M18), and no kernel change.

Not in it: drawing, setting a screen's mode, clocks and fans, interrupts from the card, the machine's
memory as seen by the card, a compiler from SPIR-V, and programs that the driver doesn't
trust. What comes after for the card: the graphics engine, the compiler and the display; but first M20 and
the rest of what a usable system needs.

M18's rules stay: QEMU has no such card, so host tests with a model of it show that what is
written is right, and only the stick shows that the card does it. A step that writes is relied on after it ran on the machine;
every wait has an end; a line is printed before each thing the card is told, and the registers before anything is stopped.

What the sources say (Linux's `amdgpu`, `v7.3`, read 2026-12-28; not tried on the card, but where it says so):

- **The files needed have MIT's terms:** `gfxhub_v2_1.c`, `gfx_v10_0.c`, `nvd.h`, `amdgpu_vm.h` and
  `amdgpu_amdkfd_gfx_v10_3.c`. Any other is looked at first.
- **Sixteen address spaces,** by number. M18's copies used number 0 with its page tables off, by the memory's own
  addresses. Linux gives 1 to 15 tables of four levels with 512 entries in each,
  for 48 bits of address. An entry has the page's address and bits to read, write and execute.
- **The copy engine can use such a space alone:** commands outside its ring are started with the number of
  the space that they work in. So page tables can be tried with an engine that is known to work, before there is another.
- **A bad address** goes to a page set aside for that, and a register says which space and which address it was, if the space is
  set up so. Linux sets that page, and without it such an access would go wherever the register happens to point.
- **The compute engine** has its firmware since M18 step 5. Its queue is described by a block in memory and by registers of the
  same names. Linux writes the registers itself for the first queue only, and has that one start the others. One queue is enough here.
- **The queue is told by a doorbell** that there is something new: a write to another range of the card (BAR 2), which is a new device
  mapping, and the card has to be told to listen there. Linux's own queues of this engine have no other way on this
  kind of card; for those of programs it also has the engine look once at a place in memory, when it starts one. That is the way out if the doorbell doesn't work.
- **Settings before the first program:** a list of some registers' values for this chip (`golden_settings_gc_10_3_5`), and
  how programs see memory (`SH_MEM_CONFIG`), for each space.

**Where the programs' machine code comes from** (tried 2026-12-28, on the development machine): from Zig as it is. Its LLVM knows
this chip as `gfx1034`, assembles for it, and compiles Zig for it (`-target amdgcn-amdhsa`, `callconv(.amdgcn_kernel)`).
Thirteen instructions in a row of a program that Linux has as numbers (`gfx_v10_0_cleaner_shader.h`) came out as the same words. So nothing is to be
installed, and no compiled file has to be in the repository. A program written in Zig can be
run on the CPU too, and that is what the card's result is compared with.

Steps, each with its own commit:

1. **Page tables.** A space of its own (number 1), whose tables lie in the card's memory, and the copy
   engine works in it. The pages of each buffer are scattered, so that a copy that ignores the tables is
   wrong. Then a page without an entry, and one that may only be read, are written to: each has to be
   reported, with its address, and nothing may change but the page set aside. After an entry is changed, the engine has to see the new one.
   *Check: host tests, in which the model walks the tables with code of its own, and the entries are compared with a list written by hand. On the
   machine: the copies, both reports, and all around them unchanged.*
2. **The compute engine's queue.** The settings, one queue, and its doorbell. The queue writes a register, then a word in memory
   through the space of step 1, then says that it is done. No program yet. *Check: the model, with the order of writes that Linux has. On the
   machine: the register, the word and the end, each printed.*
3. **A first program.** Written in assembly, a few instructions: each of 64 threads writes a number of its own.
   Then the same in Zig, with a buffer's address and a number handed to it. *Check: when building, the
   program's words are compared with a list written by hand, and what the card is told of its registers and memory with what the compiler says it needs.
   On the machine: every word, and what is around them.*
4. **Real work.** A larger program in Zig on all of the card's units: thousands of groups, memory shared in a group, and a barrier. The same
   source runs on the CPU. Whole numbers only, so that both have to be equal to the bit. Then the card draws a picture into the part of
   its memory that the screen shows. The kernel's console writes there too, so the picture comes last and stays for some seconds.
   *Check: host tests of that source. On the machine: all words equal; how many units took part; the time of both, printed but not
   compared; the picture's words, compared in memory of its own before it is shown; and the picture, by a video.*

*Status: done (2026-12-28 to 2026-12-30), steps 1 to 4.*

- Step 1: `user/amdgpu/paging.zig` gives the card a space of its own (number 1), with tables of four levels in the card's
  memory, and the copy engine works in it, right after M18 step 6's copies and before it is stopped. `sdma.zig` got what that needs: commands
  in a space, and a start from new.
  - **On the machine (2026-12-28, one boot):** `ZEL4-AMDGPU-PAGES-OK` and `failures=0`. The commands that do nothing, the four copies and the two
    refused writes each took 1 ms at most, 0 of 786432 words were wrong after each copy, and nothing changed in the spare page. The card
    reported 00141a50 at 0x123440120000 (no page) and 00141a40 at 0x123440110000 (only for reading), the addresses written to, both in space 1 and as
    writes, with the fault interrupts off; the engine went on by itself after both. The picture stayed.
  - **What is done:** first commands that do nothing, so that a card that does not get to them by the tables is told from one that does not
    copy. Then 1 MiB copied from 256 pages to 256 others, all scattered over 3 MiB, and 0x12344 bytes that neither start nor end at
    a page; both ranges go over the end of a table, one of the third level, the other of the second. Then a page to an address that
    is moved to another page and copied to again. Then a write where no page is, and one to a page that is only for
    reading. After each, all 3 MiB are compared.
  - **What goes wrong stays in the card's memory.** Linux has an access without a page go to one in the machine's memory
    (`ENABLE_DEFAULT_PAGE_OUT_TO_SYSTEM_MEMORY`), and M18 step 6 sets that bit too, without a page for it. Here the bit
    is cleared first, and a spare page of the card's takes it.
  - **A fault is read from the registers,** as nobody takes the card's interrupts. If nothing is reported, it is tried once more with the space's
    fault interrupts on, as Linux has them; they are off again for the next fault. If the engine does not get over a fault, it is reset. The output says which it was.
  - Pages may be read, written and executed, as Linux has its own, but for the one that is only for reading.
  - A mistake found by a planted bug: when the engine was started again, its ring was set up while it was on, as a reset does not
    switch it off. Now it is stopped first.
  - Planted, 39 bugs in `paging.zig` and `sdma.zig`, each caught by the host tests of the final source; three of them only after the model was made
    stricter (a wrong copy, an old idea of how far the ring is written, and tables that the card does not have yet).
  - Tried once in QEMU (2026-12-28), with an image for that alone: the area is mapped, the tables are written, and all is compared. That
    was before the commands that do nothing were added; nothing in QEMU answers them.
  - Not tested: on the card, the ways out for when something goes wrong (the fault interrupts, the reset of the engine), as nothing did; more than one space; larger pages; pages in the machine's memory.
  - The matrix (2026-12-29, on `weak-agent`): everything passed but one part of the long run in Debug under KVM: in `test-sel4test-iommu` the reference
    kernel's own sel4test hung in `DOMAINS0005`, with no failed test before it, until its limit of 300 s. That step was run once more, alone, on the same
    sources, and passed (27 of 27). The emulator runs were cut off by a restart of the machine during the first one, and all three were started again from the beginning.
- Step 2: `user/amdgpu/compute.zig` gives the compute engine Linux's settings and two queues, after step 1, whose space stays on for it
  (`paging.zig`: `keep`, `Space`, `close`). `main.zig` maps the first page of BAR 2 when a doorbell is rung first.
  - **On the machine (2026-12-30, one boot of step 4's image, which has the checks of steps 2 to 4):** `ZEL4-AMDGPU-QUEUE-OK` and `failures=0`, as the user saw it. Nothing was filmed, so
    the figures it printed (times, registers, counts) are not known.
  - **Two queues instead of one.** The driver's works by the memory's own addresses: it writes a register, a word, and that it is
    done. The programs' has all of its addresses, those of its ring too, go by the page tables of space 1, as step 3 needs it; it writes a word and that it is
    done, twice. One is tried even if the other does nothing, so that one boot tells more.
  - **They are loaded as Linux's part for programs (`amdkfd`) does it** when the firmware does not give out queues: `hqd_load_v10_3`. All that a queue's
    block holds is a constant there; the other way (`gfx_v10_0_kiq_init_register`) starts from what the registers hold, which no host test can know.
  - **`gfx_v10_0.c` takes its registers' numbers from `gc_10_1_0`,** also for this card, with its own names (`_Sienna_Cichlid`) for those that moved. Of
    those used here three differ from `gc_10_3_0` (`CP_MEC_CNTL`, `RLC_CP_SCHEDULERS`, `GCR_GENERAL_CNTL`), and two are only in the older one.
  - **If the doorbell does nothing,** the engine is told to look at the queue's position in memory once, and then the position is written
    to the register. The output says by which of these it found out, and what the queue's registers held.
  - Left out of what Linux does there: the interrupts, the remapping of registers for drawing, and the state that is kept for the card's
    sleep, as nobody sends it to sleep.
  - The settings and all 196 registers written are compared with a list made from Linux's headers and its own table, apart from this source.
  - Planted: 99 bugs in `compute.zig` and `paging.zig`, each caught by the host tests; wrong masks of the settings only after the model's registers
    started at the opposite of what they get.
  - Not tested: on the card, the ways out for when something goes wrong; a ring that goes round its end; more than one queue at work at a time.
- Step 3: `user/amdgpu/program.zig` has the card run two programs, from the programs' queue of step 2 and in its space. They are in
  `user/amdgpu/programs`: `first.s`, four instructions in assembly, and `numbers.zig`. `build.zig` compiles both with Zig's own LLVM, for `gfx1034`.
  - **On the machine (2026-12-30, one boot of step 4's image, which has the checks of steps 2 to 4):** `ZEL4-AMDGPU-PROGRAM-OK` and `failures=0`, as the user saw it. Nothing was filmed, so
    the figures it printed (times, registers, counts) are not known.
  - **The first reads no memory:** it gets its buffer's address in two registers, and each of 64 threads writes one word. So if it works
    and the second does not, reading its arguments is what to look at.
  - **The second in Zig:** a buffer's address and a number, by a page of arguments. Four groups of 64 threads each, not one as planned, so
    that the group's number counts too. What they write goes over the end of a page, to one that lies before it in the card's memory.
  - **What the card is told of a program** (how many registers, what is in them at the start) is read from the compiler's object file, and
    a program is refused that wants more than the driver gives: memory of its own or of its group, other values, or places left to fill in.
  - **What is compared:** all of the step's 1 MiB before and after each program, the instructions and arguments too.
  - **Pages:** instructions can't be written, arguments only read; between them is no page, so that a program that runs on is reported.
  - **If a program does not end,** the output has the fault and its address, and what threads are found, with the instruction they are at. The
    queue is then ended with Linux's word for stopping threads (`RESET_WAVES`), not that for waiting. How units are numbered there is
    not in Linux's source, so all 64 numbers that there may be are asked.
  - **From Linux** come the packets, their order and the registers. It runs programs itself on older cards, to clear registers
    (`gfx_v9_0.c`). That file and `navi10_enum.h` were not on the list above; both have MIT's terms.
  - **AMD's manual of the instructions was not used:** its first page is an agreement that a reader accepts by using it, which is for the
    user to decide. The first program's words were put together by hand from their fields, and then the assembler made the same. So this
    is a check of the assembler by what is generally known of these fields, not by the manual.
  - Planted: 84 bugs in `program.zig`, `compute.zig` and `first.s`, each caught on the final source: 83 by a host test, one by an assertion of the driver's. Eight were missed at first; the tests were made
    stricter for seven, and one check was taken out, as another does the same.
  - Tried once in QEMU (2026-12-29), with an image for that alone: the pages are mapped by the real tables, the memory is written and compared, and as the
    stand-in never answers, `ProgramStays` is reported with all that is printed for it.
  - Not tested: on the card, the ways out for when something goes wrong; programs with memory of their own or of their group; more than one at a time; 64 threads at once instead of 32.
  - The matrix (2026-12-30, on `weak-agent`) had two hangs of the reference kernel, none of zeL4. ReleaseSafe, KVM: `devices` in `test-ref-smp` (Skylake-Server, `-smp 8`) stopped after
    "an interrupt before the next child has it", probably upstream bug 5 again (M8), which is not shown; the step passed when run again (145 of 145). Debug, KVM: its own sel4test
    with the console (`test-fbcon-ref-grub`) stopped in `DOMAINS0005`, as in step 1's matrix, with no failed test before it; the step passed when run again. All else passed at once.
- Step 4: `user/amdgpu/work.zig` has the card do work on all of its units, and draw a picture on the screen, after step 3's programs and from the same
  queue. The programs are `mix.zig` and `picture.zig` in `user/amdgpu/programs`; the CPU runs the same source.
  - **On the machine (2026-12-30, one boot of step 4's image, which has the checks of steps 2 to 4):** `ZEL4-AMDGPU-WORK-OK` and `failures=0`, as the user saw it, and the picture was on the screen for its ten seconds. Nothing was filmed, so
    the figures it printed are not known. Still open: how many units took part, the times of the card and the CPU, and the video that was planned.
  - **The work:** 4096 groups of 64 threads. Each thread makes a number in 1000 rounds; then the group mixes them in six stages, each by 512 bytes
    that the group shares and a barrier, after which each number depends on all 64. So a missing barrier or memory that is not shared is
    wrong in the result. All 262144 words are compared with the CPU's, and the output has the time of both.
  - **How many units took part:** each group writes the register that says where it runs (`HW_ID1`, its fields from Linux's `gc_10_3_0`), and
    the different ones are counted: pairs of units, and the four parts of each. Printed, not compared; that each group wrote something is.
  - **The group's memory** is for the driver to ask for, in blocks of 512 bytes (LLVM's "User Guide for AMDGPU Backend"); the compiler leaves that place empty.
  - **The picture** is the Mandelbrot set in a white frame, in whole numbers, as large as the screen, but at most 1920x1200. It is drawn twice: into
    memory of its own, where all is compared, and, only if that is right, onto the screen, where it is compared too. Then nothing is printed for
    ten seconds, as the console would write over it, and then the step's own memory is compared once more. Without a usable screen of the card's, the second is left out, and the output says so.
  - `paging.zig` has room for 32 tables, not 16, so its commands and spare page moved.
  - A mistake that the model found: the size of the group's memory was put into the wrong bits, for want of brackets.
  - Zig can't write a program's listing and its object in one go: LLVM then fails with "Cannot select: intrinsic %llvm.amdgcn.if". One at a time is fine.
  - Planted: 71 bugs in `work.zig`, `program.zig` and the two programs, all but one caught by the host tests or by an assertion, four only after the tests were made
    stricter; and step 3's 84 again, as the start of a program moved in `program.zig`. The one that is missed has all stages write to the same half of the
    group's memory: that part of `mix.zig` runs on the card only.
  - The host tests can't show that the card's code does what the CPU's does: both come from one source, but the model runs the CPU's.
    They compare the CPU's with numbers made by another program in another language, and count the barriers in the card's code.
  - Tried once in QEMU (2026-12-29), with an image for that alone: once with the card's screen (800x600 from the memory's start, 3328 bytes a line), once
    with one of 3840x2160. The pages are mapped by the real tables, the CPU does its part (435 ms), and all is written and compared. As the stand-in never answers, `ProgramStays` is reported for each. It has only 96 MiB, so the check that all fits was left out there.
  - Not tested: on the card, the ways out for when something goes wrong; a screen larger than the picture; a screen with other than 32 bits a point (refused).

Risks:

- **A program that never ends** can't be stopped by the driver yet: the card is switched off with the machine. So each one has a fixed number of rounds, and its wait ends
  with a report.
- **Clocks and fans** are as the card has them after its firmware was loaded; nobody asks for more, and Linux's talk with the
  power controller is left out. Programs run for less than a second each.
- **Step 1 may show nothing on a bad address,** if the engine stops there instead of going on. Then that check comes last, and the engine
  is reset after it, as M18 step 6 does at its start.

Decided by the user (2026-12-28):

- **Zig, not Slang,** for the programs, but for the first few instructions of step 3 in assembly. Slang's output is SPIR-V, for
  which a compiler to the card's instructions is needed, a milestone of its own.
- **A picture by the card,** at the end of step 4, after the comparison.

To confirm; until then as proposed:

- **The card lent to QEMU** (VFIO, see M18) would save a boot from the stick for each try. Nothing in this plan needs
  it. *Proposed: only if step 2 takes more than a few boots.*

What to find out in the steps: whether an engine goes on after a bad address; whether the compute engine works
without the power controller being told anything, as the copy engine does; and how many of the card's units are on.

**M20. A USB keyboard** (planned 2026-12-30). A program on zeL4 reads what is typed on a USB
keyboard, on the real machine too, and shows it on the screen. It is the first milestone
towards a system that can be used, not only tested. The order from here, decided 2026-12-30: this;
a core system that starts the drivers as services; partitions and a file system on NVMe; a console with a shell that
starts programs from disk, which is the first usable version. After that TCP/IP and the AMD card's graphics engine.

Not in it: hubs (the keyboard has to be in one of the machine's own ports), devices of USB 3's speeds,
mice, disks and sound, any keyboard layout but the US one, a keyboard's lights, power management, and a shell.

What is known:

- **The target is `weak-agent`'s keyboard** (HP, 0d62:3f41): in a port of the CPU's controller (1022:149c at 0a:00.3, MSI-X), low speed (1.5 Mb/s),
  8 bytes for endpoint 0. It has two interfaces; the first is a boot keyboard, whose reports have a fixed form, by endpoint 0x81: 8 bytes, every
  10 ms. The chipset has a second controller (1022:43ee at 02:00.0), with a Bluetooth radio on it.
- QEMU has a controller of this kind (`qemu-xhci`) and a keyboard (`usb-kbd`), at 12 Mb/s or 480 Mb/s, **not at low speed**. That is for the host tests,
  with the descriptors of the real keyboard, and for the stick.
- Not known, as it takes root there: the size of the real controllers' contexts (32 or 64 bytes), how many pages they want for themselves, and
  what the firmware does with them. Step 1's stick entry prints it.
- **Sources:** FreeBSD's `sys/dev/usb/controller/xhci.c`, `xhci.h`, `xhcireg.h` and `sys/dev/hid/hkbd.c` (BSD-2-Clause), with their notices
  in the files that follow them; for step 2 also `usb.h`, `usbhid.h`, `usb_hub.c`, `usb_device.c`, `usb_request.c` and `usb_parse.c` of `sys/dev/usb` (all BSD-2-Clause, release 14.2). Linux's drivers are GPL-2.0 and are not looked at. Intel's specification is under an agreement for whoever adopts it, and is not used.

Steps, each with its own commit:

1. **The controller, started** (`user/xhci`). It is taken over from the firmware, stopped and reset, gets its contexts, its scratch pages, a ring for
   commands and one for events, and answers commands that do nothing, more than the ring holds. Then its ports are listed: which have a device, and its speed.
   A new root task, `user/keyboard`, does it, and is on the stick from here on. *Check: both kernels print the same, on all configurations and CPU models of
   `test-disk`. Host tests with a model of a controller: contexts of both sizes, a firmware that does not let go, a reset that does not end,
   events that make no sense. On the machine: both controllers answer, and the keyboard's port says low speed.*
2. **The keyboard, found.** The port is reset, the device gets a slot and an address, its descriptors are read by control transfers, and
   the first interface that is a boot keyboard is set up with its endpoint. A device that is something else is asked for its descriptors and then left
   alone. *Check: in QEMU a keyboard at both speeds, one beside a mouse and a disk, and none. Host tests: the real keyboard's descriptors, and
   ones that are cut off, too long, or go round in a circle; a device that stalls. On the machine: the HP keyboard.*
3. **Keys.** Reports come by interrupt (MSI-X). Keys pressed and let go, shift and the other modifiers, several at once, the report that says "too many", and
   repetition while a key is held. `qemu-check` learns to press keys: the guest prints that it is ready for one, the tool sends it, the guest prints what it
   got, and so on. The keys go by QMP, a socket of its own, so that nothing of it is in the output that is compared. *Check: all keys of the layout, with and without
   shift, on both kernels. Host tests of the reports. On the machine: a line that the user is asked to type.*
4. **The driver in a process of its own, and a line to type on.** The child has the registers, its interrupt and its DMA buffers, and sends keys to a client, which has
   none of these and lets the user edit a line: characters, backspace, enter, shown on the screen and the serial line. *Check: the client gets each key once and in
   order; the driver is stopped while a key is held, a second one starts on the same controller, and the client goes on. With an IOMMU, a transfer to where the driver may
   not write arrives nowhere. On the machine: some lines, typed and corrected.*

*Status: step 1 done (2026-12-31).*

**Step 1, the controllers** (`user/xhci`: `ring.zig`, `xhci.zig`; the root task `user/keyboard`; `test-keyboard`):

- Each controller of the machine is taken over, stopped, reset, started, given 1200 commands that do nothing (one at a time, and 30 at once), asked for its ports,
  and stopped and reset again. It is no bus master before the reset, unless the firmware left it so, nor after the end.
- What it says of itself is checked before use: registers behind the BAR's end, no ports, no slots, and lists that lead out of the registers are errors. More than 256 pages for itself are refused, as in FreeBSD.
- **The firmware's part is only its semaphore.** FreeBSD does no more for this kind of controller; the plan said that its interrupts are switched off too, which was wrong. If the firmware
  still has the controller after five seconds, it is reset all the same, and the output says so.
- Commands are polled for; interrupts come with step 3.
- **In QEMU** (`qemu-xhci`, `nec-usb-xhci`): contexts of 32 bytes, no pages for itself, no firmware semaphore. Devices of 12 Mb/s, 480 Mb/s and 5 Gb/s are seen as such. Behind both kinds of IOMMU it does the same.
  On the stick's tree OVMF has started the controller, for its keyboard, and leaves it on: it can be taken over from that.
- **Host tests** (`model.zig`) have what QEMU has not: contexts of 64 bytes, up to 256 pages for itself, 32-bit addresses, a firmware that lets go late or never, a controller that does not stop, reset, start or answer, vanishes, fails,
  answers for another command, or sends events without an end.
- Planted, one at a time: 20 bugs in the rings, the start and the handover, for the host tests. They caught 19 at once. A reset that is not waited for to its end was missed, as the model was ready at the moment the reset's bit
  went out; now it is ready two milliseconds later, and that is caught too. And three that only `test-keyboard` can see: the speed read one bit off, memory that the IOMMU lets the controller only read, and a controller that is
  not made bus master. The last was missed at first, because QEMU's firmware leaves it one; the driver now switches that off after the reset, until the controller has its memory.
- **On the machine** (2026-12-31, `weak-agent`, "zeL4 SKIM: keyboard"): both controllers started, did all 1200 commands each and stopped again; no failures.
  - The CPU's (1022:149c at 0a:00.3): xHCI 1.1, 8 ports, 64 slots, 8 interrupters, 1 MiB of registers, **contexts of 64 bytes**, addresses of 64 bits, 2 pages for itself. The firmware did not have it.
  - **The keyboard's port says 1.5 Mb/s before it is reset** (port 2, `00020ae1`: connected, not enabled). Port 8 has a device at 5 Gb/s, enabled (`002a1203`).
  - The chipset's (the first one listed): a device in port 8 that has no speed yet (`000202e1`), so a speed can be missing until the port is reset; step 2 has to read it after that.
  - Not seen: the chipset's controller's own data (contexts, pages, the firmware), as the console had written over that page before the photograph.
- **The matrix** (2026-12-31) passes under KVM and the emulator, in Debug and ReleaseSafe, with these reruns:
  - KVM, ReleaseSafe: `test-bootlog-skim`, `test-gpu` and `test-keyboard` had been run in one build with `install`, which changes the path of the root tasks on the way, and the kernels print that path.
    Run without it, they pass. `install` has to be a build of its own.
  - Emulator, Debug: `devices` was too slow in `test-ref-iommu` and `test-amd-iommu`: its parent has 90 ms to stop `edu`'s driver and make the device a bus master again, as the transfer takes 100 ms. Five boots
    missed that on a busy machine (two of them the reference's), and two in a first rerun (one of them the reference's), with a load of 27 on 16 threads at its end. A second rerun, with a load of 2.7 (median), passed. Nothing else failed in them.
- Not tested: a controller with ports that are switched off (the model only), one that has only 32 address bits, and more than one PCI bus with controllers on it, but on the machine.

*Status: step 2 done (2026-12-31).*

**Step 2, the keyboard, found** (`user/xhci`: `usb.zig`, `device.zig`):

- Each device in a port is asked for its descriptors, after its port was reset; the first boot keyboard gets its configuration, its endpoint, reports of the fixed form, and is told to send them only when something changes.
  All others are forgotten again. A device is tried twice, half a second apart, as FreeBSD does.
- **The speed is read after the reset.** Before it, the machine's Bluetooth radio says none, and QEMU's devices of 480 Mb/s say so already.
- **Devices of 5 Gb/s and more are left alone,** not even asked, as the plan has none of USB 3's speeds. On the machine that is the stick.
- Pauses: 50 ms after a reset (FreeBSD: 10), 10 ms after the address (as FreeBSD).
- The interval is a power of two of 125 us, the longest that is not longer than what the keyboard asks for: 8 ms for 10.
- A controller that does not answer a command, or does not give a slot back, may still write to the device's memory. It gets no more devices.
- The output ends with a few lines for each controller and the keyboard, so that one photograph has all of it.
- **In QEMU:** a keyboard at 12 Mb/s and at 480 Mb/s, two of them, beside a mouse, a tablet, a hub, a card reader (packets of 64 bytes at 12 Mb/s, which the controller has to be told) and a disk at both speeds.
- **Host tests:** the machine's own keyboard, with the descriptors its Linux has, at 1.5 Mb/s, with contexts of both sizes. The model refuses an address or a request that comes before the pauses the standard asks for, contexts at the
  wrong place, a wrong speed, port or packet size. Devices that stall, do not answer, take no address at first or ever, are pulled out during the reset, and have descriptors that are cut off, too long or go round in a circle.
- Planted, one at a time: 38 bugs, for the host tests. 37 are caught, five of them only after the tests got what they lacked; the last costs a second and nothing else (a command to a controller that is known not to answer).
  One gap was the driver's: a controller that did not answer the first command for a device was asked again.
- **On the machine** (2026-12-31, `weak-agent`, one boot, photographed): failures=0. The keyboard is found in port 2 of 0a:00.3 and set up: 0d62:3f41, 1.5 Mb/s, 8 bytes for endpoint 0, 59 bytes of descriptors, interfaces 03.01.01 and
  03.00.00, endpoint 81 of 8 bytes, every 8 ms. The stick's port was left alone. The chipset's controller (1022:43ee) has contexts of 32 bytes and wants 31 pages for itself; so the machine has both sizes.
  Its radio was asked too, as nothing failed, but what it said was no longer on the screen.
- **The matrix** (2026-12-31) passes under KVM and the emulator, in Debug and ReleaseSafe, with one rerun:
  - Emulator, ReleaseSafe: **zeL4 failed `MULTICORE0002`** of sel4test once, in `test-usb` (the SKIM window on four cores, QEMU with 12 CPUs): a thread moved to another core had not counted in 10 ms. The reference passed it,
    and so did zeL4's other four-core boots. `test-usb`, run once more by itself, passed.
  - **That failure is not explained**, like the one of `MULTICORE0005` in M9's step 1, which gives a moved thread 10 ms too. The machine was busy (an encoder on nine of 16 threads, a load of 28 at the end), so the time may have been too short;
    but the same boot, repeated four times on each kernel with a load of 54 to 69, passed that test every time, so this is not shown. It is too few to rule out a rare bug of zeL4's. This step changes nothing in the kernel, `libsel4` or
    sel4test. One of the reference's four boots hung in `MULTICORE0003`, after that test.
  - A first pair of KVM runs was thrown away: Debug and ReleaseSafe had been built at once with one cache, and wrote over each other's logs. They need a `--cache-dir` each.
- Not tested: a device that needs the second try, but in the model; a keyboard behind a hub (not planned); two keyboards on two controllers.

*Status: step 3 done (2026-12-31), with two things open on the machine, see there.*

**Step 3, the keys** (`user/xhci/keys.zig`; the reports in `device.zig`, interrupts in `xhci.zig`; `tools/qemu-check/keys.zig`):

- The keyboard has eight transfers waiting, each with a buffer of its own, and each report is copied once before it is looked at. An endpoint that stops with an error is started again, up to three times in a row; then it is an error.
- **Interrupts:** by MSI-X, the first entry, or by MSI if there is none. The first one is for a command, on every controller, so the output tells an interrupt that does not come from a keyboard that says nothing.
  If none comes for a second, the driver looks all the same: the keys go on, and the reports found that way are counted and are a failure.
- **What is told** is FreeBSD's order: keys up, modifiers up, modifiers down, keys down. A report that says "too many" changes nothing. A key is repeated after 500 ms, every 33 ms; the last one pressed, until it is let go.
  Caps lock counts for letters only; the block of numbers gives numbers always; ctrl gives the letters' control characters; with alt or the logo key there is no character.
- **`qemu-check --keys`** presses keys by QMP each time the guest asks, and has its own list of what has to come of each: two kernels with the same driver would agree on a wrong key.
  209 times: every key without and with shift (left and right in turn), the other modifiers, caps lock, six keys at once and seven. QEMU presses the keyboard that was made last.
- Repetition is never in output that is compared: how long a key is down in QEMU is the host's business. The host tests have a clock of their own, and the stick's entry has a key held until it was told eleven times.
- **Host tests:** any bytes as reports; more reports than wait for them; events for others; reports that stop at each place of the ring. The model gives no new interrupt while one is pending, and blames a doorbell before its entry.
- Planted: 52 bugs for the host tests, 51 caught, three only after the model or a test was made stricter; the last was a line that did nothing, now gone. And two in QEMU: `&` and `*` changed places, which only the tool's list shows, and
  the interrupt left masked, which also found a mistake of the driver's: a report found without an interrupt was written over by the next.
- **On the machine** (2026-12-31, `weak-agent`, one boot, photographed): **the line was typed and is right**, on the first keyboard (0d62:3f41, 1.5 Mb/s), now in port 12 of the chipset's controller (02:00.0). 57 reports by 57 interrupts, none
  found without one, none too short; the held key was told again 11 times, first after 500 ms, ten in 330 ms. The processor's controller interrupts by MSI-X, entry 0 of 8, and its command came by interrupt too.
- **Open, from that boot: failures=1.** `port 4: error.Gone` on the processor's controller (0a:00.3): a device of 12 Mb/s was no longer there after its port was reset, twice. **Most likely it is the stick:** besides the keyboard and the
  receiver nothing else is plugged in; port 8, where the stick is at 5 Gb/s, was not in the list of ports with a device (2 and 4), but had one by the time it was its turn. A socket for USB 3 is two ports, one for each kind of speed, and
  4 and 8 are such a pair if the controller has four of each. So the stick came as a slow device first, and changed over after the 300 ms without a change that the driver waits for. Not shown yet. To do: a device that has left its
  port is no failure, and the ports are looked at again.
- **Open: in a USB 3.0 port the keyboard did not work,** says the user: the line was asked for, and nothing appeared. In a USB 2.0 one it works. There is no photograph of the first. Most likely the wireless receiver (046d:c52b, in port 2 of 0a:00.3) was found first: it says it is a boot
  keyboard too, and each controller has only its first keyboard set up, and the line is asked for on the first of those alone. Not shown yet. To do: listen to every keyboard.
- **The matrix** (2026-12-31) passes under KVM and the emulator, in Debug and ReleaseSafe, with these reruns, each of one step by itself, once:
  - The reference's four-core sel4test hung twice: with KVM, ReleaseSafe, in `MULTICORE0003` (`test-sel4test-smp-pit-grub`), and under the emulator, ReleaseSafe, in `IPC1002` with the SKIM window (`test-sel4test-skim`).
  - Emulator, Debug: the reference hung once in `devices` (`test-ref-smp`, EPYC-Rome), in the part about DMA memory.
  - Emulator, Debug: **`devices` was too slow again**, in four boots, three of them zeL4's (`test-bootlog-smp` with 2 and 8 cores, `test-pci`) and one the reference's (`test-ref-smp`, Skylake-Server), with a load of 20 and more. In all four
    the device was not a bus master again within 90 ms. In three of them (two of zeL4's) the next check failed as well: the device had written none of the 8 bytes. That fits a transfer that ended before the device was a bus master again. All
    of it passed in the reruns, with a load of 19 to 20, so the load is the likely cause but is not shown to be.
  - The emulator's ReleaseSafe run was started twice: `../seL4` was gone during the first. It was cloned again, at the same commit; the reference kernels built from it are the same, byte for byte.
- Not tested: MSI on a machine without MSI-X (*in QEMU since step 4*), and an endpoint that stops with an error, but in the model.

**After step 3, two fixes** for what was open on the machine (`user/xhci/keyboards.zig`, `user/keyboard`):

- **Every keyboard is listened to,** up to four of each controller, and the controllers (up to four) all work until the end. Before, a keyboard that was not the first one found was not heard. Step 3's program shows that in QEMU, with
  the other keyboard on the same controller and on another one: it asks for the line, and nothing appears, as on the machine.
  - While one keyboard's endpoint is started again, the controller is asked for other things, and threw away the reports of the others that came meanwhile. Now they are kept, in order, and no others.
  - A keyboard that is pulled out or fails lets go of its keys, and the others go on.
- **A device that has left its port is no failure,** if the port is empty then, and the ports are looked at again until nothing new turns up, six times at most. That is for a device of USB 3, which may come in the port for the slower
  speeds and leave it when that one is reset. One that fails and is still there is a failure, as before.
- The last lines on the stick say how many reports came from each keyboard.
- **In QEMU** the keyboard that is pressed is the last one found, of two on one controller and on two controllers; on the stick's entry, of three on two. **Host tests:** a stick that changes its port at five moments, devices that come
  and go; four keyboards at once, of which one stops with an error at each place of its ring while the others send more than waits for it, one is pulled out and one fails for good.
- Planted: 29 bugs for the host tests; all are caught, three of them only after gaps in the tests were closed.
- Not tested: a device that changes its port in QEMU, which has no such thing; more than four keyboards or controllers; a keyboard that is plugged in after the search is not found.
- The matrix (KVM and emulator, Debug and ReleaseSafe) passes, without a rerun.
- **Open: the machine.** The stick with both fixes has run in QEMU only. To see there: the keyboard in the port where it was not heard, with the receiver plugged in, and `failures=0`.

*Status: step 4 done (2026-12-31), but for the boot on the machine, which is open.*

**Step 4, processes, and lines** (`user/keyboard`: `main.zig` the parent, `driver.zig`, `client.zig`, `protocol.zig`, `line.zig`, `common.zig`):

- **A driver process for each controller, and one client.** All of what steps 1 to 3 did is done by these processes now, and there is no second way: the 209 times keys of step 3 are told by the client.
  - **The parent** finds the controllers, takes them from the firmware, resets them (also after a driver), and sets up their interrupts and memory. It knows no keys.
  - **A driver** gets the pages of registers that it needs and no others (3 of 4 in QEMU), its interrupt, its memory, and the right to send to the client. It has no caps of memory, and never the page with the MSI-X table: a controller
    that has both in one page is refused, and the output says where the table is.
  - **The client** has the endpoint that the keys come to. What a driver sends is checked: a message that is none, or a key that goes down twice or up without having been down, is counted and is a failure.
- **A driver sends, and waits until the client takes it.** With one endpoint for all drivers the client hears every keyboard; no key is lost or told twice, and a slow client holds up the keyboards, and no memory fills up. A call from the
  client, as for a disk, would wait for one driver while another has the key.
- **A driver's first message says that none of its keys are down.** So the client lets go of a key whose driver was stopped while it was held, and needs nobody else to tell it. Until there is another driver, the key stays down.
- **A driver sleeps until its interrupt,** and looks at the time only while a key is down, for the repetition, yielding in between: it has its client's priority. Step 3's look once a second for a lost interrupt is gone; a lost one now
  means a key that does not come, which the checks see. The client, which gives up after a time, does not sleep either: there is no service for time yet.
- **Backspace** shows the line again on the next one: the kernel's console can't go back, nor can the reference's.
- **In QEMU:** every key; a line with a mistake that is put right; a key that is held until it was told eleven times; then its driver is stopped and its controller reset, another one starts and finds the same keyboards, one key is let go, and
  another line comes. Each first driver also has the keyboard's descriptor written to a page of the parent's: its 18 bytes arrive without an IOMMU, and none of them with one (`intel-iommu`, `amd-iommu`).
  Afterwards no page, no registers and no requester ID are still in use. One of the controllers has no MSI-X now, which step 3 had not tested: it interrupts by MSI.
- The replacement alone, 20 boots on each kernel under the emulator, eight at a time: all pass.
- **Host tests** (`line.zig`): the message of a key, and words that can't be one; which keys are down when a driver goes; the line.
- Planted: 21 bugs, each in QEMU with an IOMMU and without. 19 are caught, among them a second driver without a reset, a key told twice, lost or out of order, a first message that is not sent or changes nothing, and a transfer that an IOMMU
  lets through. Two change nothing there: a driver that does not yield (the kernel's timer does it), and an interrupt that is not acknowledged (with MSI the controller does that itself; the host tests' model sees it).
- A mistake found on the way: the parent's stack of 64 KiB was too small to start a driver from that deep, and ran over into the variable below it. It has 1 MiB, like other root tasks. Nothing watches the end of a stack (`user/rt`).
- Not tested: a driver that can't be started, for want of memory or slots (what it had by then is not taken back); one that crashes while it is listening and is replaced (only one that is stopped is); caps lock across a replacement, which the next driver does not know of.
- The matrix (KVM and emulator, Debug and ReleaseSafe) passes, without a rerun: in each of the four, 68 boots of the keyboard program, 12 of them with an IOMMU, where no byte of the driver's transfer arrives.
- **Open: the machine,** with that of the two fixes.

Decisions:

- **The names are `xhci` and `keyboard`,** the step `test-keyboard`: `usb` and `test-usb` are the stick already.
- The rings, contexts, descriptors and reports are pure code with host tests, apart from registers and memory. What the controller and the device write is input that is checked:
  a device is less to be trusted than a controller, as anybody can plug one in.
- **The boot form of the reports,** which every keyboard for a PC's firmware has, and no parser for the general one (HID).
- One controller at a time, and the first keyboard found (*changed after step 3: all controllers together, and every keyboard, up to four for each*). Nothing is sent to other devices but what finds out what they are.
- Each wait has an end, and the output says which one was reached.
- **The stick's entry checks itself:** it asks for a line, compares it, and ends with a marker and `failures=0`, or says after a time that nothing was typed.

Risks:

- **The firmware may use the controller itself,** to make USB keyboards look like old ones. It is asked to stop first (its semaphore in the controller's extended capabilities), as FreeBSD does.
- The stick is on one of the two controllers. GRUB has loaded all before the kernel starts, and a reset may not lose anything; that is seen in step 1.
- A reset port or a new address needs its pauses, which QEMU does not ask for. A keyboard that answers too early or not at all shows only on the machine.
- The echo on the screen is the kernel's own console, which only a debug kernel has. A console of our own comes with the shell.
- Output must not depend on time: a repeated key is only checked by host tests, with a clock of their own.
- Plant: a cycle bit not turned over, an event taken twice, a ring's end not linked, contexts of the wrong size, a speed's wrong packet size, a key let go that is missed, shift taken for a key, a
  doorbell before its entry, the second driver without a reset.

**M21. A core system** (planned 2026-12-31). One root task, `user/init`, starts the drivers as services, each a process, keeps them
running, and starts the programs that use them. So far each driver has a root task of its own, which starts it, tests it and halts. What comes after needs
several at once: the file system a disk, the shell a keyboard and a disk, and all of them the time.

Not in it: partitions and file systems, a shell, programs from disk, a console of our own (output stays the debug kernel's), the network cards and the AMD card as
services, services on other cores, and devices that come and go while it runs.

What is known:

- **Nothing a process had is given back.** `proc.Process.stop` only suspends it; its objects, frames and slots stay (`user/proc`), and `mem.Objects` never uses
  memory twice. A keyboard driver takes 106 frames in Debug, 33 in ReleaseSafe, and its CNode, paging structures and the like. The root task has 4096 slots for all it makes
  (0x1000 to the end of its CNode), so some 35 replacements in Debug use them up.
- **`user/keyboard` counts 8192 slots there,** twice what there are (`slot_bits`): past the end the kernel would refuse, and the output would not say that the slots had run out. It uses far fewer. To be put right in step 1.
- **Nothing watches the end of a stack** (`user/rt`), as step 4 of M20 found out.
- **Nobody can sleep for a time.** The keyboard's driver and its client yield in a loop, which keeps a core busy and only works with equal priorities.
- **A client whose driver is gone waits forever,** if the driver had taken its call: the answer can't come any more. `user/disk`'s parent resumes the client's thread, which makes the kernel start the
  call again, with the next driver. An endpoint outlives the drivers behind it, so the client needs no new cap.
- **The timer.** `weak-agent`'s HPET has 32 bits and QEMU's 64, and nothing of ours has used an HPET there. The PIT works there on both kernels (sel4test, M7). It counts up to 55 ms at a time. The kernels leave it running, and an edge from
  before its interrupt has a notification stops a program that does not expect it (M5): the service has to acknowledge that one first.

Steps, each with its own commit:

1. **Processes that can be taken back** (`user/proc`, `user/mem`, `user/rt`). Each process is made from one piece of memory of its own, of a size that is said when it is made. At its end that piece is revoked, and it and its slots
   are used again; so is a `dma.Pool`'s. A start that fails gives back what it had taken, which M20 left open. Below each stack is a page that nobody has, for the root tasks too.
   *Check, in `user/spawn`, on both kernels: 300 processes one after the other, more than fit without this, with as much memory and as many slots in use after the last one as after the first; a start that fails at each of its
   allocations in turn; a process that runs over its stack faults there. `user/keyboard` and `user/disk` print what they did before.*
2. **`user/init`, with the keyboard.** A table says for each service which devices it is for, its image, its priority, how much memory it gets, and what it may reach. Finding the machine's tables, functions, interrupts and IOMMU, and handing a device to a driver and taking it back,
   are in eight root tasks today, each with its copy; they move to a module (`user/host`). `user/keyboard`, `user/disk` and `user/net` use it from then on. The others keep theirs: what `user/amdgpu` does shows on the machine only. A service prints nothing itself: it sends lines to `init`, which is the only one
   that prints. Services start one after the other, so that the order is the same each time.
   *Check: a new step, `test-init`, on both kernels, all configurations and CPU models of `test-disk`: keys pressed arrive in a program that `init` started. The output of those three does not change by a line.*
3. **Time** (`user/time`): a service that says what time it is since the start, and wakes whoever asked when it is time. It has the PIT's ports and interrupt and nothing else, and no interrupts come while nobody waits. The keyboard's driver and its client sleep
   then, and need not have the same priority. *Check: sleepers with different times wake in their order, none too early; one that gives up; more of them than there is room for. Host tests of the list with a clock of their own. No output depends on how long it took.
   With all asleep the idle thread runs.*
4. **Services that fail.** `init` hears of a fault, of an end, and of a service that does not answer in time. It stops the driver, resets the device, takes all back, starts the next one, and has the calls start again that the old one had
   taken. After three failures within a minute it gives up: the service's clients get an error from then on, and do not wait. *Check, by planted faults: a crash at its start, one while idle, one with a client's call taken, one that hangs, and one
   that fails every time; the other services go on meanwhile, and the same memory is in use afterwards.*
5. **Disks, all together, and the stick.** `virtio-blk` and NVMe as services, with the keyboard and the time in one boot; a program reads lines from the keyboard, and sectors from a disk while its driver is replaced. An entry "zeL4 SKIM: init" on the stick,
   at the top level and first, with the keyboard and the time. *Check: all of it in QEMU, also behind both kinds of IOMMU. On the machine: lines typed, a clock beside them that agrees with a watch over a minute, and a driver that is replaced.*

*Status: steps 1 to 5 done (2027-01-01), but for the boot of the stick's `init` on the machine, which is open.*

**Step 1, processes that can be taken back** (`user/mem`, `user/proc`, `user/rt`, `user/user.ld`, `user/dma`):

- **A process is made from one untyped of its own** (`mem.Block`): its CNode, PML4, TCB, frames and paging structures, and what it is given later, such as the notification of its interrupt. Its size is what its image takes and
  `Config.room` (64 pages if nothing is said), rounded up to a power of two; a process never gets more than that. `Process.deinit` revokes the untyped, whatever the process is doing, and frees the slots.
- **That memory is used again** (`mem.Objects.takeMemory`, `giveMemory`): the untyped stays in its slot, and the next one who wants that size gets it. So each size that was ever wanted keeps one slot for each block that was in use at the same time. A `dma.Pool`'s
  memory is used again in the same way.
- **A start that fails leaves nothing** of the process. The paging structures of the page through which the parent fills frames stay, as before: the next start needs them.
- **Below each initial stack is a page that is not mapped.** In a process nothing is there; a root task takes the page away when it starts, as the kernel maps all of an image, gaps too. The compiler touches a large frame page by page, so one page is enough.
- **The page found something at once.** Starting a process took 4 KiB of stack before and 18 KiB in this step's first form (Debug), and `user/gpu`, `user/net` and `user/disk` had used some 50 of their 64 KiB already: they ran over, and stopped with a fault
  instead of writing into the variables below. They have 1 MiB now, as `user/keyboard` has, and so have `user/devices`, `user/vulkan`, `user/nographicsapi` and `user/amdgpu`, whose deepest calls are not all made in QEMU.
- **`user/spawn`** has 300 processes one after the other, 60 in each of five states (ended, waiting for an answer, stopped by a fault, never started, and with all of its memory used): no byte and no slot more in use after the last ones than after the
  first. Starts fail for want of a slot at each slot in turn, until there are enough, with nothing left each time. A fourth child runs over its stack and faults in the page below. All on both kernels.
- `user/keyboard`, `user/disk`, `user/net` and `user/gpu` end their processes with `deinit` (`user/devices` still only stops its), and all five print what they did before (compared with M20's logs, KVM, Debug: all the same but for addresses; refused DMA is as often, in other pages, as memory is used again).
  `user/keyboard`'s count of its slots is right now.
- Planted: seven bugs that `user/spawn` catches: memory that is not revoked, not kept for the next, or left by a failed start; all slots, or one, not freed; a slot freed twice (only after a check was added for it); no gap below the stack.
  An eighth, a root task that leaves the page below its stack mapped, no step catches; by hand, one that writes there stops with a fault, and without the page taken away nothing notices.
- `test-venus` and `test-nographicsapi` pass, with one Vulkan driver of the host's chosen (`VK_DRIVER_FILES`, RADV): this machine has two for its one card now, AMD's too, and `tools/gpu-check`, which wants each card once, fails with both.
- Limits: single objects from `mem.Objects` (endpoints, I/O page tables) are still lost when they are deleted; of more than 32 blocks given back at once, the rest are lost; the functions of compiler_rt that divide integers of more than 128 bits have 16 KiB of stack that they do not
  touch page by page, and could jump over the page (nothing of ours calls them).
- **The matrix** (2027-01-01) passes under KVM and the emulator, in Debug and ReleaseSafe. Three of its 20 groups (emulator, Debug: GRUB, IOMMU and SMP) were run a second time, in full: they had started `tools/ref/build.sh` in `.ref/build` at the same moment, and CMake
  failed in all three, as its temporary file was gone. No check of zeL4's had failed. Since step 2 the script takes a lock (`.ref/.build-lock`).
- Not tested: a start that fails for another reason than a slot or an image that is refused (memory, the ASID pool, the kernel); `user/amdgpu` with the page below its stack on the machine.

**Step 2, `user/init`, with the keyboard** (`user/init`, `user/host`, `user/keyboard/controller.zig`, `user/rt`):

- **`user/host`** has what the root tasks that give devices to processes need of the machine: memory and slots, the ACPI tables, the PCI functions, the IOMMU, interrupts, and the MSI-X table, which no driver gets. `user/keyboard`, `user/disk` and `user/net` use it.
  How a device is stopped stays with who knows it: a USB controller is reset by its registers, a disk by a function level reset, and QEMU's network card not at all.
- **`user/keyboard/controller.zig`:** a USB controller is found out about, taken from the firmware, given to a driver and taken back by the same code in `user/keyboard` and in `user/init`.
- **The output of those three did not change by a line:** compared with step 1's, KVM, Debug and ReleaseSafe, all 156 logs of `test-disk`, `test-net` and `test-keyboard` are the same but for code addresses; the refused DMA is at the same addresses too.
- **`user/init`** has a table: for each service its name, the class of devices it is for, how many at most, its image, its priority, how much memory it gets, and what it may reach: an endpoint, in which slot, to send or to hear. The same for the program. Services start one after the
  other, each when the one before is ready; one that can't be started is said to have failed, and the next one starts.
- **The program** (`lines.zig`) has lines typed, shows each, and ends with an empty one. It has six caps: itself (three), its parent twice, and the keys. It waits without a time limit: there is no time yet (step 3). Without a keyboard it is not started.
- **Text goes to `init`, which alone prints** (`rt.sayTo`). Not only whole lines, as the plan had it: a prompt and each character typed have to show at once. `init` puts a name before each line of a service, keeps lines of two speakers apart, shows one again that was
  interrupted, and lets no control characters through. That is pure code, with host tests (`output.zig`), as is the look at whether a message has as much text as it says.
- **`test-init`:** six configurations, two controllers, and none, on four CPU models. A line is typed with a mistake that is put right, then a second and an empty one. Afterwards no page, slot, register, vector or requester ID of a service's or the program's is still in use.
- Planted: twelve bugs, all caught, two of them (a driver process that is not taken back, and text printed twice) only after the checks were extended: text cut short or doubled; a cap too many; a wrong right or badge; a key lost or told twice; the program, a driver process, its
  memory, its registers or its interrupt not taken back.
- `tools/ref/build.sh` takes a lock now (see step 1's matrix).
- **The matrix** (2027-01-01) passes under KVM and the emulator, in Debug and ReleaseSafe, with nothing run again.
- Limits: a service that fails is reported and not replaced (step 4). A fault, or a message nobody expects, of one service while another one starts makes `init` give up on the one that starts. `init` prints what it finds out about a controller without its name in front.
- Not tested: a line that is interrupted by another speaker, and a message with less text than it says, but in the host tests; a real machine. A driver that crashes at its start was tried by hand only, as the first of two: it is reported, the second one starts, lines are typed by its keyboard, and no registers and no vectors are still in use afterwards (slots are counted only for services that worked).

**Step 3, time** (`user/time`, `user/init`, `user/keyboard/driver.zig`, `user/irq`, `user/acpi`):

- **The time service** (`service.zig`) is a process with the PIT's ports and interrupt, the endpoint it is asked at, and the right to signal its clients' notifications. What time it is the time stamp counter says; the PIT, loaded for the first alarm and for 55 ms at most, only wakes the process. So an
  interrupt is a hint, a late one delays a client and an early one wakes nobody. While nobody waits it is not loaded.
- **Waking is a signal, not an answer that is held back.** The keyboard's driver waits for its controller's interrupt or the time, whichever comes first, and so will `init` in step 4: a client that is stuck in a call can wait for one thing only. The signal goes to the notification it waits on anyway, or to
  one bound to its thread. Each client has one alarm, and sets it anew or gives it up. So "more of them than there is room for" is a client with a number that the service has no room for, which is refused. The list (`alarms.zig`) has host tests with a clock of its own.
- **What the PIT does** (a probe of 160 boots, both kernels, KVM and the emulator, alike): an edge that comes while the kernel has the pin masked, from an interrupt to its acknowledgement, is lost, so the service acknowledges before it loads the PIT; choosing one-shot mode without a count does not stop QEMU's;
  and no interrupt was there when the handler was made ("Undelivered IRQ"). M5 had seen one; why not here is not known, and the service does not count on it.
- **The pin** is the one the MADT says (`acpi.Madt.isa`): number 2 in QEMU.
- **Two faults of the first form, found by the first boots:** the last edge, when the PIT is brought to its end, came after the notification was gone in one of four boots, and the kernel printed that; now the handler goes first, which masks the pin. And the table with the pin was mapped each time it was asked for, which takes slots.
- **The keyboard's driver sleeps while a key is held,** when it is told that it has the time; under `init` it has a higher priority than the program that gets the keys. `user/keyboard` has no time service, and its drivers and client still yield to each other, at the same priority: its entry on the stick is the one whose boot is open. Its output is what it was.
- **`lines` waits two minutes** for each key, by a notification bound to its thread, and then ends.
- **A fault that the first matrix found,** in one boot of `test-init` (zeL4, KVM, Debug), which hung: `lines` set its alarm first and then worked out from the time when that would be. Held up in between for more than the millisecond it allowed for, it took the signal for one of an alarm from before, and waited on with none set.
  Now it takes the time first and sets the alarm for that (`wakeAt`), so what comes before it is of another alarm, and its own is still set. With 5 ms planted between the two, the old form hangs at the same place, and the new one passes; 180 boots on a busy machine, on both kernels, print the same.
- **`sleepers`** (`user/init`): four processes sleep until different times and wake in that order, none too early by the service's clock and by their own look at the time stamp counter; one gives up in time and is not woken; one sets 300 short alarms; one ends with an alarm set. A fifth, with the least priority of all, runs while the others
  sleep, which is when the idle thread would, and counts no interrupts while nobody waits. Nothing printed depends on how long it took.
- Planted: twelve bugs that `test-init` catches, two of them only after checks were added: woken too early, in the wrong order, or in another's place; an alarm that is not given up, or not forgotten with its client; a PIT that goes on by itself, or is not loaded for a later alarm; a client too many; a driver that does not ask to be woken, or looks at the time over and over;
  a notification that is not bound; and ports not given back.
  Two that it does not catch: acknowledging after loading, where only an edge within a few microseconds is lost and the next thing anyone asks makes up for it (the probe shows the loss); and no acknowledgement before the first interrupt, as QEMU has none there.
- **The matrix** (2027-01-01) passes under KVM and the emulator, in Debug and ReleaseSafe: a second run, in full, of all 24 groups, after the fault above had failed one of the first run's. Nothing in it was run again.
- Limits: the time is right as far as the kernel's measure of the time stamp counter is, and nothing here checks that against another clock (step 5 does, with a watch). One alarm for each client. If the service fails, whoever asks it waits forever (step 4).
- Not tested: a real machine; an I/O APIC pin that is active low or on a level, but in the host tests.

**Step 4, services that fail** (`user/init`, `user/time`, `user/keyboard/driver.zig`):

- **`init` waits nowhere but at its endpoint,** and never calls or sends to a service: if that crashed meanwhile, the crash would be a message at an endpoint that nobody listens to. So it has the time from the time stamp counter itself, and that time passes it hears from a process, `watch.zig`, which sleeps by the time service and
  calls `init` once a second, or not at all while nothing is watched.
- **What a failure is:** a fault, an end, a driver that says that it can't go on, something else than it may send, a start that takes too long, and no answer when asked. A service is asked by a signal, and sends a message. It hangs if it answered none of four such questions, one a second; until it has said that it is ready only its start may not take too long. Seconds are counted by who asks,
  so a machine that stands still does not make a service late. What becomes of whom is noted where messages are taken, and dealt with in one place, so a failure while another service is being replaced is the next one's turn.
- **The keyboard's driver is asked only while a program listens to its keys.** Else it may rightly wait until somebody takes one. So when it hangs without a listener nobody notices, until there is one.
- **Replacing:** the service is stopped, its device reset, all it had is taken back, and another one gets the same; then the threads of its clients are resumed, which has the kernel start anew what they wait for. That is a call the old one had taken, and does no harm to a thread that waits for something else; but a call that another service
  has taken at that moment is made twice. Slots and memory in use are compared with before, each time.
- **A time service that is replaced** goes on with the same time, and all its clients are signalled, as their alarms are lost: who is woken too early sets his again. The notifications by which clients are woken belong to `init` now, one for each client's number, and outlive everyone; so the service need not forget a client any more.
  An alarm of one that is gone stays until its time, and wakes nobody, or the next with that number too early.
- **Giving up,** after three failures within a minute (`failures.zig`, with host tests): a small process takes the service's place (`gone.zig`) and answers each call by "there is none", or tells that once to the program that gets the keys. A keyboard's driver without the time service sends keys all the same, but none again while it is held.
- **Checked** in each boot of `test-init`, thirteen failures in the same order each time: `trial.zig`'s four services crash at the start, hang at the start, hang with a call taken, crash after an answer, crash with a call taken, end, and crash each time; a program has the time service crash while it sleeps by it, and another has the keyboard's driver
  crash, and hang, and has a line typed after each. The last two break a service from outside, by its thread, which `init` gives to them by the table.
- Planted: fourteen bugs, all of which `test-init` catches, one only after it expected the number of failures: a process that is not taken back (`init` faults itself then, as it polls a notification bound to a thread that should be gone), a slot and a page lost with each replacement, clients that are not resumed or not signalled, failures that are not counted, a controller that is not reset, a time that begins anew, services that are never asked, asked when they may not listen, or never late, nobody in the
  place of one that was given up, a watch that is not woken, and an alarm that is not set again. By hand, and not in the step: the keyboard, the time service and the watch given up.
- **The matrix** (2027-01-01) passes under KVM and the emulator, in Debug and ReleaseSafe, with reruns: 23 of its 28 groups passed at once, and seven boots in the other five failed. Each failed step was run again by itself, on the same sources:
  - KVM, Debug: the reference's four-core sel4test hung in `MULTICORE0003` (`test-sel4test-skim`). Passed when rerun.
  - Emulator: **`devices` was too slow again** in three boots: the device was not a bus master again within 90 ms. Debug: the reference in `test-bootlog-iommu`, zeL4 in `test-pci`; both passed when rerun. ReleaseSafe: the reference in `test-ref-smp` (EPYC-Rome), where the next check failed as well, as none of the 8 bytes had been written.
    Its first rerun failed too, in `devices` on another CPU model (EPYC); which check is not known, as the log was partly overwritten. The second rerun passed.
  - Emulator, Debug, `test-grub`: three boots (two of the reference's) ran to their normal end, but `qemu-check` returned an error afterwards, all within 7 seconds, and output of at least two is missing from the log in `/tmp`. That was probably full, which nothing recorded. In the rerun of all of `test-grub` these passed, and one boot of zeL4 in `test-pci-grub` missed the 90 ms; that step, run once more, passed.
  - Step 4 is not the cause in `devices`: its programs are the same as step 3's, byte for byte, but for debug information, and the kernel's sources are unchanged. The check depends on how fast the emulator runs; to be changed in a commit of its own.
- Limits: a time service that hangs is not noticed, as nobody else tells that time passes (a crash is); nor is any other hang after the time service or the watch was given up. A service that runs on and on below the watch's priority keeps all below it from running until it is late. A program that does not take its keys for four seconds makes their driver look as if it hung.
  A controller's driver that can't be made, for want of memory, leaves what it had been given by then, and the next one fails too. Two keyboards, of which one is given up: written, not tried. What is typed while there is no driver is lost (M20).
- Not tested: a real machine; a device that can't be reset.

**Between steps 4 and 5, the time limit in `devices`** (`user/devices`), which failed boots under the emulator in M20's matrices and in step 4's:

- `edu`'s driver crashes with a transfer of 100 ms under way, and the device has to be a bus master again before that is over. Under the emulator the driver is stopped after 4 ms, but that takes 31 to 43 ms, with up to eight boots at once: a machine that holds QEMU up for some 60 ms more was enough.
- A try that took too long has shown nothing. All is taken back then, without a word, and another child does the same, up to five times. What is printed is the last one's, so a fault in what is tested still fails.
- Checked on both kernels, with KVM and the emulator, in four configurations (one behind `intel-iommu`): boots whose first two tries are held up for 110 ms print what others do, by `bootlog-diff`, but for the addresses and sizes of the changed image; and boots that are always too slow fail.
- Limit: a try that is given up although its transfer did reach the IOMMU (ended between 90 and 100 ms) leaves that fault's line once more. `bootlog-diff` drops one such repetition, not two.

**Step 5** (`user/init`, `user/disk`): disks as services, all together, and the stick's `init`.

- `user/disk/device.zig` has what the parent of a disk's driver does, out of `user/disk/main.zig`, which uses it too; `Disk` there is a disk with what outlives its drivers: its I/O space, its DMA memory, and the data buffer, which is mapped into one client at a time and taken out of it before that ends. `init` takes the first `virtio-blk` and the first NVMe disk there is.
- The same two driver programs run under `user/disk` and under `init`, told by their argument. Under `init` they say when they are ready and answer when asked whether they are well, also while they wait for the disk. Asked ten times during one request, a driver gives its disk up by a panic, and the next one resets it. A call of its clients is answered with how many requests this driver has had (but for those for the size), by which a client sees that another one has come.
- A disk's driver is asked only while a program runs that may call it: asked each second while idle, it kept the time service waking `watch`, and the program that wants to see no interrupts while nobody waits never saw that.
- `user/init/sectors.zig`, two processes: one reads the disk on and on and compares, the other has the driver crash, and on the NVMe disk hang as well. No sector was wrong, and no call was lost. Then the reader leaves the virtio disk alone for seven seconds, and the same driver has to be there still. `numbers.zig` uses all at once: sectors' numbers are typed, and read from both disks; the virtio disk's driver crashes after the first. Who has lines typed shares `typed.zig`.
- **The stick's `init`** (`init-stick-roottask`) has no disk driver in its image, nor the code that finds, resets and starts a disk, and the compiler refuses a disk in its table. Its program, `stopwatch.zig`, shows the time with each line, for a watch, has the keyboard's driver crash and hang, and sums up for a photo. It waits half an hour for a key.
- Found on the way: a key that ended one program was let go in the next, which counted that as a key that had not been down. A program takes no key now that went down before it had the keys. And `init` counted the pieces of device memory that a disk's registers are cut from as lost; they stay, whoever has them. The slots a program leaves were not looked at if a service failed meanwhile, as one always does with these; now only if one was given up.
- Planted: twelve bugs, all of which `test-init` catches now: a buffer that stays mapped after its client, a disk's memory that is kept, a driver that is not asked, or asked while idle, that does not answer when idle, takes the question for a call, or does not say that it is ready, a key from before, one disk in the place of the other, a wrong byte, a driver that nobody can break, and a disk that never answers.
  Three got by at first, and led to the pause at the end of `sectors.zig` and the check of the slots above. The last, in Debug and ReleaseSafe: three drivers give up after ten seconds each, then the disk is given up, and its clients are told that there is none.
- **The matrix, the first time** (2027-01-01, on the development machine, where other programs kept up to six threads busy): both KVM runs passed; under the emulator three boots failed, and the run in ReleaseSafe was stopped before its end.
  - `init` twice (ReleaseSafe): "too early, by our clock". A mistake in `sleepers.zig`, there since step 3: it asked the service for the time first and looked at its own clock after that, so being held up in between made a sleep look too short. With 5 ms planted there the old order fails and the new one passes.
  - zeL4's four-core sel4test in the SKIM-window configuration (Debug): `SCHED0000`, `counter != old_counter`: a thread that counts had not run during two ticks of 10 ms. Upstream's source calls the test flaky, and the reference has failed it here as well (M8). The kernel is the same as before M21.
- **The matrix, the second time** (2027-01-01, all of it again after `sleepers.zig` was changed, on three other machines: one run on a Ryzen 5 3600, three on two Ryzen 5 5500) passes under KVM and the emulator, in Debug and ReleaseSafe, with one rerun. `SCHED0000` passed in all four. Under KVM in ReleaseSafe:
  - the reference's four-core sel4test hung in `TIMER0002` (`test-sel4test-smp`); run again by itself, it passed.
  - ten boots of `test-init` and `test-usb` did not start: the folder's path was too long for the socket by which `qemu-check` presses keys (108 characters). Both groups were run again in full from a shorter path, and passed.
- Limits: one client for each disk at a time, and the buffer is the only one. A write that is made twice writes the same twice; nothing here writes under `init`. Programs that lack a service are not started. The time limit of ten questions is for any request, also for a flush.
- Not tested: a disk that does not answer, but by a planted bug; a real machine, which has the stick's `init` only. **The disk of `weak-agent` is not touched.**

Decisions, as proposed (approved 2027-01-01):

- **The real disk.** M21 does not touch it. The stick's entry has no disk driver, and the NVMe service runs in QEMU only. The first step that reads `weak-agent`'s disk, and never writes,
  belongs to the milestone with partitions, where there is something to read.
- **The name:** `user/init`, step `test-init`; "core" is taken by the processor's.
- **The timer:** the PIT, as it is known to work on the machine and is the same in QEMU. An HPET needs fewer interrupts, and can take its place later behind the same calls.
- **How a program gets a service:** `init` puts the endpoints into fixed slots when it starts the program, by the table, so the table shows who may reach what. Looking one up by name can come with the shell.
- **When to give up:** three failures within a minute.
- **The old root tasks stay,** as the tests of their drivers: they do to a driver what `init` never will.

Risks:

- **M20's last boot is open.** If `weak-agent` refuses a controller, or does not hear the keyboard in the USB 3.0 port, that is put right first, in a commit of its own. Steps 1 and 2 do not wait for it; the stick's entry does.
- Step 2 moves code that three programs rely on. Their output before and after is compared, apart from the comparison with the reference.
- Whether a call is done twice: one that the old driver had finished but not answered starts again. All of a disk's may be done twice (`user/disk/protocol.zig`); for another service that has to be looked at each time.
- A key that goes down and up while there is no driver is lost; the client lets go of what was down (M20).
- Revoking a process's memory can take long, and the kernel lets interrupts in between; `init` does nothing else meanwhile.
- Plant: memory not given back, a slot freed twice, a device not reset between drivers, a call that is not started again, a failure that is not counted, a sleeper woken too early or never, the PIT's first edge not acknowledged.

**M22. Files and a shell** (planned 2027-01-01, approved 2027-01-02). The first version that can be used: switch the machine on, type a command, and a program runs that comes from a disk. `user/init` gets three more
services, the files on a disk, the screen, and a shell.

Not in it: writing to a file system, file systems but FAT, network, pipes and jobs, more than one shell, users, USB storage, SATA, programs not made for zeL4, and the graphics card (the screen is the firmware's framebuffer).

What is known:

- **Everything `init` starts is embedded in it.** `user/proc/elf.zig` reads an ELF image out of memory, so a program from a disk needs only to be read first. Such an image is not ours any more: the reader and what maps it have to stand anything.
- **Who may reach what is in `init`'s table,** made at compile time, by fixed slots. What the shell starts is not known then.
- **A disk has one client** and one buffer of its own (M21, step 5). The file service is that client, and has several itself.
- **The screen is the debug kernel's console** (`fb_console`), to which `init` alone prints. It wraps at the bottom, and a kernel without the debug build has none. The kernel tells where the framebuffer is (`SEL4_BOOTINFO_HEADER_X86_FRAMEBUFFER`), and `user/gpu/terminal.zig` has rows of text that move up.
  QEMU's `-kernel` gives no framebuffer: that needs GRUB and OVMF, as `test-grub` has them.
- **`weak-agent`'s disk** (2027-01-01): an Intel 760p, NVMe (8086:f1a6), 238 GB, and on it a FAT partition of 64 MB (`/boot/efi`), and three of ext4 with the Linux that is in use. Nothing of ours has driven a real NVMe disk.

Steps, each with its own commit:

1. **Partitions and FAT,** as libraries with host tests: `user/gpt` and `user/fat`, which read sectors through a function they are given. FAT32 and FAT16, long names, folders. `tools/diskimg` makes the image's partitions with a file system by `mkfs.fat`.
   *Check: each file is what was put there; damaged tables, chains that go round or cross, sizes that lie, and random changes lead to an error, and never to a panic, an endless loop, or a sector outside the partition.*
   Done 2027-01-02, below.
2. **The file service,** `user/files`, a process between the disk's driver and its clients: open, read, size, and a folder's entries. Each client has a buffer of its own and sees only what it opened. Reading only: it has no cap that can write, as the driver tells it from others by the badge.
   *Check, on both kernels: two programs read different files at once, while the disk's driver and the file service itself crash and hang; what they read is right.*
   Done 2027-01-02, below.
3. **The screen,** `user/console`: the framebuffer and the keys are its, and programs send it text and get lines from it, with a cursor and lines that can be put right; what has left the screen can be looked at again. `init`'s own output and a fault's report go there too, and to the serial line as now.
   `init` still waits for nobody and sends to no service: it writes them into memory that it shares with the console, and signals it. What does not fit is lost there, and counted, and not on the serial line.
   *Check: in QEMU by GRUB, the screen read back equals the text sent, as `tools/fbcon-check` does for the kernel's.*
4. **The shell,** `user/shell`: `ls`, `cat`, `run` with arguments, `time`, `services`, `help`. The shell reads the file, into memory that `init` has given it for that, and asks `init` to start what is in there; `init` copies it first, and trusts nothing of it. The program gets the screen, the files and the time, and nothing else: no device, no cap of another's. Ctrl-C ends it; its memory and slots are given back, whatever it did.
   *Check: programs that end, fault, never end, take all the memory they can get, or are no programs at all; afterwards the shell goes on, and as much is in use as before.*
5. **On the machine.** The stick's entry "zeL4 SKIM: shell", first. A driver for the disk that cannot write: the code for writing is not in its image, which the build checks, and the disk has no other driver. First only the partition table, compared with what Linux says; then files of the FAT partition; then programs from there.
   *Check: photos of `ls`, of a program run, and of the partition table. Linux starts afterwards, and the disk's first sectors and the FAT partition are the same as before, by checksums.*

Decisions:

- **FAT, and reading only.** FAT is on the machine's disk already, every system can put files there, and it is small. Writing, and a file system of our own that stands a power cut, are for the milestone after, when there is something to keep.
- **The real disk is read, never written,** and only from step 5 on, after you have said yes to that step once more. Our driver resets the controller and sets up its own queues, as Linux does at each start. The ext4 partitions are not read, but for the partition table that names them.
- **Programs for the machine:** you copy a folder `zel4` to `/boot/efi` under Linux, as nothing of ours writes there.
- **What a program gets** is the same for all: screen, keys while it is in front, files to read, time. Rights one by one can come with programs that need more.
- **The kernel stays a debug one** on the stick, as its reports are wanted when something fails; the console does not need it.
- **M23 after that:** writing files, or the network; to be chosen then.

Risks:

- The console and the kernel's both draw on the same screen. The stick's entry leaves out `fb_console`, so a kernel that stops shows nothing but on the serial line; an entry with it stays for that.
- A framebuffer in memory that is not cached is slow to read: text that moves up has to come from our own copy.
- A program that fills its parent's memory: a limit for each, which `init` keeps.
- A real NVMe disk has other limits than QEMU's (queue sizes, pages, time to start): step 5 begins with a boot that only asks the controller what it is.
- M21's stick is not booted yet. What it shows is put right before step 5, in a commit of its own.
- Plant: a chain that ends too early, a long name's parts in the wrong order, a partition's end not checked, a file of another client, a write let through, a program's page not given back, a key that goes to the wrong one.

**M22, step 1: partitions and FAT** (2027-01-02). `user/gpt` (`gpt.zig`, and `sectors.zig`, by which both read) and `user/fat` (`fat.zig`, `name.zig`). No program uses them yet: only host tests.

- **Sectors:** `Sectors` is a function that reads, and a range. Each request is checked against the range there, so that what a disk says never leads outside the partition. At most 32 sectors a request, as the disk's service takes.
- **GPT:** both checksums, and partitions within the disk and not on one another. Is the table at the start damaged or not readable, the one at the end is taken, and the caller told. A table with the right checksums that says what can't be is an error, and the other one isn't tried. MBR partitions are not read.
- **FAT:** FAT16 and FAT32, told apart by the number of clusters alone; FAT12 and sectors that are not 512 bytes are refused. Long names as UTF-8; one whose parts don't belong together is left out, and the short name taken, as by other systems. Short names with Linux's code page (437) and the bits for small letters.
  What may not be in a name becomes U+FFFD, also control characters. Names are the same but for the case of a to z only; a file with a long name isn't found by its short one; `.` and `..` are not found.
- **`check`** reads the whole table and all folders once, with a bit for each cluster (16 KiB for `/boot/efi` of `weak-agent`), and says whether chains cross, go round or have another length than their file. Without it, reading a file ends all the same, but two files that share clusters are not noticed. The file service is to do it at its start.
- **The disk for the tests** (`tools/diskimg/files.zig`, 99 MiB, apart from M21's): the table is `sfdisk`'s, the empty file systems `mkfs.fat`'s, and `fsck.fat` finds nothing wrong with the files in them. FAT32 as on `weak-agent`: 64 MB, a sector to a cluster, 129022 clusters. `zig build test` needs these three programs now.
- **`tools/fat-check`** reads all of it, then damages it: 20 ways with known errors, 20 more in the first sector, 21 in the partitions' tables, and 1000 rounds at random for each file system, 10000 for the tables. Its own reading function is the judge: a sector outside, too long a request or too many of them. After `check` has passed a damaged one, no two files may share a cluster, and everything has to be readable.
- **Others' file systems,** once, by hand, with `fat-check list`: a FAT16 that QEMU writes (`vvfat`), and a FAT32 written by Linux 7.3.11 in QEMU, with files deleted, others in the holes, one appended to, one renamed: 90 files, all with the names and checksums that Linux says.
- **Planted:** 21 bugs in the two libraries, all caught. Two got through at first, and have a test of their own now: a cluster number's upper half left out (no file was so far behind), and a file system longer than its partition; a third, the cluster after the last one let through, was noticed by luck only, and has one too.
- **Not covered:** a real disk's file system; disks with sectors of 4096 bytes.
- **Checks** (2027-01-02): all steps pass, under KVM and the emulator, in Debug and ReleaseSafe, on the three test machines. On `weak-agent` (KVM, ReleaseSafe) ten boots of `test-init` and `test-usb` could not start, as the path of QEMU's socket was too long there; `test-init` and `test-grub` were run again in full from a shorter one, and passed.

**M22, step 2: the file service** (2027-01-02). `user/files`: `service.zig`, `client.zig` and `protocol.zig`. `user/init` starts it, for a third disk in `test-init`'s machine, a second NVMe one with step 1's image; the two of M21 stay as they were.

- **Mounting:** at the first call, not at the start: to be ready it needs no disk, so `init` never waits for it because of one. It takes the first FAT file system, the firmware's partition before others, and runs `check`. One that is damaged is not read at all, and the clients told. Up to 2^21 clusters (256 KiB of bits), which are 1 GiB or more.
  It reads 32 sectors at a time, never past the partition's end: looking at all 129022 clusters takes about 10 ms under KVM, 70 ms under the emulator.
- **Calls:** open, read, list, close, and about. Each does the same if it comes twice: the client says in which of its 8 places a file is opened, from which byte it reads, and where in a folder it is. A file is good for one generation of the service, which each answer names; the client's library opens it again.
- **Clients** are told apart by the badge: the number of the process, and which run of a program it is. So the next one with that number has nothing open. What is read comes in a buffer for each, 16 KiB, which `init` keeps: it outlives both, as the service may be writing to it when the client is gone. Paths come in the message, 800 bytes at most, so that the service looks at nothing that a client can change meanwhile.
  A call that is still being answered for a client that is gone may leave its data in the buffer for the next one with that number. All programs have the same rights to files so far.
- **No writing:** the service's cap of the disk has a badge by which the driver refuses writing and flushing (`badge_reads_only`).
- **Who is to blame:** the file service can't answer `init` while it waits for the disk. `init` doesn't count it as silent then: while the driver it asks has an answer to give itself, is being started, or says that it waits for its disk. And a driver is asked whether it is well also if only a service uses it. One that was given up excuses nobody.
- **The programs** (`user/init/readers.zig`): one alone looks at folders and files, and at all that is refused. Then two read different files at once and compare, while a third has the disk's driver crash and hang, the file service too, and the time service crash. Last, one with the first one's number, for which nothing may be open.
- **Planted:** writing let through, in the driver and in the badge; one table of open files for all; files left open for the next program; the generation not looked at; the file service blamed for the disk; the driver not watched; buffers not taken back, from a client and from the service; another client's buffer; a call that counts when it comes twice; one not made again; too long a read. All caught. The driver not being watched got through at first: one of the programs had a cap of the disk too.
- **By hand:** a disk that answers no more: three drivers, then it is given up, and the clients hear that there is no disk, while the file service is not blamed. The third program then still waits for the two that read, for its 120 s, and fails: that is the test program, nobody's call is left unanswered. The same with a file service that hangs after that, which is noticed. Chains that cross: `Damaged`. No partition table, no FAT, a disk of zeros: `NoVolume`. The FAT32 damaged in its first sector: the FAT16 behind it is read.
- **The stick's `init`** has none of it, and no disk in it, as before.
- **One program at a time:** `init` has a buffer for each process of a program, by its number, and the service a place for each number, which it empties when another run's process asks. Two programs at once would take both from each other. `init` runs them one after another; the steps in which a shell starts programs have to change that.
- **Checked** (2027-01-02): the full matrix, KVM and emulator, Debug and ReleaseSafe. All of it passed but two steps on `weak-agent` (KVM, ReleaseSafe), in which the reference hung in its own four-core sel4test: in `FPU0002` (`test-sel4test-smp`), and behind `MULTICORE0005` (`test-sel4test-skim`, the SMP one). zeL4 passed in both. Each was run once more by itself, and passed.
- **Not covered:** two disks with files; a file system that changes while it is read.

M3 and M4 are the bulk of the porting and where the subtle bugs will be (CDT
revocation, preemption points, cap derivation). M6 is what tells us whether
they are right.

## IPC benchmark

Added 2026-12-17: `zig build bench-ipc` runs `user/ipcbench` on eight
kernels (five until the fastpath was ported, six until the release
configuration), one after another under QEMU (`-cpu EPYC`, KVM by default), and
`tools/ipcbench-report` prints a table. Timing only: nothing is compared,
and no other step runs it.
- The root task (ReleaseFast, the same image on every kernel) and a server
  thread at the same priority (`seL4_MaxPrio`, so upstream's fastpath may
  take both directions) measure, in TSC ticks per operation, the median and
  the minimum of 101 batches of 1000 after 2000 warm-up operations:
  `seL4_Yield` (a system call that switches to no other thread), and
  `seL4_Call` answered by `seL4_ReplyRecv` with 0, 4 (all in registers,
  the fastpath's limit) and 10 words (6 through the IPC buffer).
- Kernels: the reference as tested (debug build, `.ref/build`; its fastpath
  was off until 2026-12-20, so in the first two tables below); the reference without `CONFIG_DEBUG_BUILD` (printing
  kept) with the fastpath off and on (`tools/ref/build.sh bench` and
  `bench-fastpath`, `.ref/build-bench*`); zeL4 built ReleaseSafe without its
  fastpath, ReleaseSafe and ReleaseFast in the debug build's configuration
  (`zel4Kernel` in build.zig), and ReleaseSafe and ReleaseFast in the
  release configuration (below). Without `CONFIG_DEBUG_BUILD` the root task's final
  `seL4_DebugHalt` is an unknown system call; the marker comes first.
- First results, on the dev host (Ryzen 7 5700X, KVM), three runs. Medians
  move by about 10% between runs, so only differences larger than that
  mean anything. One run:
```
kernel                                   yield             call0             call4            call10
reference debug                  357.5 (284.5)   1953.6 (1819.2)   2050.4 (1842.3)   2057.5 (1813.6)
reference release                302.7 (268.3)   1824.7 (1590.1)   1805.5 (1642.2)   1813.8 (1663.3)
reference release+fastpath       287.4 (250.1)   1397.5 (1221.7)   1430.0 (1351.6)   1914.0 (1621.5)
zeL4 safe                        346.6 (267.2)   2021.3 (1608.3)   2071.1 (1732.7)   2132.1 (1760.3)
zeL4 fast                        309.2 (289.7)   1977.4 (1749.8)   2024.2 (1563.8)   2030.6 (1806.2)
```
  Over the three runs: a round trip costs about 2000-2150 ticks on zeL4
  (Safe and Fast alike), about 1950-2000 on the reference as tested, about
  1800 on the reference release build, and about 1330-1400 with its
  fastpath (0 and 4 words; 10 words always take the slow path). So zeL4's
  slow path is within about 10-15% of upstream's release build, and the
  fastpath saves about a quarter of a round trip; `seL4_Yield` is about
  300 ticks everywhere.
- A later run (after M8 step 3, on a quieter host: medians and minima
  within 2%):
```
kernel                                   yield             call0             call4            call10
reference debug                  244.9 (243.5)   1414.5 (1395.9)   1433.9 (1412.9)   1452.7 (1431.9)
reference release                215.9 (215.8)   1342.3 (1322.4)   1362.0 (1346.5)   1368.1 (1353.7)
reference release+fastpath       216.7 (215.8)   1152.1 (1134.0)   1155.9 (1143.5)   1376.2 (1355.8)
zeL4 safe                        236.8 (235.8)   1397.0 (1377.0)   1415.2 (1388.3)   1426.9 (1407.8)
zeL4 fast                        221.9 (221.9)   1350.2 (1334.8)   1364.8 (1342.9)   1383.7 (1360.7)
```
  Here zeL4 ReleaseFast is within 1% of the reference release build on the
  slow path, and the fastpath saves about 15%. The first three runs were
  noisier and higher by about half for every kernel; the host's load or
  clock was different, not the kernels. Compare kernels only within one
  run.
- Open: why a round trip costs 1300-2000 ticks under KVM, several times a
  bare system call (the TSC runs at a fixed rate, not the core clock;
  hardware shows the same ratio, below); whether zeL4's slow path is slower at all
  (10-15% in the first runs, within 1% in the quieter one; repeat on an
  idle host or on hardware); runs on the test machine (the stick has neither the
  benchmark nor the release kernels yet).
- On the USB stick (2026-12-20): a submenu "IPC benchmark" with the
  kernels of `bench-ipc`, zeL4's with the fastpath first; the reference's
  are built with the framebuffer console (`tools/ref/build.sh`
  `patched-fb-bench`, `patched-fb-bench-fastpath`, and the console
  reference for "reference debug"). Each prints the TSC rate the kernel
  measured at boot (`tsc_mhz`) and each median in nanoseconds too, so a
  photo of the screen is enough. `test-usb` boots every entry (markers and
  screen only; under `test-usb` the runs go in parallel, so their numbers
  mean nothing), and zeL4's two kernels with the fastpath must report
  having taken it. Since the Ryzen run of the release configuration (below)
  the stick has by default only zeL4's two kernels without the debug
  build, at the top level of the menu; `-Dusb-all` brings back the
  submenu with all eight and every other entry.
- On the Ryzen 5 3600 (2026-12-20, from the stick, one run each; photos of
  the screen). TSC 3593 MHz; medians, ticks (ns):
```
kernel                          yield        call0        call4       call10
reference debug              266.6 (74)  1231.7 (342) 1244.6 (346) 1673.1 (465)
reference release            233.1 (64)  1472.6 (409) 1488.0 (414) 1514.6 (421)
reference release+fastpath   233.2 (64)  1156.3 (321) 1170.9 (325) 1529.1 (425)
zeL4 ReleaseSafe, no fastpath 274.3 (76) 1583.1 (440) 1596.8 (444) 1640.8 (456)
zeL4 ReleaseSafe             273.4 (76)  1271.1 (353) 1283.5 (357) 1631.6 (454)
zeL4 ReleaseFast             248.6 (69)  1237.3 (344) 1249.7 (347) 1622.3 (451)
```
  Minimum and median agree within 1% on every line but one (0.7%), far
  steadier than under KVM. The fastpath saves 20% of a short round trip on
  zeL4 and 21% on the reference. zeL4 ReleaseFast is within 0.5% of the
  reference's debug build, which does the same debug bookkeeping, on short
  messages and 3% faster with 10 words; the reference's release build is 7%
  faster than both, which is about what the bookkeeping costs it (6% on a
  short round trip). The slow path: zeL4 ReleaseSafe 7.5% behind the
  reference release build. A round trip costs about five times
  `seL4_Yield` here too, so that is not KVM's doing; the nanoseconds are
  close to the dev host's under KVM.
- With zeL4's fastpath (2026-12-20), one of three runs in a row, whose
  medians agree within 1%:
```
kernel                                   yield             call0             call4            call10
reference debug                  220.0 (220.0)   1088.4 (1080.8)   1093.0 (1084.8)   1317.5 (1298.0)
reference release                198.1 (196.9)   1221.1 (1210.8)   1243.4 (1233.3)   1243.0 (1228.7)
reference release+fastpath       198.8 (197.7)   1048.3 (1039.2)   1049.7 (1043.0)   1247.2 (1236.7)
zeL4 ReleaseSafe, no fastpath     224.5 (215.6)   1276.5 (1262.9)   1282.0 (1268.7)   1303.0 (1288.8)
zeL4 ReleaseSafe                 232.6 (231.4)   1128.6 (1118.7)   1136.1 (1119.5)   1311.6 (1294.9)
zeL4 ReleaseFast                 210.3 (208.8)   1092.0 (1077.0)   1092.0 (1081.3)   1289.5 (1270.7)
```
  The fastpath saves zeL4 (ReleaseSafe) about 12% of a round trip with a
  short message, and the reference about 14%. Against the reference's debug
  build, which does the same debug bookkeeping on each system call, zeL4
  takes about 4% more ticks built ReleaseSafe and about the same built
  ReleaseFast. An earlier run the same day, right after other work on the
  host, was up to 70% higher and is not used.
- **The release configuration** (2026-12-20): `zconfig.release` in
  build/config.zig, the one-core configuration without
  `CONFIG_DEBUG_BUILD`, as the reference's release builds. Only the
  benchmark's kernels use it ("zeL4 ReleaseSafe, no debug", "zeL4
  ReleaseFast, no debug"); it has its own generated code
  (`generate()` in build.zig) and no libsel4 or root tasks, since those use
  debug system calls. `test-config` and `test-idlgen` check it against
  `.ref/build-bench-fastpath`; planted, the fastpath off fails
  `test-config`. Upstream records each kernel entry (`ksKernelEntry`)
  only under `TRACK_KERNEL_ENTRIES`; zeL4 recorded it always, and now
  under the same condition (`c_traps.zig`). That changes no ReleaseSafe
  kernel (loaded images identical) and, in Debug, only adds one byte of
  read-only data, shifting the addresses after it. The no-debug kernels
  have none of the debug symbols (`ksKernelEntry`, the zeL4 counters,
  `tcbDebugAppend`). Three runs in a row on the dev host (KVM); the third:
```
kernel                                   yield             call0             call4            call10
reference debug                  218.8 (217.6)   1080.9 (1069.2)   1085.5 (1073.9)   1310.3 (1288.1)
reference release                197.4 (195.9)   1216.6 (1205.0)   1224.2 (1205.7)   1238.3 (1220.1)
reference release+fastpath       198.1 (196.6)   1040.2 (1029.1)   1046.1 (1033.6)   1238.5 (1222.1)
zeL4 ReleaseSafe, no fastpath     223.1 (212.5)   1269.4 (1255.6)   1277.7 (1254.6)   1295.2 (1275.3)
zeL4 ReleaseSafe                 231.4 (230.1)   1122.4 (1108.4)   1144.3 (1117.7)   1329.0 (1278.9)
zeL4 ReleaseFast                 209.2 (205.9)   1088.6 (1073.2)   1092.0 (1073.7)   1294.1 (1277.2)
zeL4 ReleaseSafe, no debug       196.6 (195.5)   1077.5 (1063.1)   1081.7 (1065.4)   1250.0 (1231.0)
zeL4 ReleaseFast, no debug       192.2 (190.4)   1061.3 (1046.5)   1066.2 (1054.5)   1236.4 (1216.6)
```
  Over the three runs a short round trip took 1061-1070 ticks on zeL4
  ReleaseFast without the debug build and 1040-1108 on the reference's
  release build with the fastpath: the same within the runs' spread.
  `seL4_Yield` took 192-194 against 198-207, and 10 words (the slow path)
  1236-1254 against 1238-1331. ReleaseSafe's checks cost about 1.5%.
- **The release configuration on the Ryzen 5 3600** (2026-12-20, the
  stick, all eight entries in one session; medians, TSC ticks):
```
kernel                          yield    call0    call4   call10
reference debug                 266.6   1231.7   1244.6   1668.0
reference release               230.6   1474.3   1489.7   1515.4
reference release+fastpath      233.1   1156.3   1170.9   1526.6
zeL4 ReleaseSafe, no fastpath    274.3   1588.3   1602.0   1645.3
zeL4 ReleaseSafe                273.4   1271.1   1283.5   1630.0
zeL4 ReleaseFast                248.6   1236.4   1251.4   1634.3
zeL4 ReleaseSafe, no debug      241.7   1215.4   1226.3   1575.9
zeL4 ReleaseFast, no debug      223.7   1189.5   1207.2   1554.0
```
  The six kernels of the earlier session repeat it within 0.4%. Without the
  debug build a short round trip on zeL4 ReleaseFast takes 47 ticks fewer,
  1189.5 against the reference's 1156.3 with the fastpath: 2.9% more
  (ReleaseSafe 5.1%). `seL4_Yield` is 4% faster on zeL4 (223.7 against
  233.1), 10 words 1.8% slower (1554.0 against 1526.6). So on hardware a
  gap of about 3% remains on the fastpath, which KVM's spread hid.
- **After the fix, on the Ryzen** (2026-12-20, the stick's two entries, one
  run each): the fault report ends as the reference's, without the
  `in thread` line. Medians, ticks:
```
kernel                          yield    call0    call4   call10
zeL4 ReleaseSafe, no debug      241.7   1214.1   1224.9   1579.7
zeL4 ReleaseFast, no debug      226.3   1219.7   1231.7   1566.2
```
  ReleaseSafe repeats the run before the fix within 0.3%. ReleaseFast's
  short round trip took 30 ticks (2.5%) more than before (1189.5), although
  the fix only leaves out a print the benchmark never reaches before its
  end; the change moved code in both images. Likely code layout, not
  checked further: differences of a few percent between zeL4 builds can
  come from it, about the size of the 2.9% gap to the reference's fastpath.
- **Kernel output in the release configuration** (fixed 2026-12-20). After
  the benchmark, `seL4_DebugHalt` is an unknown system call there and the
  root task has no fault handler. Upstream prints `in thread %p "%s"` in
  `handleDoubleFault` only under `CONFIG_DEBUG_BUILD`; zeL4 printed it
  always (with an empty name), seen on the stick. Now it does as upstream,
  and `userError` prints the thread name only in debug builds
  (`THREAD_NAME`). The other prints upstream keeps to debug builds were
  already gated. Checked once by hand (QEMU, KVM): from `ZEL4-IPCBENCH-OK`
  to the end, both no-debug kernels' output equals
  `.ref/build-bench-fastpath`'s (21 lines), where the kernel before the
  fix printed the extra line. No check compares output in this
  configuration. Kernels of the other configurations: ReleaseSafe images
  unchanged; Debug changed, all steps pass under KVM and the emulator.
- Not tested in the release configuration: anything but the benchmark
  (the root tasks of the comparisons use debug system calls, so they
  cannot run on it), and the fastpath's own checks there.

## IPC fastpath

Ported 2026-12-20: `kernel/fastpath/fastpath.zig`, from upstream's
`fastpath.c` and the x86_64 `fastpath.h`. `seL4_Call` and
`seL4_ReplyRecv` with at most four message words and no caps go straight to
a thread that is waiting, without the scheduler; everything else takes the
slowpath. The signal and exception fastpaths are AArch64's and MCS's and are
not ported.

- It is on in all three configurations (`CONFIG_FASTPATH`, upstream's
  default) and in the reference kernels and sel4test they are compared with;
  only the benchmark still builds kernels without it. Before any of it was
  written, zeL4 without a fastpath was compared with the references with
  theirs: all output the same, sel4test included (469 of 469 steps, Debug,
  KVM). So the fastpath cannot be seen in what these tests print, except as
  below.
- **Upstream bug, fixed here.** The fastpath always resumes a thread with
  `sysret`, which does not load `rsp`, `rcx` or `r11`. When
  `TCB_WriteRegisters` has written a blocked thread's registers, the slowpath
  returns by `iretq` instead and loads them all; the fastpath does not look,
  so the thread goes on with `rsp` 0 and the written `rcx` lost.
  zeL4 sends such a thread down the slowpath (`resumesBySysret`, marked
  `zeL4:`). `zig build test-fastpath` (`user/tests/regs.zig`) shows it,
  on zeL4 only: the reference fails it both for a call and for a reply.
- Upstream forms two pointers before it checks them (the endpoint's first
  waiter, the waiter's PML4). zeL4 keeps them as words until then, since Zig
  stops at a null pointer where C does not.
- The words the fastpath packs by hand are checked at compile time against
  the generated accessors, in every configuration.
- Checks: section 9 of the root task `tests` (`user/tests/fastpath.zig`),
  compared with the reference, has a case for each condition that sends an
  IPC to the slowpath, with the rest in order, and for what the fastpath
  leaves behind (the reply cap, the endpoint's queue, registers, FPU, FS
  base). zeL4's halt report counts the IPCs that took the fastpath, and
  `tests` must have taken both halves (`ZEL4-FASTPATH-OK`; 61 calls and 44
  reply-receives on one core). `test-races-smp` has one more race: a page
  unmapped in an address space that a core entered by the fastpath.
- Planted bugs: 51, each a check or an effect removed. 48 are caught. The
  other three change no result: without the test for a valid VSpace cap
  (call and reply) the ASID test still refuses an empty one, and without the
  look at the grant right a call takes the slowpath for nothing. Eight were
  missed at first; three of those were gaps in the tests (a cap with grant
  but not write, a lookup that forgets the guard, the TLB bitmap), closed
  since, and two are the upstream bug above, which `regs` catches.
- All steps pass in Debug and ReleaseSafe, under KVM and the emulator
  (2026-12-20). After the last change, to `user/tests/fastpath.zig` alone,
  everything was run again in Debug under the emulator, and in the other
  three the steps that use that file.
- The reply to a thread whose fault is still recorded carries its saved
  `rsp`, which a system call does not save and a timer interrupt does, so the
  tests don't show it (one run in 24 differed).
- Hardware: the Ryzen 5 3600, from the USB stick, 2026-12-20 (IOMMU
  configuration, ReleaseSafe; photos of the screen). All five entries pass.
  `tests` ends with no failures and takes the fastpath as often as in QEMU
  (61 calls, 44 reply-receives); `hda` passes on both audio controllers.
  Only the end of each run is on the photos, so the rest of the output was
  not compared.
- Not tested: on hardware, the fastpath with several cores, `regs` and the
  benchmark (none is on the stick by default); a ready thread of the same
  priority as the one called or replied to, as which of them runs would
  depend on the timer.

## Userspace, drivers and the GPU

The kernel drives only what it needs itself: a debug serial port, timers and
interrupt controllers. Everything else, the GPU included, is a userspace
driver holding caps to device memory, interrupts and an IOSpace.

After M5 the userspace layers in order:

1. A Zig `libsel4` that is pleasant to use: typed capabilities, error unions
   instead of error codes, invocations as methods, raw stubs underneath.
2. An allocator layer over untyped memory and CSpace, then a
   `std.mem.Allocator` on top of it.
3. Process and thread spawning with ELF loading.
4. Platform services: ACPI and PCIe enumeration (ECAM), MSI-X routing, BAR
   mapping, DMA memory through the IOMMU.
5. Drivers: NVMe, a NIC and the GPU (M14, M18, M19), then a USB keyboard (M20).
6. A system that can be used: a core that starts the drivers as services, partitions and a
   file system on NVMe, and a console with a shell that starts programs from disk. Then TCP/IP and
   the GPU's graphics engine.

The GPU is the largest single item in the project and needs its own plan.
What NoGraphicsAPI requires (Vulkan 1.4-class bindless hardware with mesh
shaders) means AMD RDNA2 or newer, Nvidia RTX 20 or newer, or Intel Arc. On
Linux the library sits on a vendor Vulkan driver. On zeL4 there is none, so a
NoGraphicsAPI backend would talk to the hardware directly, which means:

- Card bring-up: firmware loading, power and clock management, display output.
  For AMD this is what the Linux `amdgpu` kernel driver does.
- GPU memory management and command submission.
- A shader compiler back end from SPIR-V (Slang's output) to the GPU's
  instruction set, which is what Mesa's ACO does for AMD.

A staged path that gets pixels early and defers the hardest work:

1. Framebuffer from the boot loader (GOP) for a console and software rendering.
2. `virtio-gpu` with Venus in QEMU, which forwards Vulkan to the host. This
   lets a zeL4 backend for `zig-nographicsapi` be developed and tested long
   before a native driver exists.
3. One native driver, for one GPU family you own: AMD's RDNA2 (M18, M19).

NoGraphicsAPI's model (GPU pointers, application-owned heaps, no binding
tables) is a good fit for a from-scratch driver because it needs far less API
surface than Vulkan. The hardware bring-up and the compiler are not reduced
by it.

## How porting is done

- Port function by function, keeping names, order and control flow close to
  the C. Idiomatic cleanup comes after conformance passes, when tests can
  catch regressions.
- `#ifdef CONFIG_X` becomes `if (config.x)` at comptime; arch selection is a
  comptime `switch` on the target in `arch.zig`.
- Kernel builds freestanding with the kernel code model, no red zone, no SSE
  or AVX in kernel code, safety checks on in Debug and `ReleaseSafe`.
- Assembly (entry, trap save/restore) goes in global `asm` blocks inside Zig
  files, next to the Zig code that uses it.
- Every milestone adds to `user/tests`, which runs on both kernels under QEMU
  from a `zig build` step and diffs serial output.

## Risks

- **No proofs.** Mitigation is differential testing and sel4test.
- **GPU scope.** A native driver for a modern GPU is a multi-year effort for a
  team on Linux. The staged path keeps the rest of the system useful without it.
- **New code without a reference:** AMD-Vi and boot-time feature selection
  have no C kernel behaviour to compare against.
- **Intel coverage is emulated** until an Intel machine is available.
- **Upstream drift.** Pinning to `c98d70adf` and keeping the tree shape close
  makes rebasing possible; it will still be manual.
- **Zig is pre-1.0.** Pin `minimum_zig_version` and upgrade deliberately.
- **Bitfield generator correctness.** Every kernel object layout depends on
  it, which is why M1 has round-trip tests before any kernel code uses it.

# zeL4

zeL4 is a port of the [seL4](https://sel4.systems) microkernel to
[Zig](https://ziglang.org): the kernel, its in-kernel drivers, `libsel4`, and
a Zig userspace, for modern x86_64 PCs. There is no C in it. The upstream C
kernel is built only as a test reference.

zeL4 is **seL4-compatible, not verified.** seL4's formal proofs are about its
C source and do not carry over to a reimplementation. zeL4 is instead checked
against the C kernel: the same programs run on both, under QEMU, and their
output must match line for line.

## Status

Ported from upstream seL4 at `c98d70adf`:

| Milestone | Status |
|---|---|
| M0. Build skeleton, reference kernel, stub root task | done |
| M1. Generators (`bfgen` for bitfields, `idlgen` for syscalls and invocations) | done |
| M2. Kernel boots to the idle thread with timer interrupts | done |
| M3. Object model and boot; the root task runs in user mode | done |
| M4. All system calls, invocations and IPC | done |
| M5. Zig libsel4, root-task runtime, first Zig root task | done |
| M6. seL4's own test suite (sel4test) | done |
| M7. Real hardware (GRUB/UEFI) | done on AMD (Ryzen 5 3600); not yet run on an Intel machine |
| M8. SMP | done |
| M9. IOMMU (Intel VT-d and AMD-Vi) | done; VT-d only under QEMU so far |

The kernel is built in three configurations: one core, SMP (four cores), and
one core with the IOMMU. All are non-MCS x86_64 and have the IPC fastpath. They
implement every system call, all object types (untyped retype, CNodes and the
capability derivation tree, TCBs, endpoints, notifications, reply caps, x86_64
paging structures, ASID pools, I/O ports, IOAPIC and MSI interrupts, domains),
fault delivery and preemption of long-running operations. MCS, VT-x and capDL
snapshots are not ported.

`PLAN.md` has the plan, and for each milestone what was checked, what was
found, how zeL4 differs from upstream and what is not yet tested.

## Hardware

x86-64-v3 plus FSGSBASE, SMEP, SMAP and XSAVEC: AMD Zen 1 or Intel Skylake
and later. GPUs that can run NoGraphicsAPI are a later userspace target.
Development and testing use QEMU (KVM and the emulator) with the `EPYC`,
`EPYC-Rome`, `Skylake-Client` and `Skylake-Server` CPU models; the hardware
runs were on a Ryzen 5 3600, booted from a USB stick (`zig build usb`).

## Building

Requirements:

- Zig 0.17.1
- QEMU (`qemu-system-x86_64`); KVM is used by default (`-Dkvm=false` for the
  emulator)
- For the reference comparisons: the upstream seL4 source at `../seL4`
  (`-Dsel4-src=...` for elsewhere), plus CMake, Ninja, the host's C compiler
  (the build host is x86_64) and Python 3. `tools/ref/build.sh` builds the
  reference kernel into `.ref/`; on first use it creates a Python venv there
  and installs seL4's generator dependencies with pip.

```sh
zig build            # the kernel, generators, libsel4 and root tasks
zig build qemu       # boot zeL4 with the stub root task
zig build qemu-ref   # the same on the reference C kernel
```

Release builds use `--release=safe`. The kernel image is
`zig-out/bin/zel4-kernel32.elf` (an ELF32 image for Multiboot 1 loaders such
as QEMU's `-kernel`). A root task is passed as the first boot module.

## Testing

| Step | Checks |
|---|---|
| `zig build test` | host unit tests of the tools |
| `zig build test-gen` | every generator against upstream's generators' output, the libsel4 stubs and types against the reference build's headers, the kernel config against the reference build's |
| `zig build test-kernel` | each root task on zeL4, on four CPU models |
| `zig build test-ref-cpus` | each root task on the reference kernel, on four CPU models |
| `zig build test-bootlog` | zeL4's output equals the reference kernel's, from the first boot message to the halt |
| `zig build test-sel4test` | seL4's test suite gives the same result for every test on zeL4 as on the reference kernel (opt-in: it fetches sel4test and its libraries from GitHub on first use) |

The SMP and IOMMU configurations have steps of their own, and `test-grub` boots
both kernels through GRUB and UEFI; `AGENTS.md` lists every step.

The root tasks used as tests are in `user/`:

- `stub`: prints a marker.
- `bidump`: prints the bootinfo frame and checks that thread state survives
  preemption.
- `tests`: several hundred system calls and invocations with every result
  printed, including errors, faults, IPC, thread switching, paging, real
  interrupts and deliberately malformed arguments.
- `hello`: a root task on libsel4 and the runtime that starts a thread and
  exchanges messages with it.
- `races`, `regs`, `dma`, `dma_clear` and `hda` (in `user/tests/`): races
  between cores, registers across an IPC, and devices behind an IOMMU.

A change is complete when all of them pass under KVM and the emulator, in Debug
and ReleaseSafe.

## Layout

```
build.zig, build/config.zig   build and kernel configuration
spec/                         seL4's .bf and .xml interface definitions
tools/                        generators (bfgen, idlgen) and test tools
kernel/                       the kernel, laid out like upstream src/
libsel4/                      Zig libsel4: types, syscalls, generated stubs
user/rt/                      root-task runtime: entry, TLS, threads, output
user/                         root tasks (stub, bidump, tests, hello, ipcbench)
```

`AGENTS.md` has the conventions for working on the code.

## Licence

As upstream: the kernel (`kernel/`) is GPL-2.0-only. `libsel4/`, `user/`,
`tools/` and the build files are BSD-2-Clause. Each file names its licence
and the upstream copyright it derives from.

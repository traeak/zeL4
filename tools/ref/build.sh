#!/bin/sh
# SPDX-License-Identifier: BSD-2-Clause
#
# Build the upstream C seL4 kernel for x86_64 pc99 as a test reference.
# Usage: build.sh <seL4-source> <out-dir> [patched]
# Creates <out-dir>/venv with seL4's Python generator dependencies and
# <out-dir>/build/kernel.elf. With "patched", builds instead a copy of the
# source with tools/ref/patches/*.patch applied (<out-dir>/src-patched) into
# <out-dir>/build-patched, for the GRUB/UEFI runs (PLAN.md, M7). With
# "patched-fb", tools/ref/fb-patches/*.patch too (the framebuffer console),
# in <out-dir>/src-patched-fb and <out-dir>/build-patched-fb, for the test
# machine. With "bench" or "bench-fastpath", the unpatched source without
# CONFIG_DEBUG_BUILD (printing kept), with the IPC fastpath off or on, in
# <out-dir>/build-bench or <out-dir>/build-bench-fastpath, for the IPC
# benchmark (zig build bench-ipc). With "smp", the unpatched source for
# four cores (CONFIG_MAX_NUM_NODES=4; upstream allows SMP only with one
# scheduling domain, so CONFIG_NUM_DOMAINS=1) in <out-dir>/build-smp, with
# its generator oracles in <out-dir>/oracle-smp (PLAN.md, M8). With
# "patched-smp", "patched" and "smp" together, in <out-dir>/build-patched-smp,
# and with "patched-fb-smp", "patched-fb" and "smp", in build-patched-fb-smp.
# With "patched-fb-bench" or "patched-fb-bench-fastpath", "patched-fb" and
# "bench" or "bench-fastpath" together, in <out-dir>/build-<variant>, for the
# IPC benchmark on the test machine.
# With "iommu", the unpatched source with VT-d (CONFIG_IOMMU) in
# <out-dir>/build-iommu, its generator oracles in <out-dir>/oracle-iommu
# (PLAN.md, M9). With "skim", the unpatched source with the SKIM window
# (CONFIG_KERNEL_SKIM_WINDOW, the Meltdown mitigation) in <out-dir>/build-skim,
# its generator oracles in <out-dir>/oracle-skim; with "smp-skim", "smp" and
# "skim" together in <out-dir>/build-smp-skim, oracles in <out-dir>/oracle-smp-skim;
# the upstream source is never modified. The config matches zeL4's v1 baseline:
# classic scheduler, IPC fastpath, single core, printing on, and the hardware baseline
# (AMD Zen 1 / Intel Skylake and later): fsgsbase instructions, XSAVEOPT (QEMU TCG lacks XSAVEC) with
# x87+SSE+AVX state, no PCID requirement.
set -eu
src=$(cd "$1" && pwd)
out=$2
variant=${3:-}
debug=ON
fastpath=ON
nodes=1
domains=16
iommu=OFF
skim=OFF
oracle="$out/oracle"
mkdir -p "$out"
out=$(cd "$out" && pwd)
# One at a time: builds of zig's run side by side, and CMake's temporary files
# are in the build directory.
exec 9>"$out/.build-lock"
flock 9
build="$out/build"

if [ "$variant" = patched-smp ] || [ "$variant" = patched-fb-smp ]; then
    nodes=4
    domains=1
fi
case $variant in
patched-fb-bench) debug=OFF; fastpath=OFF ;;
patched-fb-bench-fastpath) debug=OFF ;;
esac
if [ "$variant" = patched ] || [ "$variant" = patched-fb ] || [ "$variant" = patched-smp ] || [ "$variant" = patched-fb-smp ] ||
    [ "$variant" = patched-fb-bench ] || [ "$variant" = patched-fb-bench-fastpath ]; then
    here=$(cd "$(dirname "$0")" && pwd)
    patchfiles="$here/patches/*.patch"
    case $variant in patched-fb*) patchfiles="$patchfiles $here/fb-patches/*.patch" ;; esac
    psrc="$out/src-$variant"
    # Refresh the copy only when the source or a patch changes, so an
    # unchanged tree does not rebuild.
    stamp=$( (git -C "$src" rev-parse HEAD 2>/dev/null || true
              git -C "$src" status --porcelain 2>/dev/null || true
              cat $patchfiles) | sha256sum | cut -d' ' -f1)
    if [ "$(cat "$psrc/.zel4-stamp" 2>/dev/null || true)" != "$stamp" ]; then
        rm -rf "$psrc"
        mkdir -p "$psrc"
        tar -C "$src" --exclude=.git -cf - . | tar -C "$psrc" -xf -
        for p in $patchfiles; do
            patch -s -p1 -d "$psrc" <"$p"
        done
        echo "$stamp" >"$psrc/.zel4-stamp"
    fi
    src=$psrc
    build="$out/build-$variant"
elif [ "$variant" = bench ] || [ "$variant" = bench-fastpath ]; then
    debug=OFF
    [ "$variant" = bench ] && fastpath=OFF
    build="$out/build-$variant"
elif [ "$variant" = smp ]; then
    nodes=4
    domains=1
    build="$out/build-smp"
    oracle="$out/oracle-smp"
elif [ "$variant" = iommu ]; then
    iommu=ON
    build="$out/build-iommu"
    oracle="$out/oracle-iommu"
elif [ "$variant" = smp-skim ]; then
    nodes=4
    domains=1
    skim=ON
    build="$out/build-smp-skim"
    oracle="$out/oracle-smp-skim"
elif [ "$variant" = skim ]; then
    skim=ON
    build="$out/build-skim"
    oracle="$out/oracle-skim"
elif [ -n "$variant" ]; then
    echo "build.sh: unknown variant '$variant'" >&2
    exit 2
fi

if [ ! -x "$out/venv/bin/python3" ]; then
    python3 -m venv "$out/venv"
    "$out/venv/bin/pip" install -q --disable-pip-version-check \
        ply jinja2 pyyaml jsonschema lxml pyfdt six future typing_extensions
fi
PATH="$out/venv/bin:$PATH"
export PATH

# Configure every run so flag changes here take effect on an existing build.
mkdir -p "$build"
cmake -S "$src" -B "$build" -G Ninja \
        -C "$src/configs/X64_verified.cmake" \
        -DCROSS_COMPILER_PREFIX= \
        -DKernelVerificationBuild=OFF \
        -DKernelDebugBuild=$debug \
        -DKernelPrinting=ON \
        -DKernelFastpath=$fastpath \
        -DKernelFSGSBase=inst \
        -DKernelSupportPCID=OFF \
        -DKernelSkimWindow=$skim \
        -DKernelIOMMU=$iommu \
        -DKernelMaxNumNodes=$nodes \
        -DKernelNumDomains=$domains \
        -DKernelRootCNodeSizeBits=13 \
        -DKernelMaxNumBootinfoUntypedCaps=230 \
        -DKernelXSave=XSAVEOPT \
        -DKernelXSaveFeatureSet=7 \
        -DKernelXSaveSize=832 >/dev/null
# libsel4's generated headers, which test-libsel4 and test-stubs read, are
# built explicitly: kernel.elf does not need them.
ninja -C "$build" kernel.elf \
    libsel4/include/sel4/shared_types.pbf \
    libsel4/sel4_arch_include/x86_64/sel4/sel4_arch/types.pbf \
    libsel4/include/sel4/shared_types_gen.h \
    libsel4/sel4_arch_include/x86_64/sel4/sel4_arch/types_gen.h \
    libsel4/include/sel4/syscall.h \
    libsel4/include/sel4/invocation.h \
    libsel4/arch_include/x86/sel4/arch/invocation.h \
    libsel4/sel4_arch_include/x86_64/sel4/sel4_arch/invocation.h \
    libsel4/include/interfaces/sel4_client.h >/dev/null

# The generator oracles come from the unpatched build only.
[ -n "$variant" ] && [ "$variant" != smp ] && [ "$variant" != iommu ] && [ "$variant" != skim ] && exit 0

# Oracles for zeL4's generators, in <out-dir>/oracle: unpruned bitfield headers
# (the kernel build prunes unused accessors), the preprocessed .bf inputs, and
# the build's record of its config. tools/idlgen's oracle is the build's own
# gen_headers/ directory.
b="$build"
o="$oracle"
mkdir -p "$o"
bf() { # <environment> <preprocessed .bf> <name>
    cp "$b/$2" "$o/$3.pbf"
    python3 "$src/tools/bitfield_gen.py" --environment "$1" "$b/$2" "$o/$3_gen.h"
}
bf sel4    generated/arch/object/structures.bf.pbf                 structures
bf sel4    generated/plat_mode/machine/hardware.bf.pbf            hardware
bf sel4    generated/sel4/shared_types.bf.pbf                      shared_types
bf libsel4 libsel4/include/sel4/shared_types.pbf                   libsel4_shared_types
bf libsel4 libsel4/sel4_arch_include/x86_64/sel4/sel4_arch/types.pbf libsel4_sel4_arch_types
cp "$b/gen_config/kernel/gen_config.json" "$o/kernel_config.json"

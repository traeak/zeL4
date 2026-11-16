#!/bin/sh
# SPDX-License-Identifier: BSD-2-Clause
#
# Build the upstream C seL4 kernel for x86_64 pc99 as a test reference.
# Usage: build.sh <seL4-source> <out-dir>
# Creates <out-dir>/venv with seL4's Python generator dependencies and
# <out-dir>/build/kernel.elf. The config matches zeL4's v1 baseline:
# classic scheduler, single core, printing on, and the hardware baseline
# (AMD Zen 1 / Intel Skylake and later): fsgsbase instructions, XSAVEOPT (QEMU TCG lacks XSAVEC) with
# x87+SSE+AVX state, no PCID requirement.
set -eu
src=$(cd "$1" && pwd)
out=$2
mkdir -p "$out"
out=$(cd "$out" && pwd)

if [ ! -x "$out/venv/bin/python3" ]; then
    python3 -m venv "$out/venv"
    "$out/venv/bin/pip" install -q --disable-pip-version-check \
        ply jinja2 pyyaml jsonschema lxml pyfdt six future typing_extensions
fi
PATH="$out/venv/bin:$PATH"
export PATH

# Configure every run so flag changes here take effect on an existing build.
mkdir -p "$out/build"
cmake -S "$src" -B "$out/build" -G Ninja \
        -C "$src/configs/X64_verified.cmake" \
        -DCROSS_COMPILER_PREFIX= \
        -DKernelVerificationBuild=OFF \
        -DKernelDebugBuild=ON \
        -DKernelPrinting=ON \
        -DKernelFastpath=OFF \
        -DKernelFSGSBase=inst \
        -DKernelSupportPCID=OFF \
        -DKernelSkimWindow=OFF \
        -DKernelIOMMU=OFF \
        -DKernelMaxNumNodes=1 \
        -DKernelMaxNumBootinfoUntypedCaps=230 \
        -DKernelXSave=XSAVEOPT \
        -DKernelXSaveFeatureSet=7 \
        -DKernelXSaveSize=832 >/dev/null
ninja -C "$out/build" kernel.elf >/dev/null

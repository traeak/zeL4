#!/bin/sh
# SPDX-License-Identifier: BSD-2-Clause
#
# Build sel4test (from sel4test-fetch.sh) for x86_64 pc99 with exactly the
# kernel config of the reference build (build.sh), which is zeL4's config.
# sel4test's own settings are overridden (Sel4testAllowSettingsOverride) and
# every Kernel* value is given here; the resulting gen_config.json must
# equal the reference build's, or the build fails.
#
# Usage: sel4test-build.sh <sel4test-tree> <ref-out-dir> [smp | iommu | <build-dir> -DX=Y...]
# <ref-out-dir> is build.sh's output (its venv and oracle/kernel_config.json).
# Produces <build-dir>/images/{kernel,sel4test-driver-image}-x86_64-pc99
# (<build-dir> defaults to <sel4test-tree>/build). With "smp", the config of
# the SMP reference (build.sh smp: four cores, one domain) in
# <sel4test-tree>/build-smp, checked against oracle-smp; with "iommu", that of
# the IOMMU reference (build.sh iommu) in <sel4test-tree>/build-iommu, checked
# against oracle-iommu. Extra -D options, for experiments, override the ones
# below and skip the config check.
set -eu
tree=$(cd "$1" && pwd)
ref=$(cd "$2" && pwd)
bdir=${3:-$tree/build}
nodes=1
domains=16
iommu=OFF
oracle="$ref/oracle"
if [ "$bdir" = smp ]; then
    bdir="$tree/build-smp"
    nodes=4
    domains=1
    oracle="$ref/oracle-smp"
elif [ "$bdir" = iommu ]; then
    bdir="$tree/build-iommu"
    iommu=ON
    oracle="$ref/oracle-iommu"
fi
shift 2
[ $# -eq 0 ] || shift

"$ref/venv/bin/pip" install -q --disable-pip-version-check \
    pyelftools libarchive-c protobuf grpcio-tools sortedcontainers
PATH="$ref/venv/bin:$PATH"
export PATH

mkdir -p "$bdir"
cd "$bdir"
"$tree/init-build.sh" \
        -DPLATFORM=x86_64 \
        -DSel4testAllowSettingsOverride=ON \
        -DSIMULATION=ON \
        -DSel4testSimulation=ON \
        -DSel4testHaveCache=OFF \
        -DHardwareDebugAPI=OFF \
        -DLibSel4TestPrintXML=OFF \
        -DCMAKE_BUILD_TYPE=Debug \
        -DKernelSel4Arch=x86_64 \
        -DKernelPlatform=pc99 \
        -DKernelVerificationBuild=OFF \
        -DKernelDebugBuild=ON \
        -DKernelPrinting=ON \
        -DKernelIsMCS=OFF \
        -DKernelMaxNumNodes=$nodes \
        -DKernelOptimisation=-O2 \
        -DKernelRetypeFanOutLimit=256 \
        -DKernelBenchmarks=none \
        -DKernelDangerousCodeInjection=OFF \
        -DKernelFastpath=OFF \
        -DKernelNumDomains=$domains \
        -DKernelRootCNodeSizeBits=13 \
        -DKernelMaxNumBootinfoUntypedCaps=230 \
        -DKernelFSGSBase=inst \
        -DKernelSupportPCID=OFF \
        -DKernelSkimWindow=OFF \
        -DKernelIOMMU=$iommu \
        -DKernelFPU=XSAVE \
        -DKernelXSave=XSAVEOPT \
        -DKernelXSaveFeatureSet=7 \
        -DKernelXSaveSize=832 \
        "$@" >cmake.log 2>&1 || { tail -30 cmake.log; exit 1; }

want="$oracle/kernel_config.json"
got="$bdir/kernel/gen_config/kernel/gen_config.json"
if [ $# -eq 0 ] && ! cmp -s "$want" "$got"; then
    echo "sel4test-build: kernel config differs from the reference build:" >&2
    diff "$want" "$got" >&2 || true
    exit 1
fi

ninja >ninja.log 2>&1 || { grep -m 20 -B2 -A8 'error\|FAILED' ninja.log; exit 1; }
ls -l images

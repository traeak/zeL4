#!/bin/sh
# SPDX-License-Identifier: BSD-2-Clause
#
# Make a copy of the sel4test tree (from sel4test-fetch.sh) with
# tools/ref/sel4test-patches/*.patch applied, for the GRUB/UEFI runs
# (PLAN.md, M7); the fetched tree is never modified.
#
# Usage: sel4test-patch.sh <sel4test-tree> <out-dir>
# The copy is remade, and its build directories removed, only when a
# project's revision or a patch changes; sel4test-build.sh then builds it.
set -eu
tree=$(cd "$1" && pwd)
out=$2
patches=$(cd "$(dirname "$0")/sel4test-patches" && pwd)

stamp=$( (cat "$tree"/projects/*/.zel4-rev "$tree"/tools/*/.zel4-rev
          readlink "$tree/kernel"
          cat "$patches"/*.patch) | sha256sum | cut -d' ' -f1)
if [ "$(cat "$out/.zel4-stamp" 2>/dev/null || true)" = "$stamp" ]; then
    exit 0
fi
# A removed patch would leave its files older than the build's outputs, so
# the build goes too.
rm -rf "$out"
mkdir -p "$out"
tar -C "$tree" --exclude='./build*' -cf - . | tar -C "$out" -xf -
for p in "$patches"/*.patch; do
    patch -s -p1 -d "$out" <"$p"
done
echo "$stamp" >"$out/.zel4-stamp"

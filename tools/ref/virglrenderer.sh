#!/bin/sh
# SPDX-License-Identifier: BSD-2-Clause
#
# Fetch virglrenderer and build it with Venus, for the tests that send Vulkan
# commands through QEMU's virtio-gpu (PLAN.md, M16): distributions may build it
# without, and QEMU's device then answers nothing. Nothing is installed outside
# <out-dir>; the tests point QEMU at it with LD_LIBRARY_PATH, and it at its
# render server with RENDER_SERVER_EXEC_PATH.
#
# Usage: virglrenderer.sh <out-dir>
# Creates <out-dir>/lib and <out-dir>/libexec/virgl_render_server. Needs meson,
# ninja, a C compiler, Python's yaml, and the headers of libepoxy, libdrm and
# Mesa's gbm. Does nothing if this version is there.
set -eu

VERSION=1.3.0
# Of the archive once unpacked: the servers compress the same archive in
# different ways, and not always as its name says.
TAR_SHA256=dd03060a74c49831835d9a980b2f5cda2b6a7c280f98c07708c7b6587ab4a392
URLS="https://gitlab.freedesktop.org/virgl/virglrenderer/-/archive/$VERSION/virglrenderer-$VERSION.tar.gz
https://sources.voidlinux.org/virglrenderer-$VERSION/virglrenderer-$VERSION.tar.gz"

out=$1
mkdir -p "$out"
out=$(cd "$out" && pwd)
stamp="$VERSION $TAR_SHA256 $out"
if [ "$(cat "$out/.zel4-rev" 2>/dev/null)" = "$stamp" ]; then
    exit 0
fi
for tool in meson ninja curl; do
    command -v $tool >/dev/null || { echo "virglrenderer: needs $tool" >&2; exit 1; }
done

rm -rf "$out"
mkdir -p "$out/work"
cd "$out/work"

unpack() {
    gzip -dc "$1" 2>/dev/null || bzip2 -dc "$1" 2>/dev/null
}
got=
for url in $URLS; do
    curl -fsSL --max-time 300 -o archive "$url" || continue
    unpack archive >source.tar || continue
    if [ "$(sha256sum <source.tar | cut -d' ' -f1)" = "$TAR_SHA256" ]; then
        got=$url
        break
    fi
    echo "virglrenderer: what $url has is not version $VERSION as expected" >&2
done
if [ -z "$got" ]; then
    echo "virglrenderer: could not fetch version $VERSION" >&2
    exit 1
fi
tar xf source.tar

meson setup build "virglrenderer-$VERSION" --prefix="$out" --libdir=lib \
    --buildtype=release -Dvenus=true >meson.log 2>&1 || { tail -20 meson.log >&2; exit 1; }
ninja -C build install >ninja.log 2>&1 || { tail -20 ninja.log >&2; exit 1; }
cd "$out"
rm -rf work
echo "$stamp" >.zel4-rev
echo "virglrenderer: $VERSION with Venus, from $got"

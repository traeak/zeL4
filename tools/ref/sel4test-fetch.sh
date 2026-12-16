#!/bin/sh
# SPDX-License-Identifier: BSD-2-Clause
#
# Fetch the sel4test project tree for the seL4 commit zeL4 is ported from,
# without Google's `repo` tool: each project of sel4test-manifest at
# MANIFEST_REV is cloned at its pinned revision, and the manifest's
# linkfiles are made by hand. The kernel is the local seL4 checkout.
# opensbi (RISC-V only) is skipped.
#
# Usage: sel4test-fetch.sh <seL4-source> <out-dir>
# Creates <out-dir>/ as a repo-style tree (kernel/, projects/, tools/);
# each project records its revision in .zel4-rev instead of a .git.
set -eu

# sel4test-manifest commit whose seL4.git revision is c98d70adf.
MANIFEST_REV=48936c9
SEL4_REV=c98d70adf15e8be7d3b99085c28d057069ba7155
GH=https://github.com

src=$(cd "$1" && pwd)
out=$2
mkdir -p "$out"
out=$(cd "$out" && pwd)

head=$(git -C "$src" rev-parse HEAD)
if [ "$head" != "$SEL4_REV" ]; then
    echo "sel4test-fetch: $src is at $head, not $SEL4_REV" >&2
    exit 1
fi
if [ -n "$(git -C "$src" status --porcelain --untracked-files=no)" ]; then
    echo "sel4test-fetch: $src has local changes" >&2
    exit 1
fi

# name path url revision
projects() {
    cat <<EOF
musllibc projects/musllibc $GH/seL4/musllibc.git b0005f86fecbd6d0257b15363a5b013446914265
nanopb tools/nanopb $GH/nanopb/nanopb.git cad3c18ef15a663e30e3e43e3a752b66378adec1
seL4_libs projects/seL4_libs $GH/seL4/seL4_libs.git 262a34dcb2f3285be01df9e5404d911132d567a6
seL4_tools tools/seL4 $GH/seL4/seL4_tools.git 6493e0c6fab360eb81a8115a49c9ca7bc280c48a
sel4_projects_libs projects/sel4_projects_libs $GH/seL4/sel4_projects_libs.git b9137c0d905ce966a02b1c9a0c6c0e4beb48223b
sel4runtime projects/sel4runtime $GH/seL4/sel4runtime.git 86489cf6efab9f314964e79468c036e9035394c7
sel4test projects/sel4test $GH/seL4/sel4test.git 4df60a858e83e8a936faeb3fb7960ead2886382b
util_libs projects/util_libs $GH/seL4/util_libs.git ef49a397b7044fc38b609a99a8c6265a97913b8e
EOF
}

projects | while read -r name path url rev; do
    d="$out/$path"
    if [ "$(cat "$d/.zel4-rev" 2>/dev/null)" = "$rev" ]; then
        continue
    fi
    rm -rf "$d"
    mkdir -p "$d"
    git -C "$d" init -q
    git -C "$d" fetch -q --depth 1 "$url" "$rev"
    git -C "$d" -c advice.detachedHead=false checkout -q FETCH_HEAD
    # repo leaves .git as a file; some builds (musllibc) `rm -f` it. Keep
    # only the revision.
    rm -rf "$d/.git"
    echo "$rev" >"$d/.zel4-rev"
    echo "sel4test-fetch: $name at $rev"
done

# The kernel: the local checkout, as repo would place it.
ln -sfn "$src" "$out/kernel"
# The manifest's linkfiles.
ln -sfn tools/seL4/cmake-tool/init-build.sh "$out/init-build.sh"
ln -sfn tools/seL4/cmake-tool/griddle "$out/griddle"
ln -sfn projects/sel4test/easy-settings.cmake "$out/easy-settings.cmake"

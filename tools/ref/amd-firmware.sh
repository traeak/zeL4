#!/bin/sh
# SPDX-License-Identifier: BSD-2-Clause
#
# Fetch AMD's firmware for the card user/amdgpu drives (PLAN.md, M18): Navi 24, "Beige
# Goby" in Linux. It is AMD's, not part of this repository: its licence, which is
# fetched with it, lets it be copied as it is, together with that licence, and
# forbids taking it apart. Only the headers in front, whose form Linux's driver
# publishes, are read here.
#
# Usage: amd-firmware.sh <out-dir>
# Creates <out-dir>/beige_goby_*.bin and <out-dir>/LICENSE.amdgpu. Needs curl. Does nothing
# if this version is there.
set -eu

# A release of linux-firmware. The sums, not the servers, say that the files are the right ones.
VERSION=20260810
FILES="572872598565dc3513470de971a32bf9db301f47afeef3636345eadae33b2eee  LICENSE.amdgpu
13aecf0a22dbc3071ade01355b27a4f90a0f46fc699064ab63e08392e65bbeab  beige_goby_ce.bin
3d8934f70fa186d8bd95b41a5c7e0614ccdb68daeff390682b4ddb1a255063b5  beige_goby_dmcub.bin
a133027a81b728409ffcd38ca1d37b87c40f24d1d336697ff80b04ff36b6287c  beige_goby_me.bin
387f8d2926c8b81cc87a6a200879ba334a373aa04f757d233c2af8b4a3b005fa  beige_goby_mec.bin
387f8d2926c8b81cc87a6a200879ba334a373aa04f757d233c2af8b4a3b005fa  beige_goby_mec2.bin
3b655d0dea35ccbd1352414e64bc933f7ff4f84eda40b382681863fa35c20a85  beige_goby_pfp.bin
9208c221ef15175cd52c66c0473f603544e5cff2c2d00914dadd6913ef5f2c03  beige_goby_rlc.bin
61c4352b22f28f493ced87d1725fc2c3f985fb3889ae8da13da91bc507683f60  beige_goby_sdma.bin
f3489486b8cbd2e4cb5298cd5fbc8a90f1d885e07f8bd356addafad0be5303d5  beige_goby_smc.bin
cdee142c0f33d9a3f956edf04019a11a4dd3a1c48eea6da91913fafa045857f0  beige_goby_sos.bin
03494e29ada34b58340d8bceb167e20dfb0cf6ef339c984e36d968abf7da90fa  beige_goby_ta.bin
9f20bd69902291095f00d2315c5db4f0ae1c06ee45ef0738abb15e2f23a2ee98  beige_goby_vcn.bin"
CGIT=https://git.kernel.org/pub/scm/linux/kernel/git/firmware/linux-firmware.git/plain
GITLAB=https://gitlab.com/kernel-firmware/linux-firmware/-/raw

out=$1
mkdir -p "$out"
cd "$out"
if echo "$FILES" | sha256sum -c --status 2>/dev/null; then
    exit 0
fi
command -v curl >/dev/null || { echo "amd-firmware: needs curl" >&2; exit 1; }

echo "$FILES" | while read -r sum name; do
    case $name in
    LICENSE*) path=LICENSES/$name ;;
    *) path=amdgpu/$name ;;
    esac
    got=
    for url in "$GITLAB/$VERSION/$path" "$CGIT/$path?h=$VERSION"; do
        curl -fsSL --max-time 300 -o part "$url" || continue
        if [ "$(sha256sum <part | cut -d' ' -f1)" = "$sum" ]; then
            got=$url
            break
        fi
        echo "amd-firmware: what $url has is not $name of $VERSION as expected" >&2
    done
    [ -n "$got" ] || { echo "amd-firmware: could not fetch $name of $VERSION" >&2; exit 1; }
    mv part "$name"
done
rm -f part
echo "$FILES" | sha256sum -c --quiet

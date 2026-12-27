#!/bin/bash
# Rebuilds MtkWirelessWifi, the executable kept beside this script, from Dino-VN/MtkWireless 1.1.3 (GPL-2.0) plus
# group-rx.patch. Needs Xcode and rustup. build-efi.sh uses the built copy, so making a stick needs neither.
# Usage: ./build.sh [work folder]
set -euo pipefail
cd "$(dirname "$0")"
HERE=$PWD; W=${1:-${TMPDIR:-/tmp}/MtkWireless-1.1.3}
rm -rf "$W"; git clone -q https://github.com/Dino-VN/MtkWireless "$W"; cd "$W"
git checkout -q 424f976f85b606f6b73b05e9a1f3db6c9c0fa30c   # tag v1.1.3
git apply "$HERE/group-rx.patch"
bash scripts/bootstrap.sh
# Upstream's build ends with a check against this Mac's own kernel, which fails on an Apple-silicon Mac; the driver
# is built before that step, so its exit status says nothing here.
bash scripts/build.sh Release || true
B=build/Release/MtkWirelessWifi.kext/Contents/MacOS/MtkWirelessWifi
[ -f "$B" ] || { echo "the build produced no driver"; exit 1; }
# upstream's own rule: kernel code must not touch SSE or x87 state
! xcrun otool -tV "$B" | grep -qE '%[xyz]mm[0-9]|[[:space:]]f(ld|st|add|mul|div)' || { echo "SSE/x87 instructions in the driver"; exit 1; }
cp "$B" "$HERE/MtkWirelessWifi"
echo "built: md5 $(md5 -q "$HERE/MtkWirelessWifi")"

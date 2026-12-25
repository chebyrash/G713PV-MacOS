#!/bin/bash
# Builds FCHWatchdog.kext (x86_64) with Xcode's compiler. Usage: ./build.sh [output directory]
# Without an argument it refreshes the built copy kept beside the source, which build-efi.sh uses (so making a stick
# does not need Xcode).
set -euo pipefail
cd "$(dirname "$0")"
OUT=${1:-.}
SDK=$(xcrun --sdk macosx --show-sdk-path)
K=$SDK/System/Library/Frameworks/Kernel.framework
ID=io.github.chebyrash.FCHWatchdog
FLAGS=(-arch x86_64 -mmacosx-version-min=11.0 -Os -Wall -Werror -mkernel -fno-builtin -fno-common -nostdinc
  -DKERNEL -DKERNEL_PRIVATE -DDRIVER_PRIVATE -DAPPLE -DNeXT
  -isystem "$K/Headers" -isystem "$K/PrivateHeaders" -isystem "$(xcrun clang -print-resource-dir)/include" ${FCHWDT_FLAGS:-})

T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
# the record every kext carries: its name, version and entry points
cat > "$T/info.c" <<EOF
#include <mach/mach_types.h>
extern kern_return_t _start(kmod_info_t *ki, void *data);
extern kern_return_t _stop(kmod_info_t *ki, void *data);
__attribute__((visibility("default"))) KMOD_EXPLICIT_DECL($ID, "1.0.0", _start, _stop)
__private_extern__ kmod_start_func_t *_realmain = 0;
__private_extern__ kmod_stop_func_t *_antimain = 0;
__private_extern__ int _kext_apple_cc = __APPLE_CC__;
EOF
xcrun clang "${FLAGS[@]}" -c "$T/info.c" -o "$T/info.o"
xcrun clang++ "${FLAGS[@]}" -std=gnu++17 -fno-exceptions -fno-rtti -fapple-kext -c FCHWatchdog.cpp -o "$T/wdt.o"

B=$OUT/FCHWatchdog.kext/Contents
rm -rf "$OUT/FCHWatchdog.kext"; mkdir -p "$B/MacOS"
xcrun clang++ -arch x86_64 -mmacosx-version-min=11.0 -nostdlib -Xlinker -kext -L"$SDK/usr/lib" \
  "$T/wdt.o" "$T/info.o" -lkmodc++ -lkmod -lcc_kext -o "$B/MacOS/FCHWatchdog"
cp Info.plist "$B/Info.plist"
echo "built $OUT/FCHWatchdog.kext"

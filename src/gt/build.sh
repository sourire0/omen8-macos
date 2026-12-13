#!/bin/sh
set -eu
cd "$(dirname "$0")"
sdk=$(xcrun --show-sdk-path)
output="../installGT"
kext="$output/OmenGT.kext"
bundle="$kext/Contents"
mkdir -p "$bundle/MacOS"
xcrun clang++ -arch x86_64 -mmacosx-version-min=15.0 -DKERNEL -DKERNEL_EXTENSION -mkernel -fapple-kext \
  -nostdinc -isystem "$sdk/System/Library/Frameworks/Kernel.framework/Headers" \
  -Wall -Wextra -Werror -Wno-deprecated-declarations -c OmenGT.cpp -o "$output/OmenGT.o"
xcrun ld -arch x86_64 -kext -undefined dynamic_lookup -o "$bundle/MacOS/OmenGT" "$output/OmenGT.o"
cp Info.plist "$bundle/Info.plist"
plutil -lint "$bundle/Info.plist"
file "$bundle/MacOS/OmenGT"
codesign --force --sign - "$kext"
codesign --verify --strict "$kext"

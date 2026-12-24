#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/zig.sh
archive=$(bash scripts/build.sh --darwin-sdk)
work=$(mktemp -d "$PWD/.cache/tests.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
unzip -q "$archive" 'ghostty-vt.xcframework/macos-arm64_x86_64/*' -d "$work"
vt=$work/ghostty-vt.xcframework/macos-arm64_x86_64
abi_module native "$vt/Headers" "$work/abi.zig"
zig test -lc --dep abi -Mroot=src/plugin.zig -Mabi="$work/abi.zig" \
    "$vt/libghostty-vt.a" -framework Foundation -framework CoreFoundation -framework CoreGraphics -framework ImageIO -lz

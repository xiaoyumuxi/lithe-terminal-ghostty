#!/usr/bin/env bash
# Runs the probe with AddressSanitizer and UBSan, and the built library as an Intel process under Rosetta.
# Run scripts/build.sh darwin first. The prebuilt libghostty-vt itself is not instrumented.
set -euo pipefail
cd "$(dirname "$0")/.."
archives=(.cache/download/ghostty-vt-*.xcframework.zip)
work=$(mktemp -d .cache/sanitize.XXXXXXXX)
trap 'rm -rf "$work"' EXIT
unzip -q "${archives[0]}" 'ghostty-vt.xcframework/macos-arm64_x86_64/*' -d "$work"
vt=$work/ghostty-vt.xcframework/macos-arm64_x86_64
flags=(-g -O1 -fsanitize=address,undefined -fno-sanitize-recover=undefined)
clang "${flags[@]}" -DGHOSTTY_STATIC '-DGHOSTTY_VT_VERSION="1.1.0"' -Iabi -I"$vt/Headers" -fobjc-arc -dynamiclib src/*.c src/*.m \
    "$vt/libghostty-vt.a" -framework Foundation -framework CoreGraphics -framework ImageIO -lz -o "$work/terminal.dylib"
clang "${flags[@]}" -std=gnu17 -Iabi tests/probe.c -o "$work/probe"
"$work/probe" "$work/terminal.dylib"
clang -arch x86_64 -std=gnu17 -Iabi tests/probe.c -o "$work/probe86"
"$work/probe86" dist/darwin/lib/terminal.dylib

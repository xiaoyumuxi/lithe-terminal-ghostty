#!/usr/bin/env bash
# Runs the probe with AddressSanitizer and UBSan, and the built library as an Intel process under Rosetta.
# Run scripts/build.sh darwin first. The prebuilt libghostty-vt itself is not instrumented.
set -euo pipefail
cd "$(dirname "$0")/.."
archive=$(bash scripts/build.sh --darwin-sdk)
work=$(mktemp -d .cache/sanitize.XXXXXXXX)
trap 'rm -rf "$work"' EXIT
unzip -q "$archive" 'ghostty-vt.xcframework/macos-arm64_x86_64/*' -d "$work"
vt=$work/ghostty-vt.xcframework/macos-arm64_x86_64
flags=(-g -O1 "-fsanitize=address,undefined" -fno-sanitize-recover=undefined)
# Zig has no -fsanitize=address frontend switch. Retain Zig's runtime safety
# checks and instrument its LLVM IR, not just the C host. Use LLVM matching Zig.
source scripts/zig.sh
if [[ -z ${LLVM_BIN:-} ]]; then
    for dir in /opt/homebrew/opt/llvm@22/bin /usr/local/opt/llvm@22/bin; do
        if [[ -x $dir/opt ]]; then LLVM_BIN=$dir; break; fi
    done
fi
llvm=${LLVM_BIN:-$(dirname "$(command -v opt)")}
for tool in clang opt llc; do
    [[ -x $llvm/$tool ]] || { echo "Set LLVM_BIN to the LLVM 22 bin directory (missing $tool)" >&2; exit 1; }
done
cpu=$(uname -m)
[[ $cpu != arm64 ]] || cpu=aarch64
abi_module "$cpu-macos.13.0" "$vt/Headers" "$work/abi.zig"
zig build-obj -target "$cpu-macos.13.0" -lc -O ReleaseSafe -fllvm -fPIC -fno-emit-bin -femit-llvm-ir="$work/plugin.ll" \
    --dep abi -Mroot=src/plugin.zig -Mabi="$work/abi.zig"
# Mark definitions only (not imports or intrinsics) for the ASan pass.
sed -E '/^define /s/ \#[0-9]+/ sanitize_address&/' "$work/plugin.ll" | \
    "$llvm/opt" -passes=asan -o "$work/checked.bc"
"$llvm/llc" -relocation-model=pic -filetype=obj "$work/checked.bc" -o "$work/checked.o"
nm -u "$work/checked.o" | grep '__asan_report_' > /dev/null
"$llvm/clang" "${flags[@]}" -dynamiclib "$work/checked.o" "$vt/libghostty-vt.a" \
    -framework Foundation -framework CoreFoundation -framework CoreGraphics -framework ImageIO -lz -o "$work/terminal.dylib"
"$llvm/clang" "${flags[@]}" -std=gnu17 -Iabi tests/probe.c -o "$work/probe"
"$work/probe" "$work/terminal.dylib"
clang -arch x86_64 -std=gnu17 -Iabi tests/probe.c -o "$work/probe86"
"$work/probe86" dist/darwin/lib/terminal.dylib

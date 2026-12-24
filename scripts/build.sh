#!/usr/bin/env bash
# Builds packages to install from disk (dist/<target>) and a zip of each, on macOS.
#   scripts/build.sh [darwin] [linux-x64] [windows-x64]     all three without a name
# Requires Zig 0.17.1 and Xcode command line tools.
set -euo pipefail
cd "$(dirname "$0")/.."
root=$PWD

vt_version=1.1.0
vt_url=https://release.files.ghostty.org/libghostty-vt/$vt_version
viva_sha=2d2aecb2bae0d71a8657feda4a51298832290fc41cacc7e893e793ed0fddfd13
abi_sha=64fd1cf080817bc9a18100156213ef55e61980c9b967f6c4f93581b2f66305c3
id=io.github.xiaoyumuxi.terminal-ghostty

check() { # file, SHA-256
    [[ $(shasum -a 256 "$1" | cut -d' ' -f1) == "$2" ]] || { echo "SHA-256 mismatch: $1" >&2; exit 1; }
}
fetch() { # file of the release, SHA-256; the path goes to $archive
    archive=$root/.cache/download/$1
    if [[ ! -f $archive ]]; then
        mkdir -p "$root/.cache/download"
        curl -fL --retry 3 -o "$archive.part" "$vt_url/$1"
        check "$archive.part" "$2"
        mv "$archive.part" "$archive"
    fi
    check "$archive" "$2"
}
check abi/viva.h "$viva_sha"
check abi/lithe_native_terminal.h "$abi_sha"
version=$(plutil -extract version raw -o - plugin.json.in)
mkdir -p .cache dist
work=$(mktemp -d "$root/.cache/build.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
warnings=(-Wall -Wextra -Werror)
source scripts/zig.sh

fetch_dependencies() { fetch "libghostty-vt-$vt_version-deps.tar.gz" a4165a3ad16193a0740eb77d1b1379d43cfd90f42d42a89bf74ce21794eb5ac8; }

fetch_darwin() { fetch "ghostty-vt-$vt_version.xcframework.zip" b5f38b438b152a9814ecb17b97b8303e61a56533613034f4486af4395def236a; }

# Native tests share the exact pinned archive with the packaging step.
if [[ $# == 1 && $1 == --darwin-sdk ]]; then
    fetch_darwin
    printf '%s\n' "$archive"
    exit 0
fi

darwin() {
    local arch cpu vt
    fetch_darwin
    unzip -q "$archive" 'ghostty-vt.xcframework/macos-arm64_x86_64/*' -d "$out"
    vt=$out/ghostty-vt.xcframework/macos-arm64_x86_64
    for arch in arm64 x86_64; do
        cpu=$arch
        [[ $arch != arm64 ]] || cpu=aarch64
        plugin_object "$cpu-macos.13.0" "$vt/Headers" "$out/$arch.o"
        clang -arch "$arch" -mmacosx-version-min=13.0 -dynamiclib -install_name @rpath/terminal.dylib \
            "$out/$arch.o" "$vt/libghostty-vt.a" -framework Foundation -framework CoreFoundation \
            -framework CoreGraphics -framework ImageIO -lz -Wl,-dead_strip -Wl,-x \
            -Wl,-exported_symbol,_viva_plugin_open '-Wl,-exported_symbol,_lithe_native_terminal_*' -o "$out/$arch.dylib"
    done
    lipo -create "$out/arm64.dylib" "$out/x86_64.dylib" -output "$library"
    codesign --force --sign - --timestamp=none "$library"
    codesign --verify --strict "$library"
    clang -std=gnu17 "${warnings[@]}" -Iabi tests/probe.c -o "$out/probe"
    "$out/probe" "$library"
}

zig_cc() { zig cc -target "$zig_target" -fno-sanitize=undefined "$@"; }

wuffs() { # the header of the PNG decoder, which the library brings along
    fetch_dependencies
    mkdir "$out/deps"
    tar -xzf "$archive" -C "$out/deps" --strip-components 1
    decoder=$(find "$out/deps" -name wuffs-v0.4.c)
    [[ -f $decoder ]]
}

# The project publishes no library for Linux, so this builds it from its source release, once.
linux-x64() {
    local zig_target=x86_64-linux-gnu.2.28 vt=$root/.cache/libghostty-vt-$vt_version-$target
    wuffs
    if [[ ! -d $vt ]]; then
        fetch "libghostty-vt-$vt_version.tar.gz" e6bc7f1299b57c74c61fbf8d8a05cc102974d0a848731dae568bb7a362eee570
        mkdir "$out/source"
        tar -xzf "$archive" -C "$out/source" --strip-components 1
        # The source release is not a git checkout. Do not let its build
        # mistake an enclosing plugin tag for the Ghostty application version.
        (cd "$out/source" && GIT_CEILING_DIRECTORIES="$out" zig build --prefix "$out/vt" --system "$out/deps" \
            -Doptimize=ReleaseFast -Dcpu=baseline -Dstrip=true -Dtarget=$zig_target)
        mv "$out/vt" "$vt"
    fi
    plugin_object "$zig_target" "$vt/include" "$out/plugin.o" "$decoder"
    echo '{ global: viva_plugin_open; lithe_native_terminal_*; local: *; };' > "$out/exports"
    zig_cc -shared -s -Wl,-soname,terminal.so -Wl,--gc-sections "-Wl,--version-script=$out/exports" "$out/plugin.o" "$vt/lib/libghostty-vt.a" -lm -o "$library"
    zig_cc -std=gnu17 "${warnings[@]}" -Iabi tests/probe.c -ldl -o "$root/dist/probe-$target"
}

windows-x64() {
    local zig_target=x86_64-windows-gnu vt
    wuffs
    fetch "ghostty-vt-$vt_version-x86_64-windows-gnu.zip" 60682358c929102311e06f73581359bbf2f14deeb6aa146ceb56d013755a2d7c
    unzip -q "$archive" -d "$out"
    vt=$out/ghostty-vt-$vt_version-x86_64-windows-gnu
    plugin_object "$zig_target" "$vt/include" "$out/plugin.o" "$decoder"
    # MinGW auto-exports every linked symbol unless given an explicit list.
    printf 'EXPORTS\n  viva_plugin_open\n  lithe_native_terminal_bind_v1\n  lithe_native_terminal_settings_bind_v1\n  lithe_native_terminal_viva_v1_%s DATA\n' \
        "$viva_sha" > "$out/terminal.def"
    zig_cc -shared -s -Wl,--gc-sections "$out/terminal.def" "$out/plugin.o" "$vt/lib/ghostty-vt-static.lib" -lntdll -o "$out/terminal.dll"
    mv "$out/terminal.dll" "$library"
    zig_cc -std=gnu17 "${warnings[@]}" -Iabi tests/probe.c -o "$out/probe.exe"
    mv "$out/probe.exe" "$root/dist/probe-$target.exe"
}

pack() {
    local package=$work/$target/$id name=$id-$version-$target.zip
    sed -e "s/@SHA256@/$(shasum -a 256 "$library" | cut -d' ' -f1)/" -e "s/@LIBRARY@/$(basename "$library")/" plugin.json.in > "$package/plugin.json"
    cp -R resources LICENSE NOTICE licenses "$package/"
    find "$package" -name .DS_Store -delete
    chmod -R u=rwX,go=rX "$package"
    # The marketplace wants one folder in the archive, and the platform at the end of its name.
    rm -rf "dist/$target" dist/"$id"-*-"$target.zip"
    (cd "$work/$target" && zip -qrX "$root/dist/$name" "$id")
    mv "$package" "dist/$target"
    echo "dist/$target, dist/$name"
}

[[ $# -gt 0 ]] || set -- darwin linux-x64 windows-x64
for target; do
    case $target in
        darwin) suffix=dylib ;;
        linux-x64) suffix=so ;;
        windows-x64) suffix=dll ;;
        *) echo "Unknown target: $target" >&2; exit 1 ;;
    esac
    (
        out=$work/$target/build
        library=$work/$target/$id/lib/terminal.$suffix
        mkdir -p "$out" "$(dirname "$library")"
        "$target"
        pack
    )
done

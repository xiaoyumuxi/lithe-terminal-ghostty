#!/usr/bin/env bash
# Builds packages to install from disk (dist/<target>) and a zip of each, on macOS.
#   scripts/build.sh [darwin] [linux-x64] [windows-x64]     all three without a name
# macOS needs the Xcode command line tools. The other two need Zig 0.17, which brings their compilers and system libraries.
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
flags=(-std=gnu17 -O2 -g0 "${warnings[@]}" -fvisibility=hidden -DGHOSTTY_STATIC "-DGHOSTTY_VT_VERSION=\"$vt_version\"" -Iabi)

fetch_dependencies() { fetch "libghostty-vt-$vt_version-deps.tar.gz" a4165a3ad16193a0740eb77d1b1379d43cfd90f42d42a89bf74ce21794eb5ac8; }

compile() { # compiler and its flags; the objects go to $out
    local source
    for source in src/*.c; do "$@" "${flags[@]}" -c "$source" -o "$out/$(basename "$source").o"; done
}

darwin() {
    local arch=(-arch arm64 -arch x86_64 -mmacosx-version-min=13.0) vt
    fetch "ghostty-vt-$vt_version.xcframework.zip" b5f38b438b152a9814ecb17b97b8303e61a56533613034f4486af4395def236a
    unzip -q "$archive" 'ghostty-vt.xcframework/macos-arm64_x86_64/*' -d "$out"
    vt=$out/ghostty-vt.xcframework/macos-arm64_x86_64
    flags+=(-I"$vt/Headers")
    compile clang "${arch[@]}"
    clang "${arch[@]}" "${flags[@]/-std=gnu17/-fobjc-arc}" -c src/image.m -o "$out/image.m.o"
    clang "${arch[@]}" -dynamiclib -install_name @rpath/terminal.dylib "$out"/*.o "$vt/libghostty-vt.a" \
        -framework Foundation -framework CoreGraphics -framework ImageIO -lz -Wl,-dead_strip -Wl,-x -o "$library"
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
    flags+=(-isystem "$(dirname "$(find "$out/deps" -name wuffs-v0.4.c)")")
}

# The project publishes no library for Linux, so this builds it from its source release, once.
linux-x64() {
    local zig_target=x86_64-linux-gnu.2.28 vt=$root/.cache/libghostty-vt-$vt_version-$target
    wuffs
    if [[ ! -d $vt ]]; then
        fetch "libghostty-vt-$vt_version.tar.gz" e6bc7f1299b57c74c61fbf8d8a05cc102974d0a848731dae568bb7a362eee570
        mkdir "$out/source"
        tar -xzf "$archive" -C "$out/source" --strip-components 1
        (cd "$out/source" && ZIG_GLOBAL_CACHE_DIR=$out/zig zig build --prefix "$out/vt" --system "$out/deps" \
            -Doptimize=ReleaseFast -Dcpu=baseline -Dstrip=true -Dtarget=$zig_target)
        mv "$out/vt" "$vt"
    fi
    flags+=(-fPIC -ffunction-sections -fdata-sections -I"$vt/include")
    compile zig_cc
    echo '{ global: viva_plugin_open; lithe_native_terminal_*; local: *; };' > "$out/exports"
    zig_cc -shared -s -Wl,-soname,terminal.so -Wl,--gc-sections "-Wl,--version-script=$out/exports" "$out"/*.o "$vt/lib/libghostty-vt.a" -lm -o "$library"
    zig_cc -std=gnu17 "${warnings[@]}" -Iabi tests/probe.c -ldl -o "$root/dist/probe-$target"
}

windows-x64() {
    local zig_target=x86_64-windows-gnu vt
    wuffs
    fetch "ghostty-vt-$vt_version-x86_64-windows-gnu.zip" 60682358c929102311e06f73581359bbf2f14deeb6aa146ceb56d013755a2d7c
    unzip -q "$archive" -d "$out"
    vt=$out/ghostty-vt-$vt_version-x86_64-windows-gnu
    # Lithe's header declares the two entry points without the attribute that exports them.
    flags+=(-ffunction-sections -fdata-sections -Wno-dll-attribute-on-redeclaration -I"$vt/include")
    compile zig_cc
    zig_cc -shared -s -Wl,--gc-sections "$out"/*.o "$vt/lib/ghostty-vt-static.lib" -lntdll -o "$out/terminal.dll"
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

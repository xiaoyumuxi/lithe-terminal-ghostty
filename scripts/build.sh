#!/usr/bin/env bash
# Builds dist/package (install this folder from disk) and a zip of it. Needs only the Xcode command line tools.
set -euo pipefail
cd "$(dirname "$0")/.."

vt_version=1.1.0
vt_sha=b5f38b438b152a9814ecb17b97b8303e61a56533613034f4486af4395def236a
viva_sha=2d2aecb2bae0d71a8657feda4a51298832290fc41cacc7e893e793ed0fddfd13
abi_sha=64fd1cf080817bc9a18100156213ef55e61980c9b967f6c4f93581b2f66305c3

check() { # file, SHA-256
    [[ $(shasum -a 256 "$1" | cut -d' ' -f1) == "$2" ]] || { echo "SHA-256 mismatch: $1" >&2; exit 1; }
}
check abi/viva.h "$viva_sha"
check abi/lithe_native_terminal.h "$abi_sha"

archive=.cache/download/ghostty-vt-$vt_version.xcframework.zip
if [[ ! -f $archive ]]; then
    mkdir -p .cache/download
    curl -fL --retry 3 -o "$archive.part" "https://release.files.ghostty.org/libghostty-vt/$vt_version/ghostty-vt-$vt_version.xcframework.zip"
    check "$archive.part" "$vt_sha"
    mv "$archive.part" "$archive"
fi
check "$archive" "$vt_sha"
work=$(mktemp -d .cache/build.XXXXXXXX)
trap 'rm -rf "$work"' EXIT
unzip -q "$archive" 'ghostty-vt.xcframework/macos-arm64_x86_64/*' -d "$work"
vt=$work/ghostty-vt.xcframework/macos-arm64_x86_64

flags=(-arch arm64 -arch x86_64 -mmacosx-version-min=13.0 -O2 -g0 -Wall -Wextra -Werror -fvisibility=hidden
    -DGHOSTTY_STATIC "-DGHOSTTY_VT_VERSION=\"$vt_version\"" -Iabi -I"$vt/Headers")
objects=()
for source in src/*.c src/*.m; do
    object=$work/$(basename "$source").o
    case $source in
        *.m) clang "${flags[@]}" -fobjc-arc -c "$source" -o "$object" ;;
        *) clang "${flags[@]}" -std=c17 -c "$source" -o "$object" ;;
    esac
    objects+=("$object")
done
package=$work/package
mkdir -p "$package/lib"
library=$package/lib/terminal.dylib
clang -arch arm64 -arch x86_64 -mmacosx-version-min=13.0 -dynamiclib -install_name @rpath/terminal.dylib \
    "${objects[@]}" "$vt/libghostty-vt.a" -framework Foundation -framework CoreGraphics -framework ImageIO -lz -Wl,-dead_strip -Wl,-x -o "$library"
codesign --force --sign - --timestamp=none "$library"
codesign --verify --strict "$library"

clang -std=c17 -Wall -Wextra -Iabi tests/probe.c -o "$work/probe"
"$work/probe" "$library"

sed "s/@SHA256@/$(shasum -a 256 "$library" | cut -d' ' -f1)/" plugin.json.in > "$package/plugin.json"
cp -R resources LICENSE NOTICE licenses "$package/"
find "$package" -name .DS_Store -delete
chmod -R u=rwX,go=rX "$package"
version=$(plutil -extract version raw -o - "$package/plugin.json")
rm -rf dist
mkdir dist
mv "$package" dist/package
# The marketplace wants one folder in the archive, and the platform at the end of its name.
id=io.github.xiaoyumuxi.terminal-ghostty
name=$id-$version-darwin.zip
cp -R dist/package "$work/$id"
(cd "$work" && zip -qrX "$OLDPWD/dist/$name" "$id")
echo "dist/package, dist/$name"

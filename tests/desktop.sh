#!/usr/bin/env bash
# Loads the package for this system with the loader of a Lithe-IDEA checkout. Only a temporary copy of it is touched.
#   LITHE_DIR=~/Dev/OpenRes/Lithe-IDEA tests/desktop.sh
# Needs Go and a C compiler. COPY=<folder> only writes the test there, to run it on another computer.
set -euo pipefail
cd "$(dirname "$0")/.."
root=$PWD
desktop=${LITHE_DIR:?Set LITHE_DIR to a Lithe-IDEA checkout}/desktop
if [[ -n ${COPY:-} ]]; then
    mkdir -p "$COPY"
    work=$(cd "$COPY" && pwd)
else
    mkdir -p .cache
    work=$(mktemp -d "$root/.cache/desktop.XXXXXXXX")
    trap 'rm -rf "$work"' EXIT
fi
mkdir -p "$work/internal"
cp "$desktop/go.mod" "$desktop/go.sum" "$work/"
cp -R "$desktop/internal/nativeplugin" "$work/internal/"
[[ ! -d $desktop/internal/installedpackage ]] || cp -R "$desktop/internal/installedpackage" "$work/internal/"
rm -f "$work"/internal/*/*_test.go "$work"/internal/nativeplugin/terminal_resolution.go # it needs Lithe's core
for test in tests/*_test.go.in; do [[ $test == *bench* || $test == *install* ]] || cp "$test" "$work/internal/nativeplugin/$(basename "$test" .in)"; done
[[ -z ${COPY:-} ]] || exit 0
case $(uname -s) in
    Darwin) target=darwin ;;
    Linux) target=linux-x64 ;;
    *) target=windows-x64 ;;
esac
mkdir -p .cache/shots
export GHOSTTY_PACKAGE=${GHOSTTY_PACKAGE:-$root/dist/$target} GHOSTTY_SHOTS=$root/.cache/shots GHOSTTY_SCREEN=$root/tests/screen.txt
cd "$work"
GOWORK=off CGO_ENABLED=1 go test -mod=mod -tags vivahead,dev -count=1 -timeout=60s -v ./internal/nativeplugin

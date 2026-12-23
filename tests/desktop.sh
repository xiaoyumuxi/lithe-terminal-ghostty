#!/usr/bin/env bash
# Loads dist/package with the loader of a Lithe-IDEA checkout. Only a temporary copy of it is touched.
#   LITHE_DIR=~/Dev/OpenRes/Lithe-IDEA tests/desktop.sh
set -euo pipefail
cd "$(dirname "$0")/.."
root=$PWD
desktop=${LITHE_DIR:?Set LITHE_DIR to a Lithe-IDEA checkout}/desktop
work=$(mktemp -d "$root/.cache/desktop.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
for file in "$desktop"/internal/nativeplugin/*.{go,c,h}; do
    case $file in *_test.go|*/terminal_resolution.go) ;; *) cp "$file" "$work/" ;; esac
done
cp "$desktop/go.mod" "$desktop/go.sum" "$work/"
cp tests/loader_test.go.in "$work/loader_test.go"
cp tests/images_test.go.in "$work/images_test.go"
cp tests/settings_test.go.in "$work/settings_test.go"
mkdir -p .cache/shots
export GHOSTTY_PACKAGE=$root/dist/package GHOSTTY_SHOTS=$root/.cache/shots GHOSTTY_SCREEN=$root/tests/screen.txt
cd "$work"
GOWORK=off CGO_ENABLED=1 go test -mod=mod -tags vivahead,dev,capi_cgo -count=1 -timeout=60s -v .

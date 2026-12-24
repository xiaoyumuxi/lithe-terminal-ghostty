#!/usr/bin/env bash
# Installs the macOS zip in dist with the desktop's own code in a temporary copy of a Lithe-IDEA revision.
#   LITHE_DIR=~/Dev/OpenRes/Lithe-IDEA LITHE_REV=desktop-v0.8.39 tests/install.sh
# The checkout must have a release Core staged (scripts/desktop/desktop-go.sh does that). It is only read.
set -euo pipefail
cd "$(dirname "$0")/.."
root=$PWD
lithe=${LITHE_DIR:?Set LITHE_DIR to a Lithe-IDEA checkout}
stage=$lithe/.artifacts/desktop/lithe-core/$(uname -m | sed s/arm64/aarch64/)-apple-darwin/release
work=$(mktemp -d "$root/.cache/install.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
git -C "$lithe" archive "${LITHE_REV:-origin/main}" | tar -x -C "$work"
cp tests/install_test.go.in "$work/desktop/internal/pluginservice/ghostty_test.go"
export GHOSTTY_ZIP=$(ls "$root"/dist/*-darwin.zip) GOWORK=off CGO_ENABLED=1 MACOSX_DEPLOYMENT_TARGET=13.0 LITHE_CORE_STAGE_DIR=$stage
export LITHE_PLUGIN_CONTRACT_DIR=${LITHE_PLUGIN_CONTRACT_DIR:-$lithe/.artifacts/desktop/lithe-core-rust/source/shared/plugins/contract/v1}
export CGO_CFLAGS="-I$stage/include" CGO_LDFLAGS="-L$stage/lib $(<"$stage/native-static-libs.txt")"
cd "$work/desktop"
go test -count=1 -timeout=120s -ldflags='-s -w' -run TestGhosttyInstalled -v ./internal/pluginservice

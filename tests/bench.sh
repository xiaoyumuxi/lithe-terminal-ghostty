#!/usr/bin/env bash
# Compares finished terminal plugins, each in its own process and in turns, with the loader of a Lithe-IDEA revision.
#   LITHE_DIR=~/Dev/OpenRes/Lithe-IDEA LITHE_REV=desktop-v0.8.39 tests/bench.sh Ghostty=dist/package Motty=/path/to/dev.lithe.terminal/0.1.0
set -euo pipefail
start=$PWD
cd "$(dirname "$0")/.."
root=$PWD
lithe=${LITHE_DIR:?Set LITHE_DIR to a Lithe-IDEA checkout}
work=$(mktemp -d "$root/.cache/bench.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
git -C "$lithe" archive "${LITHE_REV:-origin/main}" desktop/go.mod desktop/go.sum desktop/internal/nativeplugin | tar -x -C "$work"
source=$work/desktop/internal/nativeplugin
rm "$source"/*_test.go "$source/terminal_resolution.go"
mv "$source"/*.{go,c,h} "$work/desktop/"
cp tests/bench_test.go.in "$work/desktop/bench_test.go"
cat > "$work/desktop/footprint.go" <<'GO'
package nativeplugin

/*
#include <libproc.h>
#include <unistd.h>
static unsigned long long footprint(void) {
    struct rusage_info_v4 info;
    return proc_pid_rusage(getpid(), RUSAGE_INFO_V4, (rusage_info_t *)&info) ? 0 : info.ri_phys_footprint;
}
*/
import "C"

func footprint() uint64 { return uint64(C.footprint()) }
GO
(cd "$work/desktop" && GOWORK=off CGO_ENABLED=1 go test -mod=mod -tags vivahead,capi_cgo -c -o "$work/bench" .)
cd "$start"
for ((round = 0; round < ${ROUNDS:-7}; round++)); do
    for plugin in "$@"; do
        package=$(cd "${plugin#*=}" && pwd)
        BENCH_NAME=${plugin%%=*} BENCH_PACKAGE=$package "$work/bench" -test.run '^TestBench$' -test.timeout 60s | tee "$work/last" | grep '^RESULT' >> "$work/results" ||
            { cat "$work/last" >&2; exit 1; }
    done
done
python3 -I - "$work/results" <<'PY'
import statistics, sys
names, rows = [], {}
for line in open(sys.argv[1]):
    _, plugin, name, value = line.strip().split("|")
    if plugin not in names: names.append(plugin)
    rows.setdefault(name, {}).setdefault(plugin, []).append(float(value))
print(f"{'median (min-max)':22}" + "".join(f"{n:>30}" for n in names))
def cell(v): return f"{statistics.median(v):.2f} ({min(v):.2f}-{max(v):.2f})" if v else "none"
for name, values in rows.items():
    print(f"{name:22}" + "".join(cell(values.get(n)).rjust(30) for n in names))
PY

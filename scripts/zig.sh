# Shared by the package and test entry points, run from the repository root.
# 0.17 has no @cImport. Only external headers are imported, never plugin code.
abi_module() {
    local target=$1 include=$2 path=$3
    zig translate-c -lc -target "$target" -I "$include" abi/imports.h > "$path"
}

plugin_object() {
    local target=$1 include=$2 object=$3 decoder=${4:-}
    local modules=(--dep abi) imports=(-Mabi="$object.abi.zig")
    abi_module "$target" "$include" "$object.abi.zig"
    if [[ -n $decoder ]]; then
        zig translate-c -lc -target "$target" "$decoder" > "$object.wuffs.zig"
        modules+=(--dep wuffs)
        imports+=(-Mwuffs="$object.wuffs.zig")
    fi
    zig build-obj -target "$target" -lc -fllvm -fPIC -O ReleaseSafe -fstrip \
        "${modules[@]}" -Mroot=src/plugin.zig "${imports[@]}" -femit-bin="$object"
}

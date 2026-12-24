//! Platform-only calls. Never probe network shares while validating a Kitty path.
const std = @import("std");
const c = @import("abi");
const os = @import("builtin").os.tag;
const FileInfo = extern struct { attributes: u32, times: [6]u32, high: u32, low: u32 };
extern "kernel32" fn QueryPerformanceFrequency(*i64) callconv(.winapi) i32;
extern "kernel32" fn QueryPerformanceCounter(*i64) callconv(.winapi) i32;
extern "kernel32" fn GetTempPathW(u32, [*]u16) callconv(.winapi) u32;
extern "kernel32" fn GetFileAttributesExW([*:0]const u16, u32, *FileInfo) callconv(.winapi) i32;
extern fn getenv([*:0]const u8) ?[*:0]const u8;

pub fn now() i64 {
    switch (os) {
        .macos => return @intCast(c.clock_gettime_nsec_np(c.CLOCK_UPTIME_RAW)),
        .windows => {
            var rate: i64 = undefined;
            var ticks: i64 = undefined;
            if (QueryPerformanceFrequency(&rate) == 0 or rate <= 0 or QueryPerformanceCounter(&ticks) == 0) return 0;
            return @divTrunc(ticks, rate) * 1000000000 + @divTrunc(@rem(ticks, rate) * 1000000000, rate);
        },
        else => {
            var t: c.struct_timespec = undefined;
            if (c.clock_gettime(c.CLOCK_MONOTONIC, &t) != 0) return 0;
            return t.tv_sec * 1000000000 + t.tv_nsec;
        },
    }
}

pub fn temporary(buf: *[1024]u8) []const u8 {
    switch (os) {
        .macos => {
            const n = c.confstr(c._CS_DARWIN_USER_TEMP_DIR, buf, buf.len);
            return if (n > 1 and n <= buf.len) buf[0 .. n - 1] else "";
        },
        .windows => {
            var wide: [261]u16 = undefined;
            const n = GetTempPathW(wide.len, &wide);
            if (n == 0 or n >= wide.len) return "";
            return buf[0 .. std.unicode.utf16LeToUtf8(buf, wide[0..n]) catch return ""];
        },
        else => {
            const path = if (getenv("TMPDIR")) |ptr| std.mem.span(ptr) else "";
            const dir = if (path.len > 0 and path[0] == '/' and path.len < buf.len) path else "/tmp";
            @memcpy(buf[0..dir.len], dir);
            buf[dir.len] = 0;
            return buf[0..dir.len];
        },
    }
}

test "file guard accepts a regular file but not directories or oversize files" {
    if (os == .windows) {
        try std.testing.expect(!plain("plugin.json.in", 1 << 20));
        try std.testing.expect(!plain("\\\\server\\share\\image.png", 1 << 20));
        return;
    }
    try std.testing.expect(plain("plugin.json.in", 1 << 20));
    try std.testing.expect(!plain("plugin.json.in", 1));
    try std.testing.expect(!plain("src", 1 << 20));
}

pub fn plain(path: [:0]const u8, limit: u32) bool {
    if (os == .windows) {
        if (path.len < 3 or path.len >= 4096 or !std.ascii.isAlphabetic(path[0]) or path[1] != ':' or (path[2] != '/' and path[2] != '\\')) return false;
        var wide: [4096]u16 = undefined;
        const n = std.unicode.utf8ToUtf16Le(wide[0..4095], path) catch return false;
        wide[n] = 0;
        var info: FileInfo = undefined;
        return GetFileAttributesExW(wide[0..n :0], 0, &info) != 0 and info.high == 0 and info.low <= limit and info.attributes & (0x10 | 0x40) == 0;
    }
    if (os == .macos) {
        // Darwin x86_64 needs stat$INODE64; use the standard library's
        // architecture-specific binding rather than the undecorated C symbol.
        var info: std.c.Stat = undefined;
        return std.c.stat(path.ptr, &info) == 0 and info.mode & c.S_IFMT == c.S_IFREG and info.size >= 0 and info.size <= limit;
    }
    var info: c.struct_stat = undefined;
    return c.stat(path.ptr, &info) == 0 and info.st_mode & c.S_IFMT == c.S_IFREG and info.st_size >= 0 and info.st_size <= limit;
}

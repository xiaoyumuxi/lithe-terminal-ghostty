//! The host accepts encoded images, not raw pixel buffers. Write stored DEFLATE
//! blocks directly into the PNG, keeping just one resampled row in scratch.
const std = @import("std");
const c = @import("abi");
const alloc = @import("json.zig").alloc;
const signature = "\x89PNG\r\n\x1a\n";
const mac = @import("builtin").os.tag == .macos;
const wuffs = if (mac) struct {} else @import("wuffs");
const limit = @import("image.zig").storage_limit;
var registered = false;

pub fn setup() !void {
    if (registered) return;
    const callback: c.GhosttySysDecodePngFn = decode;
    if (c.ghostty_sys_set(c.GHOSTTY_SYS_OPT_DECODE_PNG, @ptrCast(callback)) != 0) return error.ImageSetup;
    registered = true;
}

fn decode(_: ?*anyopaque, a: [*c]const c.GhosttyAllocator, data: [*c]const u8, len: usize, out: [*c]c.GhosttySysImage) callconv(.c) bool {
    if (len < 33 or data == null or out == null or !std.mem.eql(u8, data[0..8], signature) or !std.mem.eql(u8, data[12..16], "IHDR")) return false;
    const w = std.mem.readInt(u32, data[16..20], .big);
    const h = std.mem.readInt(u32, data[20..24], .big);
    if (w == 0 or h == 0 or w > 10000 or h > 10000 or w * h * 4 > limit) return false;
    // Let the decoder validate the image before reserving up to 320 MB.
    var target = Target{ .allocator = a, .size = w * h * 4 };
    const ok = if (mac) Apple.read(data[0..len], &target, w, h) else readWuffs(data[0..len], &target, w, h);
    const pixels = target.pixels orelse return false;
    if (!ok) {
        c.ghostty_free(a, pixels.ptr, pixels.len);
        return false;
    }
    out.* = .{ .width = w, .height = h, .data = pixels.ptr, .data_len = pixels.len };
    return true;
}

const Target = struct {
    allocator: [*c]const c.GhosttyAllocator,
    size: usize,
    pixels: ?[]u8 = null,

    fn reserve(self: *Target) ?[]u8 {
        const ptr = c.ghostty_alloc(self.allocator, self.size) orelse return null;
        self.pixels = ptr[0..self.size];
        return self.pixels;
    }
};
// CoreFoundation create-rule ownership, with a no-copy CFData that borrows
// the input only until the image, source and CFData have all been released.
const Apple = struct {
    const Ref = *anyopaque;
    const Rect = extern struct { x: f64, y: f64, w: f64, h: f64 };
    extern const kCFAllocatorNull: Ref;
    extern const kCFBooleanFalse: Ref;
    const KeyCallbacks = extern struct { version: isize, functions: [5]?*const anyopaque };
    const ValueCallbacks = extern struct { version: isize, functions: [4]?*const anyopaque };
    extern const kCFTypeDictionaryKeyCallBacks: KeyCallbacks;
    extern const kCFTypeDictionaryValueCallBacks: ValueCallbacks;
    extern const kCGImageSourceTypeIdentifierHint: Ref;
    extern const kCGImageSourceShouldCache: Ref;
    extern const kCGColorSpaceSRGB: Ref;
    extern fn objc_autoreleasePoolPush() ?Ref;
    extern fn objc_autoreleasePoolPop(?Ref) void;
    extern fn CFStringCreateWithCString(?Ref, [*:0]const u8, u32) ?Ref;
    extern fn CFDictionaryCreate(?Ref, [*]const Ref, [*]const Ref, isize, *const KeyCallbacks, *const ValueCallbacks) ?Ref;
    extern fn CFDataCreateWithBytesNoCopy(?Ref, [*]const u8, isize, Ref) ?Ref;
    extern fn CFRelease(Ref) void;
    extern fn CGImageSourceCreateWithData(Ref, ?Ref) ?Ref;
    extern fn CGImageSourceCreateImageAtIndex(Ref, usize, ?Ref) ?Ref;
    extern fn CGImageGetWidth(Ref) usize;
    extern fn CGImageGetHeight(Ref) usize;
    extern fn CGImageRelease(Ref) void;
    extern fn CGColorSpaceCreateWithName(Ref) ?Ref;
    extern fn CGColorSpaceRelease(Ref) void;
    extern fn CGBitmapContextCreate([*]u8, usize, usize, usize, usize, Ref, u32) ?Ref;
    extern fn CGContextSetBlendMode(Ref, i32) void;
    extern fn CGContextDrawImage(Ref, Rect, Ref) void;
    extern fn CGContextRelease(Ref) void;

    fn read(data: []const u8, target: *Target, w: u32, h: u32) bool {
        const pool = objc_autoreleasePoolPush();
        defer objc_autoreleasePoolPop(pool);
        const file = CFDataCreateWithBytesNoCopy(null, data.ptr, @intCast(data.len), kCFAllocatorNull) orelse return false;
        defer CFRelease(file);
        const png_type = CFStringCreateWithCString(null, "public.png", 0x08000100) orelse return false;
        defer CFRelease(png_type);
        const keys = [_]Ref{ kCGImageSourceTypeIdentifierHint, kCGImageSourceShouldCache };
        const values = [_]Ref{ png_type, kCFBooleanFalse };
        const options = CFDictionaryCreate(null, &keys, &values, keys.len, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks) orelse return false;
        defer CFRelease(options);
        const src = CGImageSourceCreateWithData(file, options) orelse return false;
        defer CFRelease(src);
        const img = CGImageSourceCreateImageAtIndex(src, 0, options) orelse return false;
        defer CGImageRelease(img);
        if (CGImageGetWidth(img) != w or CGImageGetHeight(img) != h) return false;
        const space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB) orelse return false;
        defer CGColorSpaceRelease(space);
        const pixels = target.reserve() orelse return false;
        @memset(pixels, 0);
        {
            const premultiplied_last = 1;
            const big_endian_32 = 4 << 12;
            const blend_copy = 17;
            const ctx = CGBitmapContextCreate(pixels.ptr, w, h, 8, w * 4, space, premultiplied_last | big_endian_32) orelse return false;
            defer CGContextRelease(ctx);
            CGContextSetBlendMode(ctx, blend_copy);
            CGContextDrawImage(ctx, .{ .x = 0, .y = 0, .w = @floatFromInt(w), .h = @floatFromInt(h) }, img);
        }
        var i: usize = 0;
        while (i < pixels.len) : (i += 4) {
            const a: u32 = pixels[i + 3];
            if (a == 0 or a == 255) continue;
            for (pixels[i..][0..3]) |*ch| ch.* = @intCast(@min(255, (@as(u32, ch.*) * 255 + a / 2) / a));
        }
        return true;
    }
};

fn readWuffs(data: []const u8, target: *Target, w: u32, h: u32) bool {
    const decoder = wuffs.wuffs_png__decoder__alloc() orelse return false;
    defer std.c.free(decoder);
    var src = wuffs.wuffs_base__ptr_u8__reader(@constCast(data.ptr), data.len, true);
    var config: wuffs.wuffs_base__image_config = undefined;
    if (wuffs.wuffs_png__decoder__decode_image_config(decoder, &config, &src).repr != null) return false;
    if (wuffs.wuffs_base__pixel_config__width(&config.pixcfg) != w or wuffs.wuffs_base__pixel_config__height(&config.pixcfg) != h) return false;
    wuffs.wuffs_base__pixel_config__set(&config.pixcfg, wuffs.WUFFS_BASE__PIXEL_FORMAT__RGBA_NONPREMUL, wuffs.WUFFS_BASE__PIXEL_SUBSAMPLING__NONE, w, h);
    const room = wuffs.wuffs_png__decoder__workbuf_len(decoder).max_incl;
    const work = alloc.alloc(u8, @max(room, 1)) catch return false;
    defer alloc.free(work);
    const pixels = target.reserve() orelse return false;
    var dst: wuffs.wuffs_base__pixel_buffer = undefined;
    if (wuffs.wuffs_base__pixel_buffer__set_from_slice(&dst, &config.pixcfg, .{ .ptr = pixels.ptr, .len = pixels.len }).repr != null) return false;
    return wuffs.wuffs_png__decoder__decode_frame(decoder, &dst, &src, wuffs.WUFFS_BASE__PIXEL_BLEND__SRC, .{ .ptr = work.ptr, .len = room }, null).repr == null;
}

fn chunk(at: []u8, kind: *const [4]u8, n: usize) void {
    std.mem.writeInt(u32, at[0..4], @intCast(n), .big);
    @memcpy(at[4..8], kind);
    std.mem.writeInt(u32, at[8 + n ..][0..4], std.hash.Crc32.hash(at[4 .. 8 + n]), .big);
}

fn shrink(row: []u8, pixels: []const u8, w: usize, h: usize, y: usize, n: usize, factor: usize) void {
    const alpha = n == 2 or n == 4;
    const channels = n - @as(usize, @intFromBool(alpha));
    const bottom = @min(y + factor, h);
    var x: usize = 0;
    while (x < w) : (x += factor) {
        const right = @min(w, x + factor);
        const count = (right - x) * (bottom - y);
        var sum: [4]u64 = @splat(0);
        var weight: u64 = 0;
        for (y..bottom) |v| {
            for (x..right) |u| {
                const p = pixels[(v * w + u) * n ..];
                const a: u64 = if (alpha) p[n - 1] else 1;
                weight += a;
                for (0..channels) |i| sum[i] += p[i] * a;
            }
        }
        const dest = row[x / factor * n ..];
        for (0..channels) |i| dest[i] = if (weight == 0) 0 else @intCast((sum[i] + weight / 2) / weight);
        if (alpha) dest[n - 1] = @intCast((weight + count / 2) / count);
    }
}

pub fn encode(pixels: []const u8, w: usize, h: usize, n: usize, factor: usize) ![]u8 {
    const colors = [_]u8{ 0, 0, 4, 2, 6 };
    if (n == 0 or n > 4 or w == 0 or h == 0 or w > limit or h > limit or w * h * n != pixels.len or factor == 0) return error.InvalidPixels;
    const cols = (w + factor - 1) / factor;
    const rows = (h + factor - 1) / factor;
    const stride = cols * n + 1;
    const raw = stride * rows;
    const blocks = (raw + 65534) / 65535;
    const line = try alloc.alloc(u8, stride);
    defer alloc.free(line);
    const file = try alloc.alloc(u8, 63 + raw + blocks * 5);
    @memcpy(file[0..8], signature);
    std.mem.writeInt(u32, file[16..20], @intCast(cols), .big);
    std.mem.writeInt(u32, file[20..24], @intCast(rows), .big);
    @memcpy(file[24..29], &[5]u8{ 8, colors[n], 0, 0, 0 });
    chunk(file[8..], "IHDR", 13);
    var at: usize = 43;
    @memcpy(file[41..43], "\x78\x01");
    var sum: u32 = 1;
    var left = raw;
    var room: usize = 0;
    for (0..rows) |y| {
        line[0] = 0;
        if (factor == 1) @memcpy(line[1..], pixels[y * w * n ..][0 .. stride - 1]) else shrink(line[1..], pixels, w, h, y * factor, n, factor);
        sum = std.hash.Adler32.permute(sum, line);
        var rest: []const u8 = line;
        while (rest.len != 0) {
            if (room == 0) {
                room = @min(left, 65535);
                left -= room;
                file[at] = @intFromBool(left == 0);
                const len: u16 = @intCast(room);
                std.mem.writeInt(u16, file[at + 1 ..][0..2], len, .little);
                std.mem.writeInt(u16, file[at + 3 ..][0..2], ~len, .little);
                at += 5;
            }
            const part = @min(rest.len, room);
            @memcpy(file[at..][0..part], rest[0..part]);
            at += part;
            rest = rest[part..];
            room -= part;
        }
    }
    std.mem.writeInt(u32, file[at..][0..4], sum, .big);
    chunk(file[33..], "IDAT", at + 4 - 41);
    chunk(file[at + 8 ..], "IEND", 0);
    return file;
}

test "PNG round trip across stored-block boundaries preserves orientation and alpha" {
    const pixels = try alloc.alloc(u8, 256 * 80 * 4);
    defer alloc.free(pixels);
    for (0..80) |y| {
        const color = if (y == 0) [4]u8{ 255, 0, 0, 128 } else [4]u8{ 0, 255, 0, 255 };
        for (0..256) |x| @memcpy(pixels[(y * 256 + x) * 4 ..][0..4], &color);
    }
    const file = try encode(pixels, 256, 80, 4, 1);
    defer alloc.free(file);
    var img: c.GhosttySysImage = .{};
    try std.testing.expect(decode(null, null, file.ptr, file.len, &img));
    defer c.ghostty_free(null, img.data, img.data_len);
    try std.testing.expectEqualSlices(u8, pixels, img.data[0..img.data_len]);
    std.mem.writeInt(u32, file[16..20], 10001, .big);
    var refused: c.GhosttySysImage = .{};
    try std.testing.expect(!decode(null, null, file.ptr, file.len, &refused));
}

test "averaging leaves transparent RGB out of the color" {
    const file = try encode(&.{ 255, 0, 0, 0, 0, 0, 255, 255 }, 2, 1, 4, 2);
    defer alloc.free(file);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 255, 128 }, file[48..53]);
}

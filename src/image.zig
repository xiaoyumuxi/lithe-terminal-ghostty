//! Kitty graphics: guard file commands before forwarding them, then map
//! visible placements onto bounded, generation-aware Viva image handles.
const std = @import("std");
const c = @import("abi");
const Session = @import("session.zig");
const fl = Session.fl;
const alloc = @import("json.zig").alloc;
const platform = @import("platform.zig");
const png = @import("png.zig");
pub const setup = png.setup;
pub const storage_limit = 320000000;
pub const Picture = struct { id: u32, factor: usize, width: usize, height: usize, generation: u64, handle: u64, used: u64, bytes: usize };
pub const Placement = struct {
    id: u32,
    layer: u32,
    z: i32,
    slice: bool,
    generation: u64,
    handle: u64 = 0,
    x: i64,
    y: i64,
    w: u32,
    h: u32,
    sx: u32,
    sy: u32,
    sw: u32,
    sh: u32,
    all: Session.Box,
    clip: Session.Box,

    fn less(_: void, a: Placement, b: Placement) bool {
        return if (a.layer != b.layer) a.layer < b.layer else a.z < b.z;
    }
};

fn drop(s: *Session, ctx: c.VivaCtx, i: usize) void {
    _ = c.viva_image_release(s.call, ctx, s.pictures[i].handle);
    s.picture_count -= 1;
    s.pictures[i] = s.pictures[s.picture_count];
}

fn evict(s: *Session, ctx: c.VivaCtx, threshold: usize) bool {
    var oldest: ?usize = null;
    var idle: usize = 0;
    for (s.pictures[0..s.picture_count], 0..) |p, i| {
        if (p.used == s.picture_turn) continue;
        idle += p.bytes;
        if (oldest == null or p.used < s.pictures[oldest.?].used) oldest = i;
    }
    if (idle <= threshold or oldest == null) return false;
    drop(s, ctx, oldest.?);
    return true;
}

fn picture(s: *Session, ctx: c.VivaCtx, storage: c.GhosttyKittyGraphics, p: Placement) ?Picture {
    const img = c.ghostty_kitty_graphics_image(storage, p.id) orelse return null;
    var pixels: c.GhosttyString = .{};
    var width: u32 = 0;
    var height: u32 = 0;
    var format: c.GhosttyKittyImageFormat = undefined;
    if (c.ghostty_kitty_graphics_image_get(img, c.GHOSTTY_KITTY_GRAPHICS_IMAGE_DATA_PIXELS, &pixels) != 0 or
        c.ghostty_kitty_graphics_image_get(img, c.GHOSTTY_KITTY_GRAPHICS_IMAGE_DATA_WIDTH, &width) != 0 or
        c.ghostty_kitty_graphics_image_get(img, c.GHOSTTY_KITTY_GRAPHICS_IMAGE_DATA_HEIGHT, &height) != 0 or
        c.ghostty_kitty_graphics_image_get(img, c.GHOSTTY_KITTY_GRAPHICS_IMAGE_DATA_FORMAT, &format) != 0) return null;
    const n: usize = switch (format) {
        c.GHOSTTY_KITTY_IMAGE_FORMAT_GRAY => 1,
        c.GHOSTTY_KITTY_IMAGE_FORMAT_GRAY_ALPHA => 2,
        c.GHOSTTY_KITTY_IMAGE_FORMAT_RGB => 3,
        c.GHOSTTY_KITTY_IMAGE_FORMAT_RGBA => 4,
        else => return null,
    };
    const w: usize = width;
    const h: usize = height;
    if (pixels.ptr == null or w == 0 or h == 0 or w * h > storage_limit / n or pixels.len != w * h * n) return null;
    var factor: usize = @max(1, @min(p.sw / p.w, p.sh / p.h));
    var cols: usize = undefined;
    var rows: usize = undefined;
    while (true) : (factor += 1) {
        cols = (w + factor - 1) / factor;
        rows = (h + factor - 1) / factor;
        if ((cols * n + 1) * rows <= 15 << 20 and cols * rows <= 4096 * 4096) break;
    }
    for (s.pictures[0..s.picture_count]) |*cached| {
        if (cached.id == p.id and cached.generation == p.generation and cached.factor == factor) {
            cached.used = s.picture_turn;
            return cached.*;
        }
    }
    var i = s.picture_count;
    while (i != 0) {
        i -= 1;
        const old = s.pictures[i];
        if (old.id == p.id and old.generation != p.generation and old.used != s.picture_turn) drop(s, ctx, i);
    }
    if (s.picture_count == s.pictures.len and !evict(s, ctx, 0)) return null;
    const file = png.encode(pixels.ptr[0..pixels.len], w, h, n, factor) catch return null;
    defer alloc.free(file);
    const data = Session.str(file);
    var handle: u64 = 0;
    const args = c.VivaImageRegisterArgs{ .size = @sizeOf(c.VivaImageRegisterArgs), .kind = c.VIVA_IMAGE_BYTES, .data = &data };
    if (c.viva_image_register(s.call, ctx, &args, &handle) != 0) return null;
    const pic = Picture{ .id = p.id, .generation = p.generation, .factor = factor, .handle = handle, .width = cols * factor, .height = rows * factor, .bytes = cols * rows * 4, .used = s.picture_turn };
    s.pictures[s.picture_count] = pic;
    s.picture_count += 1;
    return pic;
}

fn get(s: *Session, comptime name: []const u8, out: *anyopaque) bool {
    return c.ghostty_render_state_image_get(s.images, @field(c, "GHOSTTY_RENDER_STATE_IMAGE_DATA_" ++ name), out) == 0;
}

fn placement(s: *Session) ?Placement {
    var p = std.mem.zeroes(Placement);
    var protocol: c.GhosttyImageProtocol = undefined;
    var kind: c.GhosttyRenderStateKittyPlacementKind = c.GHOSTTY_RENDER_STATE_KITTY_PLACEMENT_KIND_MAX_VALUE;
    var col: i32 = 0;
    var row: i32 = 0;
    var dx: u32 = 0;
    var dy: u32 = 0;
    if (!get(s, "PROTOCOL", &protocol) or
        protocol != c.GHOSTTY_IMAGE_PROTOCOL_KITTY or
        !get(s, "IMAGE_ID", &p.id) or
        !get(s, "IMAGE_GENERATION", &p.generation) or
        !get(s, "LAYER", &p.layer) or
        p.layer > c.GHOSTTY_IMAGE_LAYER_ABOVE_TEXT or
        !get(s, "Z", &p.z) or
        !get(s, "VIEWPORT_COL", &col) or
        !get(s, "VIEWPORT_ROW", &row) or
        !get(s, "CELL_OFFSET_X", &dx) or
        !get(s, "CELL_OFFSET_Y", &dy) or
        !get(s, "PIXEL_WIDTH", &p.w) or
        !get(s, "PIXEL_HEIGHT", &p.h) or
        !get(s, "SOURCE_X", &p.sx) or
        !get(s, "SOURCE_Y", &p.sy) or
        !get(s, "SOURCE_WIDTH", &p.sw) or
        !get(s, "SOURCE_HEIGHT", &p.sh)) return null;
    if (p.w == 0 or p.h == 0 or p.sw == 0 or p.sh == 0) return null;
    _ = get(s, "KITTY_KIND", &kind);
    p.slice = kind == c.GHOSTTY_RENDER_STATE_KITTY_PLACEMENT_KIND_VIRTUAL;
    p.x = @as(i64, col) * s.cell_px_w + dx;
    p.y = @as(i64, row) * s.cell_px_h + dy;
    return p;
}
// Adjacent virtual strips use integer source coordinates; allow one pixel of rounding.

fn join(previous: []Placement, p: Placement) bool {
    if (!p.slice) return false;
    var i = previous.len;
    while (i > 0) {
        i -= 1;
        const q = &previous[i];
        if (!q.slice or q.id != p.id or q.x != p.x or q.w != p.w or q.sx != p.sx or q.sw != p.sw or q.y + q.h != p.y) continue;
        const gap = @as(i64, q.sy) + q.sh - p.sy;
        if (@abs(gap) > 1 or
            @abs(@as(f64, @floatFromInt(q.h)) / @as(f64, @floatFromInt(q.sh)) - @as(f64, @floatFromInt(p.h)) / @as(f64, @floatFromInt(p.sh))) * @as(f64, @floatFromInt(p.sh)) > 2) continue;
        const sh = @as(i64, p.sy) + p.sh - q.sy;
        if (sh <= 0 or sh > 0xffffffff or q.h > 0xffffffff - p.h) continue;
        q.sh = @intCast(sh);
        q.h += p.h;
        return true;
    }
    return false;
}

fn graphics(s: *Session) c.GhosttyKittyGraphics {
    var storage: c.GhosttyKittyGraphics = null;
    if (c.ghostty_terminal_get(s.term, c.GHOSTTY_TERMINAL_DATA_KITTY_GRAPHICS, @ptrCast(&storage)) != 0) return null;
    return storage;
}

pub fn tick(s: *Session) void {
    s.animate_at = 0;
    const storage = graphics(s) orelse return;
    const now: u64 = @intCast(@divTrunc(platform.now(), 1000000));
    var next: u64 = 0;
    if (c.ghostty_kitty_graphics_animation_tick(storage, now, &next) != 0) return;
    s.animate_at = @intCast(@min(std.math.maxInt(i64), @max(next, now + 10) *| 1000000));
}

pub fn prepare(s: *Session, ctx: c.VivaCtx) void {
    const f = &s.frame;
    f.placement_count = 0;
    f.placed = @splat(0);
    s.picture_turn +%= 1;
    const storage = graphics(s);
    if (storage != null and c.ghostty_render_state_get(s.render, c.GHOSTTY_RENDER_STATE_DATA_IMAGE_ITERATOR, @ptrCast(&s.images)) == 0) {
        while (f.placement_count < f.placements.len and c.ghostty_render_state_image_iterator_next(s.images)) {
            const p = placement(s) orelse continue;
            if (join(f.placements[0..f.placement_count], p)) continue;
            f.placements[f.placement_count] = p;
            f.placement_count += 1;
        }
    }
    const list = f.placements[0..f.placement_count];
    std.mem.sort(Placement, list, {}, Placement.less);
    const ux = if (s.cell_px_w != 0) s.look.cell_w / fl(s.cell_px_w) else 1;
    const uy = if (s.cell_px_h != 0) s.look.cell_h / fl(s.cell_px_h) else 1;
    const right = Session.pad_x + fl(f.cols) * s.look.cell_w;
    const bottom = Session.pad_y + fl(f.row_count) * s.look.cell_h;
    f.placement_count = 0;
    for (list) |item| {
        var p = item;
        const x = Session.pad_x + fl(p.x) * ux;
        const y = Session.pad_y + fl(p.y) * uy;
        const w = fl(p.w) * ux;
        const h = fl(p.h) * uy;
        const left = @max(x, Session.pad_x);
        const top = @max(y, Session.pad_y);
        p.clip = .{ .x = left, .y = top, .w = @min(x + w, right) - left, .h = @min(y + h, bottom) - top };
        if (p.clip.w <= 0 or p.clip.h <= 0) continue;
        const pic = picture(s, ctx, storage, p) orelse continue;
        const kx = w / fl(p.sw);
        const ky = h / fl(p.sh);
        p.all = .{ .x = x - fl(p.sx) * kx, .y = y - fl(p.sy) * ky, .w = fl(pic.width) * kx, .h = fl(pic.height) * ky };
        if (p.all.w > 500000 or p.all.h > 500000) continue;
        p.handle = pic.handle;
        f.placed[p.layer] += 1;
        f.placements[f.placement_count] = p;
        f.placement_count += 1;
    }
    while (evict(s, ctx, 32 << 20)) {}
}

// The original guard checked complete bytes only, not unused Base64 tail bits.
fn decodePath(buf: *[4096]u8, encoded: []const u8) ?[:0]const u8 {
    var bits: u16 = 0;
    var have: u4 = 0;
    var n: usize = 0;
    for (std.mem.trimEnd(u8, encoded, "=")) |ch| {
        const v = std.base64.standard.Decoder.char_to_index[ch];
        if (v >= 64) return null;
        bits = (bits << 6) | v;
        have += 6;
        if (have < 8) continue;
        have -= 8;
        const byte: u8 = @truncate(bits >> have);
        if (byte == 0 or n == buf.len - 1) return null;
        buf[n] = byte;
        n += 1;
    }
    if (n == 0) return null;
    buf[n] = 0;
    return buf[0..n :0];
}

fn plain(encoded: []const u8) bool {
    var buf: [4096]u8 = undefined;
    return platform.plain(decodePath(&buf, encoded) orelse return false, storage_limit);
}

test "Kitty paths tolerate unused bits but never embedded NULs" {
    var buf: [4096]u8 = undefined;
    try std.testing.expectEqualStrings("a", decodePath(&buf, "YR==").?);
    try std.testing.expectEqualStrings("abc", decodePath(&buf, "YWJjA").?);
    try std.testing.expect(decodePath(&buf, "YQA=") == null);
    try std.testing.expect(decodePath(&buf, "Y=Q=") == null);
    try std.testing.expect(decodePath(&buf, "=") == null);
}
pub const Command = struct {
    state: enum(u8) { idle, escape, apc, control, file, skip },
    count: usize,
    payload: usize,
    parts: bool,
    data: [4096]u8,

    fn fileControl(cmd: *Command) bool {
        var fields = std.mem.splitScalar(u8, cmd.data[3 .. cmd.count - 1], ',');
        var file = false;
        cmd.parts = false;
        while (fields.next()) |field| {
            if (std.mem.startsWith(u8, field, "t=f") or std.mem.startsWith(u8, field, "t=t")) file = true;
            if (std.mem.startsWith(u8, field, "m=1")) cmd.parts = true;
        }
        return file;
    }

    fn finish(cmd: *Command, s: *Session) void {
        if (cmd.state == .skip) return;
        if (cmd.state == .file and (cmd.parts or !plain(cmd.data[cmd.payload..cmd.count]))) {
            // Send a directory for Ghostty to reject with its normal reply. Do
            // not overwrite the bounded command buffer when the header is full.
            write(s, cmd.data[0..cmd.payload]);
            write(s, "Lw==");
        } else write(s, cmd.data[0..cmd.count]);
    }
};

fn write(s: *Session, data: []const u8) void {
    if (data.len != 0) c.ghostty_terminal_vt_write(s.term, data.ptr, data.len);
}
// Buffer only graphics controls and filenames. APC and ST may be split across
// arbitrary stream reads, including immediately after an escape byte.

pub fn feed(s: *Session, data: []const u8) void {
    const cmd = &s.command;
    var from: usize = 0;
    var i: usize = 0;
    while (i < data.len) : (i += 1) {
        const b = data[i];
        const ends = b == 0x1b or b == 0x18 or b == 0x1a;
        switch (cmd.state) {
            .idle => {
                i = std.mem.findScalarPos(u8, data, i, 0x1b) orelse break;
                cmd.state = .escape;
            },
            .escape => {
                if (b == '_') cmd.state = .apc else if ((b >= 32 and b != 127) or b == 0x18 or b == 0x1a) cmd.state = .idle;
            },
            .apc => {
                if (b != 'G') {
                    cmd.state = if (b == 0x1b) .escape else .idle;
                    continue;
                }
                write(s, data[from..i]);
                @memcpy(cmd.data[0..3], "\x1b_G");
                cmd.count = 3;
                cmd.state = .control;
                from = i + 1;
            },
            .control, .file, .skip => {
                if (ends) {
                    cmd.finish(s);
                    from = i;
                    cmd.state = if (b == 0x1b) .escape else .idle;
                    continue;
                }
                from = i + 1;
                if (cmd.state == .skip or cmd.count == cmd.data.len) {
                    cmd.state = .skip;
                    continue;
                }
                cmd.data[cmd.count] = b;
                cmd.count += 1;
                if (b == ';' and cmd.state == .control) {
                    cmd.payload = cmd.count;
                    if (cmd.fileControl()) {
                        cmd.state = .file;
                    } else {
                        write(s, cmd.data[0..cmd.count]);
                        cmd.state = .idle;
                    }
                }
            },
        }
    }
    write(s, data[from..]);
}

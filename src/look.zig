const std = @import("std");
const c = @import("abi");
const j = @import("json.zig");
const Session = @import("session.zig");
pub const Rgba = struct {
    r: u8,
    g: u8,
    b: u8,
    a: u8 = 255,

    pub fn rgb(v: Rgba) c.GhosttyColorRgb {
        return .{ .r = v.r, .g = v.g, .b = v.b };
    }

    pub fn from(v: c.GhosttyColorRgb) Rgba {
        return .{ .r = v.r, .g = v.g, .b = v.b };
    }

    pub fn literal(v: Rgba) c.VivaColor {
        return .{ .r = v.r, .g = v.g, .b = v.b, .a = v.a, .token = c.VIVA_COLOR_LITERAL };
    }
};
const dark = Rgba{ .r = 23, .g = 29, .b = 39 };
const light = Rgba{ .r = 222, .g = 230, .b = 240 };
pub const Look = struct {
    ground: Rgba = dark,
    solid: Rgba = dark,
    foreground: Rgba = light,
    cursor: Rgba = light,
    selection: Rgba = .{ .r = 48, .g = 86, .b = 138 },
    palette: [256]c.GhosttyColorRgb = undefined,
    face: u32 = 0,
    size: f32 = 12,
    weight: f32 = 0,
    cell_w: f32 = 7,
    cell_h: f32 = 16,
    ligatures: bool = false,
    option_as_meta: bool = false,
    shape: c.GhosttyCursorStyle = c.GHOSTTY_CURSOR_STYLE_BLOCK,
    bar: f32 = 3,
    underline: f32 = 2,
    scrollback: usize = 10000,
};

pub fn defaults() Look {
    const ansi = [_][3]u8{ .{ 24, 28, 36 }, .{ 237, 103, 110 }, .{ 141, 203, 130 }, .{ 232, 190, 98 }, .{ 101, 159, 232 }, .{ 188, 139, 211 }, .{ 94, 198, 202 }, .{ 203, 211, 220 }, .{ 106, 116, 132 }, .{ 255, 132, 135 }, .{ 167, 228, 153 }, .{ 255, 218, 132 }, .{ 133, 188, 255 }, .{ 216, 165, 245 }, .{ 134, 222, 224 }, .{ 255, 255, 255 } };
    var l: Look = .{};
    c.ghostty_color_palette_default(&l.palette);
    for (ansi, 0..) |v, i| l.palette[i] = .{ .r = v[0], .g = v[1], .b = v[2] };
    return l;
}

fn color(value: j.Value) ?Rgba {
    const s = j.string(value);
    if ((s.len != 7 and s.len != 9) or s[0] != '#') return null;
    for (s[1..]) |b| if (!std.ascii.isHex(b)) return null;
    var x = std.fmt.parseInt(u32, s[1..], 16) catch return null;
    if (s.len == 7) x = x << 8 | 255;
    return .{ .r = @truncate(x >> 24), .g = @truncate(x >> 16), .b = @truncate(x >> 8), .a = @truncate(x) };
}

fn num(v: j.Value, name: []const u8, high: f64) f64 {
    return std.math.clamp(j.number(j.get(v, name)), 0, high);
}

pub fn parse(bytes: []const u8) !Look {
    const doc = try j.parse(bytes);
    defer doc.deinit();
    const root = doc.value;
    const colors = j.get(root, "colors");
    const font = j.get(root, "font");
    const cursor = j.get(root, "cursor");
    var l = defaults();
    l.ground = color(j.get(colors, "background")) orelse l.ground;
    l.solid = l.ground;
    l.solid.a = 255;
    l.solid = color(j.get(colors, "solid")) orelse l.solid;
    l.foreground = color(j.get(colors, "foreground")) orelse l.foreground;
    l.cursor = color(j.get(colors, "cursor")) orelse l.foreground;
    l.selection = color(j.get(colors, "selection")) orelse l.selection;
    for (j.items(j.get(colors, "ansi")), 0..) |item, i| {
        if (i == 16) break;
        if (color(item)) |v| l.palette[i] = v.rgb();
    }
    l.face = @intFromFloat(num(font, "face", 0xffffffff));
    l.ligatures = num(font, "ligatures", 1) != 0;
    l.weight = @floatCast(num(font, "weight", 1));
    const size: f32 = @floatCast(num(font, "size", 1000));
    if (size >= 1 and size <= 512) {
        l.size = size;
        l.cell_w = size * 0.6;
        l.cell_h = @round(size * 1.3);
    }
    const w: f32 = @floatCast(num(font, "cellWidth", 2000));
    const h: f32 = @floatCast(num(font, "cellHeight", 2000));
    if (w >= 1 and h >= 1 and w <= 1024 and h <= 1024) {
        l.cell_w = w;
        l.cell_h = h;
    }
    const shape = j.string(j.get(cursor, "shape"));
    const thickness = j.string(j.get(cursor, "thickness"));
    if (j.eql(shape, "bar")) l.shape = c.GHOSTTY_CURSOR_STYLE_BAR;
    if (j.eql(shape, "underline")) l.shape = c.GHOSTTY_CURSOR_STYLE_UNDERLINE;
    if (j.eql(thickness, "thin")) {
        l.bar = 2;
        l.underline = 1;
    }
    if (j.eql(thickness, "thick")) {
        l.bar = 5;
        l.underline = 3;
    }
    if (j.numeric(j.get(root, "scrollback"))) l.scrollback = @intFromFloat(num(root, "scrollback", 1000000));
    l.option_as_meta = num(j.get(root, "behavior"), "optionAsMeta", 1) != 0;
    return l;
}

test "cell dimensions are rounded to float before range checks" {
    const l = try parse("{\"font\":{\"cellWidth\":0.99999999,\"cellHeight\":1024.00001}}");
    try std.testing.expectEqual(@as(f32, 1), l.cell_w);
    try std.testing.expectEqual(@as(f32, 1024), l.cell_h);
}

pub fn matches(bytes: []const u8) bool {
    const d = j.parse(bytes) catch return false;
    defer d.deinit();
    inline for (.{ "provider", "variant", "session", "surface" }, .{ "io.github.xiaoyumuxi.terminal-ghostty.ghostty", "canvas", "stream", "canvas" }) |key, want| if (!j.eql(j.string(j.get(d.value, key)), want)) return false;
    return true;
}

pub fn link(s: *Session, uri: bool, text: []const u8) void {
    if (text.len == 0 or text.len > Session.max_text or !std.unicode.utf8ValidateSlice(text)) return;
    const event = (if (uri) j.encode(.{ .event = "openLink", .uri = text }) else j.encode(.{ .event = "openTextLink", .text = text })) catch return;
    defer j.alloc.free(event);
    if (event.len <= Session.max_text) s.emitEvent(event);
}

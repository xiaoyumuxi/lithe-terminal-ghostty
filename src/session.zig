//! A session is pinned from open until destroy. The host owns callback tables;
//! this object owns all Ghostty handles and reusable buffers on the UI thread.
const std = @import("std");
const c = @import("abi");
const j = @import("json.zig");
const alloc = j.alloc;
const appearance = @import("look.zig");
const platform = @import("platform.zig");
const image = @import("image.zig");
const paint = @import("paint.zig");
const Self = @This();
pub const max_text = c.LITHE_TERM_MAX_TEXT;
pub const pad_x = 14;
pub const pad_y = 8;
pub const max_rows = 500;
pub const max_cols = 1000;
pub const Box = struct { x: f32, y: f32, w: f32, h: f32 };

pub fn fl(n: anytype) f32 {
    return @floatFromInt(n);
}

pub fn str(bytes: []const u8) c.VivaStr {
    return .{ .data = bytes.ptr, .len = @intCast(bytes.len) };
}

pub fn from(p: ?*anyopaque) *Self {
    return @ptrCast(@alignCast(p.?));
}

call: c.VivaCall,
owner: u64,
generation: u64,
bound: bool,
settings: bool,
config: ?j.Doc,
update: @FieldType(c.LitheTerminalSettingsHostV1, "update"),
help_open: u32,
lines_editing: bool,
lines_sync: bool,
stream: c.LitheTerminalStreamV1,
wake: @FieldType(c.LitheTerminalHostV1, "wake"),
emit: @FieldType(c.LitheTerminalHostV1, "emit"),
term: c.GhosttyTerminal,
render: c.GhosttyRenderState,
rows: c.GhosttyRenderStateRowIterator,
cells: c.GhosttyRenderStateRowCells,
images: c.GhosttyRenderStateImageIterator,
keys: c.GhosttyKeyEncoder,
key_event: c.GhosttyKeyEvent,
mice: c.GhosttyMouseEncoder,
mouse_event: c.GhosttyMouseEvent,
started: bool,
closing: bool,
ended: bool,
broken: bool,
blocked: bool,
reading: bool,
dirty: bool,
stale: bool,
held: bool,
held_since: i64,
pending: []u8,
pending_count: usize,
read_buf: []u8,
unparsed: []const u8,
command: image.Command,
look: appearance.Look,
view: c.LitheViewportV1,
visible: bool,
focused: bool,
cols: u32,
rows_count: u32,
cell_px_w: u32,
cell_px_h: u32,
frame: paint.Frame,
paint_layers: [paint.max_layers]paint.PaintLayer,
grid_runs: std.ArrayList(c.VivaGridRun),
blink_since: i64,
blink_x: u16,
blink_y: u16,
blink_seen: bool,
pictures: [240]image.Picture,
picture_count: usize,
picture_turn: u64,
animate_at: i64,
whole_keyboard: bool,
marked: []u8,
composing: u32,
anchor: [2]c.GhosttyTrackedGridRef,
anchored: bool,
dragging: bool,
block: bool,
unit: i32,
mouse_button: u32,
wheel_x: f32,
wheel_y: f32,
bar_dragging: bool,
bar_hover: bool,
on_surface: bool,
bar_grab: f32,
link: bool,
link_from: c.GhosttyPointCoordinate,
link_to: c.GhosttyPointCoordinate,

pub fn reset(s: *Self, call: c.VivaCall, owner: u64, generation: u64) void {
    // Do not put a frame or a copy of the session on the host callback stack.
    @memset(std.mem.asBytes(s), 0);
    s.call = call;
    s.owner = owner;
    s.generation = generation;
    s.pending = &.{};
    s.read_buf = &.{};
    s.unparsed = "";
    s.marked = &.{};
    s.grid_runs = .empty;
    s.frame.init();
    s.config = null;
}

pub fn mode(s: *Self, m: c.GhosttyMode) bool {
    var v = c.GhosttyTerminalModeConfig{ .mode = m };
    return c.ghostty_terminal_get(s.term, c.GHOSTTY_TERMINAL_DATA_MODE, &v) == 0 and v.value;
}

pub fn alternate(s: *Self) bool {
    var screen: c.GhosttyTerminalScreen = c.GHOSTTY_TERMINAL_SCREEN_PRIMARY;
    _ = c.ghostty_terminal_get(s.term, c.GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN, &screen);
    return screen == c.GHOSTTY_TERMINAL_SCREEN_ALTERNATE;
}

pub fn scrollbar(s: *Self) c.GhosttyTerminalScrollbar {
    var bar: c.GhosttyTerminalScrollbar = .{};
    _ = c.ghostty_terminal_get(s.term, c.GHOSTTY_TERMINAL_DATA_SCROLLBAR, &bar);
    return bar;
}

fn move(s: *Self, to: c.GhosttyTerminalScrollViewport) bool {
    const before = s.scrollbar().offset;
    if (c.ghostty_terminal_scroll_viewport(s.term, to) != 0 or before == s.scrollbar().offset) return false;
    s.stale = true;
    return true;
}

pub fn scroll(s: *Self, delta: isize) bool {
    return delta != 0 and s.move(.{ .tag = c.GHOSTTY_TERMINAL_SCROLL_VIEWPORT_DELTA, .value = .{ .delta = delta } });
}

pub fn bottom(s: *Self) bool {
    return s.move(.{ .tag = c.GHOSTTY_TERMINAL_SCROLL_VIEWPORT_BOTTOM });
}

pub fn deselect(s: *Self) bool {
    s.dragging = false;
    var sel: c.GhosttySelection = undefined;
    if (c.ghostty_terminal_get(s.term, c.GHOSTTY_TERMINAL_DATA_SELECTION, &sel) != 0) return false;
    _ = c.ghostty_terminal_set(s.term, c.GHOSTTY_TERMINAL_OPT_SELECTION, null);
    s.stale = true;
    return true;
}

pub fn invalidate(s: *Self) void {
    s.stale = true;
    s.dirty = !s.visible;
    if (!s.dirty and !s.closing) _ = s.wake.?(s.owner);
}

pub fn emitEvent(s: *Self, event: []const u8) void {
    _ = s.emit.?(s.owner, event.ptr, @intCast(event.len));
}

fn queue(s: *Self, data: []const u8) void {
    if (s.broken or s.closing) return;
    if (data.len > max_text - s.pending_count) {
        s.broken = true;
        return;
    }
    @memcpy(s.pending[s.pending_count..][0..data.len], data);
    s.pending_count += data.len;
}
// Partial writes wait for WRITABLE. Replies and user input share this FIFO.

fn flush(s: *Self) void {
    if (s.blocked or s.broken or s.closing or !s.started or s.pending_count == 0) return;
    var n: u32 = 0;
    const rc = s.stream.write.?(s.owner, s.pending.ptr, @intCast(s.pending_count), &n);
    if (rc == c.LITHE_TERM_LATER and n == 0) {
        s.blocked = true;
        return;
    }
    if (rc != 0 or n == 0 or n > s.pending_count) {
        s.broken = true;
        return;
    }
    std.mem.copyForwards(u8, s.pending, s.pending[n..s.pending_count]);
    s.pending_count -= n;
    s.blocked = s.pending_count != 0;
}

pub fn canInput(s: *Self) bool {
    return s.started and !s.closing and !s.ended and !s.broken and s.visible;
}

pub fn send(s: *Self, data: []const u8) bool {
    if (!s.canInput() or data.len == 0 or data.len > max_text - s.pending_count) return false;
    s.queue(data);
    s.flush();
    return !s.broken;
}

pub fn input(s: *Self, data: []const u8) bool {
    if (!s.canInput() or data.len == 0 or data.len > max_text - s.pending_count) return false;
    const selected = s.deselect();
    const moved = s.bottom();
    defer if (selected or moved) s.invalidate();
    return s.send(data);
}

fn reply(_: c.GhosttyTerminal, user: ?*anyopaque, ptr: [*c]const u8, len: usize) callconv(.c) void {
    if (len != 0) from(user).queue(ptr[0..len]);
}

fn hold(_: c.GhosttyTerminal, user: ?*anyopaque, held: bool) callconv(.c) void {
    const s = from(user);
    s.held = held;
    s.held_since = platform.now();
}

fn sizeReport(_: c.GhosttyTerminal, user: ?*anyopaque, out: [*c]c.GhosttySizeReportSize) callconv(.c) bool {
    const s = from(user);
    if (s.cols == 0) return false;
    out.* = .{ .rows = @intCast(s.rows_count), .columns = @intCast(s.cols), .cell_width = s.cell_px_w, .cell_height = s.cell_px_h };
    return true;
}

fn scheme(_: c.GhosttyTerminal, user: ?*anyopaque, out: [*c]c.GhosttyColorScheme) callconv(.c) bool {
    out.* = if (c.ghostty_color_perceived_luminance(&from(user).look.solid.rgb()) > 0.5) c.GHOSTTY_COLOR_SCHEME_LIGHT else c.GHOSTTY_COLOR_SCHEME_DARK;
    return true;
}
const version = c.GHOSTTY_VT_VERSION;

fn identify(_: c.GhosttyTerminal, _: ?*anyopaque) callconv(.c) c.GhosttyString {
    const name = "ghostty " ++ version;
    return .{ .ptr = name, .len = name.len };
}

fn set(s: *Self, opt: c.GhosttyTerminalOption, v: ?*const anyopaque) !void {
    if (c.ghostty_terminal_set(s.term, opt, v) != 0) return error.TerminalOption;
}

fn setImageOption(s: *Self, opt: c.GhosttyTerminalOption, v: *const anyopaque) !void {
    // Ghostty builds without Kitty graphics still support text terminals.
    const rc = c.ghostty_terminal_set(s.term, opt, v);
    if (rc != 0 and rc != c.GHOSTTY_UNSUPPORTED) return error.TerminalOption;
}

fn apply(s: *Self) !void {
    const l = &s.look;
    const blink = true;
    try s.set(c.GHOSTTY_TERMINAL_OPT_COLOR_FOREGROUND, &l.foreground.rgb());
    try s.set(c.GHOSTTY_TERMINAL_OPT_COLOR_BACKGROUND, &l.solid.rgb());
    try s.set(c.GHOSTTY_TERMINAL_OPT_COLOR_CURSOR, &l.cursor.rgb());
    try s.set(c.GHOSTTY_TERMINAL_OPT_COLOR_PALETTE, &l.palette);
    try s.set(c.GHOSTTY_TERMINAL_OPT_DEFAULT_CURSOR_STYLE, &l.shape);
    try s.set(c.GHOSTTY_TERMINAL_OPT_DEFAULT_CURSOR_BLINK, &blink);
    try s.set(c.GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_LINES, &l.scrollback);
}

pub fn open(s: *Self) !void {
    errdefer s.close();
    try image.setup();
    s.look = appearance.defaults();
    s.pending = try alloc.alloc(u8, max_text);
    s.read_buf = try alloc.alloc(u8, 32 << 10);
    if (c.ghostty_terminal_new(null, &s.term, 80, 24) != 0 or c.ghostty_render_state_new(null, &s.render) != 0 or
        c.ghostty_render_state_row_iterator_new(null, &s.rows) != 0 or c.ghostty_render_state_row_cells_new(null, &s.cells) != 0 or
        c.ghostty_render_state_image_iterator_new(null, &s.images) != 0 or c.ghostty_key_encoder_new(null, &s.keys) != 0 or
        c.ghostty_key_event_new(null, &s.key_event) != 0 or
        c.ghostty_mouse_encoder_new(null, &s.mice) != 0 or
        c.ghostty_mouse_event_new(null, &s.mouse_event) != 0) return error.GhosttyInit;
    const bytes: usize = 512 << 20;
    const limit: u64 = image.storage_limit;
    const yes = true;
    const clusters = c.GhosttyTerminalModeConfig{ .mode = c.GHOSTTY_MODE_GRAPHEME_CLUSTER, .value = true };
    try s.set(c.GHOSTTY_TERMINAL_OPT_USERDATA, s);
    try s.set(c.GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES, &bytes);
    try s.setImageOption(c.GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_STORAGE_LIMIT, &limit);
    try s.setImageOption(c.GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_MEDIUM_FILE, &yes);
    try s.setImageOption(c.GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_MEDIUM_SHARED_MEM, &yes);
    var buf: [1024]u8 = undefined;
    const dir = platform.temporary(&buf);
    if (dir.len != 0) try s.setImageOption(c.GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_MEDIUM_TEMP_FILE, &c.GhosttyString{ .ptr = dir.ptr, .len = dir.len });
    try s.set(c.GHOSTTY_TERMINAL_OPT_MODE_DEFAULT, &clusters);
    try s.set(c.GHOSTTY_TERMINAL_OPT_MODE, &clusters);
    try s.set(c.GHOSTTY_TERMINAL_OPT_RENDER_HOLD, @ptrCast(&hold));
    _ = c.ghostty_mouse_encoder_set(s.mice, c.GHOSTTY_MOUSE_ENCODER_OPT_TRACK_LAST_CELL, &yes);
    try s.apply();
    s.stale = true;
}

pub fn close(s: *Self) void {
    s.closing = true;
    for (s.anchor) |a| c.ghostty_tracked_grid_ref_free(a);
    c.ghostty_mouse_event_free(s.mouse_event);
    c.ghostty_mouse_encoder_free(s.mice);
    c.ghostty_key_event_free(s.key_event);
    c.ghostty_key_encoder_free(s.keys);
    c.ghostty_render_state_image_iterator_free(s.images);
    c.ghostty_render_state_row_cells_free(s.cells);
    c.ghostty_render_state_row_iterator_free(s.rows);
    c.ghostty_render_state_free(s.render);
    c.ghostty_terminal_free(s.term);
    alloc.free(s.pending);
    alloc.free(s.read_buf);
    alloc.free(s.marked);
    s.grid_runs.deinit(alloc);
    s.frame.deinit();
}

fn fit(s: *Self, v: *const c.LitheViewportV1) i32 {
    const cols: u32 = @intFromFloat(std.math.clamp(fl(v.width -| 2 * pad_x) / s.look.cell_w, 2, max_cols));
    const rows: u32 = @intFromFloat(std.math.clamp(fl(v.height -| 2 * pad_y) / s.look.cell_h, 1, max_rows));
    const w: u32 = @intFromFloat(std.math.clamp(s.look.cell_w * fl(v.width_px) / fl(v.width) + 0.5, 1, 65536));
    const h: u32 = @intFromFloat(std.math.clamp(s.look.cell_h * fl(v.height_px) / fl(v.height) + 0.5, 1, 65536));
    if (cols == s.cols and rows == s.rows_count and w == s.cell_px_w and h == s.cell_px_h) return 0;
    const rc = s.stream.resize.?(s.owner, cols, rows, cols * w, rows * h);
    if (rc != 0) return rc;
    if (c.ghostty_terminal_resize(s.term, @intCast(cols), @intCast(rows), w, h) != 0) return c.LITHE_TERM_FAILED;
    s.cols = cols;
    s.rows_count = rows;
    s.cell_px_w = w;
    s.cell_px_h = h;
    s.stale = true;
    return 0;
}

pub fn configure(s: *Self, bytes: []const u8) i32 {
    if (s.closing) return c.LITHE_TERM_GONE;
    s.look = appearance.parse(bytes) catch return c.LITHE_TERM_INVALID;
    s.apply() catch return c.LITHE_TERM_FAILED;
    if (s.view.width != 0) {
        const rc = s.fit(&s.view);
        if (rc != 0) return rc;
    }
    s.invalidate();
    if (s.dirty and s.pending_count != 0) _ = s.wake.?(s.owner);
    return 0;
}

pub fn viewport(s: *Self, v: *const c.LitheViewportV1) i32 {
    if (s.closing) return c.LITHE_TERM_GONE;
    const focused = s.focused;
    if (v.width == 0 or v.height == 0 or v.width_px == 0 or v.height_px == 0) {
        if (v.visible != 0) return c.LITHE_TERM_INVALID;
        s.visible = false;
        s.focused = false;
        s.bar_dragging = false;
        s.on_surface = false;
    } else {
        const rc = s.fit(v);
        if (rc != 0) return rc;
        s.view = v.*;
        s.visible = v.visible != 0;
        s.focused = v.focused != 0;
        if (s.visible and s.dirty) s.invalidate();
    }
    if (focused != s.focused and s.started and !s.ended and s.mode(c.GHOSTTY_MODE_FOCUS_EVENT)) {
        var buf: [16]u8 = undefined;
        var n: usize = 0;
        if (c.ghostty_focus_encode(if (s.focused) c.GHOSTTY_FOCUS_GAINED else c.GHOSTTY_FOCUS_LOST, &buf, buf.len, &n) == 0) s.queue(buf[0..n]);
        s.flush();
    }
    return 0;
}

pub fn start(s: *Self) i32 {
    if (s.started or s.closing) return c.LITHE_TERM_INVALID;
    // No replies during prefill, and no clipboard callbacks at any point.
    s.set(c.GHOSTTY_TERMINAL_OPT_SIZE, @ptrCast(&sizeReport)) catch return c.LITHE_TERM_FAILED;
    s.set(c.GHOSTTY_TERMINAL_OPT_XTVERSION, @ptrCast(&identify)) catch return c.LITHE_TERM_FAILED;
    s.set(c.GHOSTTY_TERMINAL_OPT_COLOR_SCHEME, @ptrCast(&scheme)) catch return c.LITHE_TERM_FAILED;
    s.set(c.GHOSTTY_TERMINAL_OPT_WRITE_PTY, @ptrCast(&reply)) catch return c.LITHE_TERM_FAILED;
    s.started = true;
    s.emitEvent("{\"event\":\"ready\",\"program\":\"ghostty\",\"programVersion\":\"" ++ version ++ "\"}");
    return 0;
}

pub fn beginClose(s: *Self) i32 {
    if (s.closing) return c.LITHE_TERM_GONE;
    s.closing = true;
    _ = c.ghostty_terminal_set(s.term, c.GHOSTTY_TERMINAL_OPT_WRITE_PTY, null);
    s.pending_count = 0;
    s.blocked = false;
    return 0;
}

pub fn pump(s: *Self, events: u32, budget: u32) i32 {
    const known: u32 = c.LITHE_TERM_READABLE | c.LITHE_TERM_WRITABLE | c.LITHE_TERM_TICK;
    if (events == 0 or events & ~known != 0 or budget == 0) return c.LITHE_TERM_INVALID;
    if (!s.started) return if (s.closing) 0 else c.LITHE_TERM_GONE;
    const deadline = platform.now() + @as(i64, budget) * 1000;
    if (events & c.LITHE_TERM_WRITABLE != 0) s.blocked = false;
    s.flush();
    if (s.broken) return c.LITHE_TERM_FAILED;
    if (events & c.LITHE_TERM_READABLE != 0) s.reading = true;
    if (!s.reading or s.ended) return 0;
    var progress = false;
    var changed = false;
    var needs_wake = false;
    defer {
        if (changed) {
            s.stale = true;
            if (!s.visible) s.dirty = true;
        }
        if (needs_wake or (changed and !progress and s.visible and !s.closing)) _ = s.wake.?(s.owner);
    }
    var turn: usize = 0;
    while (s.pending_count < max_text / 2) : (turn += 1) {
        if (turn == 64 or (turn != 0 and platform.now() > deadline)) {
            needs_wake = true;
            break;
        }
        if (s.unparsed.len == 0) {
            var n: u32 = 0;
            const rc = s.stream.read.?(s.owner, s.read_buf.ptr, @intCast(s.read_buf.len), &n);
            if (rc == c.LITHE_TERM_LATER and n == 0) {
                s.reading = false;
                break;
            }
            if (rc == c.LITHE_TERM_EOF and n == 0) {
                s.reading = false;
                s.ended = true;
                changed = true;
                s.emitEvent("{\"event\":\"drained\"}");
                break;
            }
            if (rc != 0 or n == 0 or n > s.read_buf.len) return c.LITHE_TERM_FAILED;
            progress = true;
            s.unparsed = s.read_buf[0..n];
        }
        const n = @min(4096, s.unparsed.len);
        image.feed(s, s.unparsed[0..n]);
        s.unparsed = s.unparsed[n..];
        s.link = false;
        changed = true;
        s.flush();
        if (s.broken) return c.LITHE_TERM_FAILED;
    }
    return 0;
}

fn control(cp: u21) bool {
    return (cp < 32 and cp != '\t' and cp != '\r' and cp != '\n') or (cp >= 127 and cp < 160);
}

pub fn prefill(s: *Self, bytes: []const u8) i32 {
    if (s.started or s.closing) return c.LITHE_TERM_GONE;
    const view = std.unicode.Utf8View.init(bytes) catch return c.LITHE_TERM_INVALID;
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| if (control(cp)) return c.LITHE_TERM_INVALID;
    var rest = bytes;
    while (rest.len != 0) {
        const end = std.mem.findScalar(u8, rest, '\n') orelse rest.len;
        const cr = end < rest.len and end > 0 and rest[end - 1] == '\r';
        c.ghostty_terminal_vt_write(s.term, rest.ptr, end - @as(usize, @intFromBool(cr)));
        c.ghostty_terminal_vt_write(s.term, "\r\n", 2);
        rest = rest[@min(rest.len, end + 1)..];
    }
    if (bytes.len != 0) s.invalidate();
    return 0;
}
// Returned text is caller-owned. Discard picture placeholders with their marks.

pub fn text(s: *Self, selection: ?*const c.GhosttySelection) ![]u8 {
    var f: c.GhosttyFormatter = null;
    if (c.ghostty_formatter_terminal_new(null, &f, s.term) != 0) return error.Format;
    defer c.ghostty_formatter_free(f);
    const plain: c.GhosttyFormatterFormat = c.GHOSTTY_FORMATTER_FORMAT_PLAIN;
    const yes = true;
    var ptr: [*c]u8 = null;
    var n: usize = 0;
    defer if (ptr != null) c.ghostty_free(null, ptr, n);
    if (c.ghostty_formatter_set(f, c.GHOSTTY_FORMATTER_OPT_EMIT, &plain) != 0 or
        c.ghostty_formatter_set(f, c.GHOSTTY_FORMATTER_OPT_UNWRAP, &yes) != 0 or
        c.ghostty_formatter_set(f, c.GHOSTTY_FORMATTER_OPT_TRIM, &yes) != 0 or
        c.ghostty_formatter_set(f, c.GHOSTTY_FORMATTER_OPT_SELECTION, selection) != 0 or
        c.ghostty_formatter_format_alloc(f, null, &ptr, &n) != 0) return error.Format;
    return plainText(if (n == 0) "" else ptr[0..n]);
}

fn plainText(raw: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.ensureTotalCapacityPrecise(alloc, raw.len);
    var picture = false;
    var i: usize = 0;
    while (i < raw.len) {
        const len = std.unicode.utf8ByteSequenceLength(raw[i]) catch {
            i += 1;
            continue;
        };
        // A short sequence can still have valid text after its lead byte.
        if (len > raw.len - i) {
            i += 1;
            continue;
        }
        const bytes = raw[i .. i + len];
        const cp = std.unicode.utf8Decode(bytes) catch {
            i += 1;
            continue;
        };
        i += len;
        picture = cp == 0x10eeee or (picture and c.ghostty_unicode_codepoint_width(cp) == 0 and !control(cp));
        if (!picture and !control(cp)) out.appendSliceAssumeCapacity(bytes);
    }
    return out.toOwnedSlice(alloc);
}

pub fn output(s: *Self, copy: bool, dst: [*c]u8, cap: u32, n: [*c]u32) i32 {
    if (!s.started or (copy and s.closing)) return c.LITHE_TERM_GONE;
    if (dst == null or n == null or cap == 0 or cap > max_text) return c.LITHE_TERM_INVALID;
    var sel: c.GhosttySelection = undefined;
    if (copy and c.ghostty_terminal_get(s.term, c.GHOSTTY_TERMINAL_DATA_SELECTION, &sel) != 0) {
        n.* = 0;
        return 0;
    }
    const bytes = s.text(if (copy) &sel else null) catch return c.LITHE_TERM_FAILED;
    defer alloc.free(bytes);
    var start_at: usize = if (copy) 0 else bytes.len -| cap;
    var end = if (copy) @min(bytes.len, cap) else bytes.len;
    while (start_at < bytes.len and bytes[start_at] & 0xc0 == 0x80) start_at += 1;
    while (end > 0 and end < bytes.len and bytes[end] & 0xc0 == 0x80) end -= 1;
    @memcpy(dst[0 .. end - start_at], bytes[start_at..end]);
    n.* = @intCast(end - start_at);
    return 0;
}

test "formatted text skips malformed bytes without losing the valid suffix" {
    const bytes = try plainText("A\x1b\u{009b}\u{10eeee}\u{0301}界\xf0\x80Z");
    defer alloc.free(bytes);
    try std.testing.expectEqualStrings("A界Z", bytes);
}

test "partial reply precedes input and waits for writable" {
    const Writer = struct {
        fn write(_: u64, _: [*c]const u8, _: u32, n: [*c]u32) callconv(.c) i32 {
            n.* = 1;
            return 0;
        }
    };
    const s = try std.testing.allocator.create(Self);
    defer std.testing.allocator.destroy(s);
    s.reset(null, 1, 1);
    var storage: [16]u8 = undefined;
    s.pending = &storage;
    s.started = true;
    s.visible = true;
    s.stream.write = Writer.write;
    reply(null, s, "\x1b[0n", 4);
    s.flush();
    try std.testing.expect(s.blocked);
    try std.testing.expect(s.send("xy"));
    try std.testing.expectEqualStrings("[0nxy", s.pending[0..s.pending_count]);
    try std.testing.expect(s.pump(c.LITHE_TERM_TICK, 1) == 0);
    try std.testing.expectEqualStrings("[0nxy", s.pending[0..s.pending_count]);
    try std.testing.expect(s.pump(c.LITHE_TERM_WRITABLE, 1) == 0);
    try std.testing.expectEqualStrings("0nxy", s.pending[0..s.pending_count]);
}

pub fn clear(s: *Self) i32 {
    if (!s.started or s.closing) return c.LITHE_TERM_GONE;
    _ = c.ghostty_terminal_set(s.term, c.GHOSTTY_TERMINAL_OPT_SELECTION, null);
    c.ghostty_terminal_reset(s.term);
    s.dragging = false;
    s.anchored = false;
    s.bar_dragging = false;
    s.link = false;
    s.invalidate();
    return 0;
}

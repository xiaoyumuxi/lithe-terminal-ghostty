//! Cache visible rows until the VT changes. Each layer has independent Viva
//! limits on painted operations, UTF-8 bytes and text runs.
const std = @import("std");
const c = @import("abi");
const Session = @import("session.zig");
const Box = Session.Box;
const fl = Session.fl;
const input = @import("input.zig");
const image = @import("image.zig");
const Color = @import("look.zig").Rgba;
const alloc = @import("json.zig").alloc;
const now = @import("platform.zig").now;
const hold_limit = 1000000000;
const half = 530000000;
const max_ops = 16000;
pub const max_layers = 1024;
pub const PaintLayer = struct { owner: *Session, index: usize };
const Layer = struct { fill: usize = 0, fills: usize = 0, row: usize = 0, rows: usize = 0, under: bool = false, text: bool = false };
const Fill = struct { row: u16, left: u16, right: u16, color: Color };
const Run = struct { left: u16, right: u16, bytes: u32, color: Color, flags: u32, bold: bool, ascii: bool };
const Row = struct { item: u64 = 0, run: usize, runs: usize = 0, text: usize, bytes: usize = 0, select_from: u16 = 0, select_to: u16 = 0 };
pub const Frame = struct {
    fills: std.ArrayList(Fill),
    runs: std.ArrayList(Run),
    text: std.ArrayList(u8),
    rows: [Session.max_rows]Row,
    row_count: usize,
    cols: u16,
    layers: [max_layers]Layer,
    layer_count: usize,
    placements: [320]image.Placement,
    placement_count: usize,
    placed: [3]usize,
    ground: Color,
    solid: Color,
    foreground: Color,
    cursor_color: Color,
    cursor: c.GhosttyRenderStateCursor,
    cursor_shown: bool,
    cursor_next: i64,

    pub fn init(f: *Frame) void {
        f.fills = .empty;
        f.runs = .empty;
        f.text = .empty;
    }

    pub fn deinit(f: *Frame) void {
        f.fills.deinit(alloc);
        f.runs.deinit(alloc);
        f.text.deinit(alloc);
    }

    fn addFill(f: *Frame, y: u16, x: u16, right: u16, color: Color) !void {
        if (f.fills.items.len != 0) {
            const last = &f.fills.items[f.fills.items.len - 1];
            if (last.row == y and last.right == x and std.meta.eql(last.color, color)) {
                last.right = right;
                return;
            }
        }
        try f.fills.append(alloc, .{ .row = y, .left = x, .right = right, .color = color });
    }

    fn addText(f: *Frame, row: *Row, x: u16, right: u16, bytes: []const u8, color: Color, bold: bool, flags: u32, ligatures: bool) !void {
        try f.text.appendSlice(alloc, bytes);
        row.bytes += bytes.len;
        const ascii = bytes.len == 1 and right == x + 1 and bytes[0] >= 32 and bytes[0] < 127;
        if (ascii and row.runs != 0) {
            const last = &f.runs.items[f.runs.items.len - 1];
            if (last.ascii and
                last.right == x and
                last.bold == bold and
                std.meta.eql(last.color, color) and
                (last.flags & ~@as(u32, c.VIVA_TEXT_RUN_LIGATURES)) == flags)
            {
                if (ligatures) last.flags |= c.VIVA_TEXT_RUN_LIGATURES;
                last.right = right;
                last.bytes += 1;
                return;
            }
        }
        try f.runs.append(alloc, .{ .left = x, .right = right, .bytes = @intCast(bytes.len), .color = color, .flags = flags, .bold = bold, .ascii = ascii });
        row.runs += 1;
    }

    fn newLayer(f: *Frame, value: Layer) *Layer {
        const l = &f.layers[f.layer_count];
        f.layer_count += 1;
        l.* = value;
        return l;
    }

    fn plan(f: *Frame) void {
        f.layer_count = 0;
        var layer = f.newLayer(.{});
        var ops = 1 + 3 * f.placed[c.GHOSTTY_IMAGE_LAYER_BELOW_BACKGROUND];
        for (0..f.fills.items.len) |i| {
            if (ops == max_ops) {
                if (f.layer_count == max_layers / 2) break;
                layer = f.newLayer(.{ .fill = i });
                ops = 0;
            }
            layer.fills += 1;
            ops += 1;
        }
        const middle = 3 * f.placed[c.GHOSTTY_IMAGE_LAYER_BELOW_TEXT];
        if (ops + middle + f.row_count + 4 > max_ops) {
            layer = f.newLayer(.{});
            ops = 0;
        }
        layer.under = true;
        layer.text = true;
        ops += middle + f.row_count + 2;
        var bytes: usize = 0;
        var runs: usize = 0;
        for (f.rows[0..f.row_count], 0..) |row, y| {
            if (ops == max_ops or bytes + row.bytes > 65536 or runs + row.runs + 2 > 32768) {
                if (f.layer_count == max_layers - 1) break;
                layer = f.newLayer(.{ .row = y, .text = true });
                ops = 1;
                bytes = 0;
                runs = 0;
            }
            layer.rows += 1;
            ops += 1;
            bytes += row.bytes;
            runs += row.runs + 2;
        }
        if (ops + 3 * f.placed[c.GHOSTTY_IMAGE_LAYER_ABOVE_TEXT] > max_ops) _ = f.newLayer(.{});
    }

    fn span(f: *const Frame) [2]u16 {
        const cur = f.cursor;
        const left = cur.viewport_x -| @as(u16, @intFromBool(cur.wide_tail));
        const row = f.rows[cur.viewport_y];
        for (f.runs.items[row.run..][0..row.runs]) |r| if (r.left == left and r.right == left + 2 and !r.ascii) return .{ left, left + 2 };
        return .{ left, left + 1 };
    }
};

fn rowItem(id: c.GhosttyRenderStateRowId) u64 {
    var h = id.bits[0];
    for (0..2) |i| {
        h = (h ^ h >> 32) *% 0x9e3779b97f4a7c15;
        h = (h ^ h >> 29) *% 0xbf58476d1ce4e5b9;
        if (i == 0) h +%= id.bits[1];
    }
    return @max(1, h ^ h >> 32);
}

fn contrast(a: Color, b: Color) f64 {
    return c.ghostty_color_contrast(&a.rgb(), &b.rgb());
}

fn cellData(s: *Session, comptime name: []const u8, out: *anyopaque) c.GhosttyResult {
    return c.ghostty_render_state_row_cells_get(s.cells, @field(c, "GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_" ++ name), out);
}

fn addCell(s: *Session, colors: *const c.GhosttyRenderStateColors, y: u16, x: u16) !void {
    const f = &s.frame;
    var cell: c.GhosttyCell = 0;
    var wide: c.GhosttyCellWide = c.GHOSTTY_CELL_WIDE_NARROW;
    if (cellData(s, "RAW", &cell) != 0 or cell == 0) return;
    _ = c.ghostty_cell_get(cell, c.GHOSTTY_CELL_DATA_WIDE, &wide);
    if (wide == c.GHOSTTY_CELL_WIDE_SPACER_TAIL) return;
    var styled = false;
    var has_text = false;
    _ = c.ghostty_cell_get(cell, c.GHOSTTY_CELL_DATA_HAS_TEXT, &has_text);
    _ = c.ghostty_cell_get(cell, c.GHOSTTY_CELL_DATA_HAS_STYLING, &styled);
    const right = x + @as(u16, if (wide == c.GHOSTTY_CELL_WIDE_WIDE) 2 else 1);
    var style: c.GhosttyStyle = .{};
    if (styled) _ = cellData(s, "STYLE", &style);
    const bold = style.flags & c.GHOSTTY_STYLE_FLAG_BOLD != 0;
    var own_fg = false;
    var own_bg = false;
    var fg = f.foreground;
    var bg = f.solid;
    var rgb: c.GhosttyColorRgb = undefined;
    if (styled) {
        if (bold and style.fg_color.tag == c.GHOSTTY_STYLE_COLOR_PALETTE and style.fg_color.value.palette < 8) {
            fg = Color.from(colors.palette[style.fg_color.value.palette + 8]);
            own_fg = true;
        } else if (cellData(s, "FG_COLOR", &rgb) == 0) {
            fg = Color.from(rgb);
            own_fg = true;
        }
    }
    if (cellData(s, "BG_COLOR", &rgb) == 0) {
        bg = Color.from(rgb);
        own_bg = true;
    }
    if (style.flags & c.GHOSTTY_STYLE_FLAG_INVERSE != 0) {
        std.mem.swap(Color, &fg, &bg);
        own_bg = true;
    } else if (own_bg and !own_fg and contrast(fg, bg) < 3 and contrast(f.solid, bg) > contrast(fg, bg)) {
        fg = f.solid;
    }
    if (style.flags & c.GHOSTTY_STYLE_FLAG_FAINT != 0) fg.a = @intCast(@as(u16, fg.a) * 3 / 5);
    if (own_bg and !std.meta.eql(bg, f.ground)) try f.addFill(y, x, right, bg);
    var flags: u32 = 0;
    if (style.flags & c.GHOSTTY_STYLE_FLAG_ITALIC != 0) flags |= c.VIVA_TEXT_RUN_ITALIC;
    if (style.flags & c.GHOSTTY_STYLE_UNDERLINE_MASK != 0) flags |= c.VIVA_TEXT_RUN_UNDERLINE;
    if (style.flags & c.GHOSTTY_STYLE_FLAG_STRIKETHROUGH != 0) flags |= c.VIVA_TEXT_RUN_STRIKE;
    var bytes: [60]u8 = undefined;
    var buf = c.GhosttyBuffer{ .ptr = &bytes, .cap = bytes.len };
    var text: []const u8 = "";
    if (has_text and style.flags & c.GHOSTTY_STYLE_FLAG_INVISIBLE == 0) {
        const rc = cellData(s, "GRAPHEMES_UTF8", &buf);
        if (rc == 0 and buf.len <= bytes.len) text = bytes[0..buf.len] else if (rc == c.GHOSTTY_OUT_OF_SPACE) text = "\u{fffd}";
    }
    if (std.mem.startsWith(u8, text, "\u{10eeee}")) return;
    if (text.len == 0 or std.mem.eql(u8, text, " ")) {
        if (flags & (c.VIVA_TEXT_RUN_UNDERLINE | c.VIVA_TEXT_RUN_STRIKE) == 0) return;
        text = "  "[0 .. right - x];
    }
    try f.addText(&f.rows[y], x, right, text, fg, bold, flags, s.look.ligatures);
}

fn prepare(s: *Session, ctx: c.VivaCtx) !void {
    const f = &s.frame;
    if (s.held and f.layer_count != 0 and now() - s.held_since < hold_limit) return;
    if (s.animate_at != 0 and now() >= s.animate_at) s.stale = true;
    if (!s.stale and f.layer_count != 0) return;
    image.tick(s);
    var colors = c.GhosttyRenderStateColors{ .size = @sizeOf(c.GhosttyRenderStateColors) };
    var cols: u16 = 0;
    if (c.ghostty_render_state_update(s.render, s.term) != 0 or
        c.ghostty_render_state_get(s.render, c.GHOSTTY_RENDER_STATE_DATA_COLS, &cols) != 0 or
        cols > Session.max_cols or
        c.ghostty_render_state_get(s.render, c.GHOSTTY_RENDER_STATE_DATA_COLORS, &colors) != 0 or
        c.ghostty_render_state_get(s.render, c.GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR, @ptrCast(&s.rows)) != 0) return error.Render;
    f.cursor = .{ .size = @sizeOf(c.GhosttyRenderStateCursor) };
    _ = c.ghostty_render_state_get(s.render, c.GHOSTTY_RENDER_STATE_DATA_CURSOR, &f.cursor);
    f.cols = cols;
    f.row_count = 0;
    f.layer_count = 0;
    f.fills.clearRetainingCapacity();
    f.text.clearRetainingCapacity();
    f.runs.clearRetainingCapacity();
    f.solid = Color.from(colors.background);
    f.ground = if (std.meta.eql(f.solid, s.look.solid)) s.look.ground else f.solid;
    f.foreground = Color.from(colors.foreground);
    f.cursor_color = if (colors.cursor_has_value) Color.from(colors.cursor) else f.foreground;
    if (std.meta.eql(f.cursor_color.rgb(), s.look.cursor.rgb())) f.cursor_color = s.look.cursor;
    while (f.row_count < f.rows.len and c.ghostty_render_state_row_iterator_next(s.rows)) {
        const y: u16 = @intCast(f.row_count);
        const row = &f.rows[y];
        f.row_count += 1;
        row.* = .{ .run = f.runs.items.len, .text = f.text.items.len };
        var id: c.GhosttyRenderStateRowId = undefined;
        if (c.ghostty_render_state_row_get(s.rows, c.GHOSTTY_RENDER_STATE_ROW_DATA_ID, &id) == 0) row.item = rowItem(id);
        var sel = c.GhosttyRenderStateRowSelection{ .size = @sizeOf(c.GhosttyRenderStateRowSelection) };
        if (c.ghostty_render_state_row_get(s.rows, c.GHOSTTY_RENDER_STATE_ROW_DATA_SELECTION, &sel) == 0) {
            row.select_from = sel.start_x;
            row.select_to = sel.end_x +| 1;
        }
        if (c.ghostty_render_state_row_get(s.rows, c.GHOSTTY_RENDER_STATE_ROW_DATA_CELLS, @ptrCast(&s.cells)) != 0) continue;
        var x: u16 = 0;
        while (x < cols and c.ghostty_render_state_row_cells_next(s.cells)) : (x += 1) try addCell(s, &colors, y, x);
    }
    image.prepare(s, ctx);
    f.plan();
    s.stale = false;
}

fn box(x: f32, y: f32, w: f32, h: f32) Box {
    return .{ .x = x, .y = y, .w = w, .h = h };
}

fn cells(s: *Session, row: usize, left: u32, right: u32) Box {
    return box(Session.pad_x + fl(left) * s.look.cell_w, Session.pad_y + fl(row) * s.look.cell_h, fl(right -| left) * s.look.cell_w, s.look.cell_h);
}

fn block(s: *Session) bool {
    return s.frame.cursor_shown and s.focused and s.frame.cursor.visual_style == c.GHOSTTY_CURSOR_STYLE_BLOCK;
}

fn cursorBox(s: *Session) Box {
    const range = s.frame.span();
    return cells(s, s.frame.cursor.viewport_y, range[0], range[1]);
}

fn placeCursor(s: *Session, info: *const c.VivaPaintInfo) void {
    const f = &s.frame;
    const cur = f.cursor;
    f.cursor_next = 0;
    f.cursor_shown = cur.visible and cur.viewport_has_value and cur.viewport_y < f.row_count and cur.viewport_x < f.cols and !s.ended and s.composing == 0;
    if (!f.cursor_shown or !s.focused or !cur.blinking) {
        s.blink_seen = false;
        return;
    }
    if (!s.blink_seen or s.blink_x != cur.viewport_x or s.blink_y != cur.viewport_y) {
        s.blink_seen = true;
        s.blink_x = cur.viewport_x;
        s.blink_y = cur.viewport_y;
        s.blink_since = info.now_ns;
    }
    const elapsed = info.now_ns -| s.blink_since;
    if (elapsed >= 20000000000 or info.flags & c.VIVA_PAINT_FLAG_REDUCE_MOTION != 0 or info.flags & c.VIVA_PAINT_FLAG_HAS_CLOCK == 0) return;
    const phase = @mod(@max(0, elapsed), 2 * half);
    f.cursor_shown = phase < half;
    f.cursor_next = @as(i64, if (f.cursor_shown) half else 2 * half) - phase;
}

pub fn barGeometry(s: *Session, width: f32, height: f32) ?Box {
    const bar = s.scrollbar();
    if (s.alternate() or bar.total <= bar.len or width <= 10 or height <= 0) return null;
    const h = @min(height, @max(20, height * fl(bar.len) / fl(bar.total)));
    const y = @round((height - h) * fl(bar.offset) / fl(bar.total - bar.len));
    return box(width - 8, std.math.clamp(y, 0, height - h), 6, h);
}

pub fn caret(s: *Session, out: *Box) i32 {
    if (!s.started or s.closing) return c.LITHE_TERM_LATER;
    var x: u16 = 0;
    var y: u16 = 0;
    _ = c.ghostty_terminal_get(s.term, c.GHOSTTY_TERMINAL_DATA_CURSOR_X, &x);
    _ = c.ghostty_terminal_get(s.term, c.GHOSTTY_TERMINAL_DATA_CURSOR_Y, &y);
    const bar = s.scrollbar();
    var row = y +| (bar.total -| bar.len -| bar.offset);
    if (bar.len != 0) row = @min(row, bar.len - 1);
    out.* = cells(s, row, x, @as(u32, x) + 1 +| s.composing);
    return 0;
}
const Canvas = struct {
    s: *Session,
    ctx: c.VivaCtx,
    rc: i32 = 0,

    fn fill(self: *Canvas, r: Box, color: Color) void {
        if (self.rc != 0 or r.w <= 0 or r.h <= 0) return;
        const args = c.VivaPaintRectArgs{ .size = @sizeOf(c.VivaPaintRectArgs), .x = r.x, .y = r.y, .width = r.w, .height = r.h, .color = color.literal() };
        self.rc = c.viva_paint_rect(self.s.call, self.ctx, &args);
    }

    fn images(self: *Canvas, layer: c.GhosttyImageLayer) void {
        const s = self.s;
        const f = &s.frame;
        for (f.placements[0..f.placement_count]) |*p| {
            if (self.rc != 0) return;
            if (p.layer != layer) continue;
            const clip = c.VivaPaintClipArgs{ .size = @sizeOf(c.VivaPaintClipArgs), .x = p.clip.x, .y = p.clip.y, .width = p.clip.w, .height = p.clip.h };
            const args = c.VivaPaintImageArgs{ .size = @sizeOf(c.VivaPaintImageArgs), .handle = p.handle, .x = p.all.x, .y = p.all.y, .width = p.all.w, .height = p.all.h };
            self.rc = c.viva_paint_clip(s.call, self.ctx, &clip);
            if (self.rc != 0) return;
            const rc = c.viva_paint_image(s.call, self.ctx, &args);
            self.rc = c.viva_paint_unclip(s.call, self.ctx, &clip);
            if (rc != 0) self.rc = rc;
        }
    }

    fn cursor(self: *Canvas) void {
        const s = self.s;
        const f = &s.frame;
        if (s.composing != 0) {
            var r: Box = undefined;
            if (caret(s, &r) == 0) {
                r.w -= s.look.cell_w;
                self.fill(r, f.solid);
            }
            return;
        }
        if (!f.cursor_shown or block(s)) return;
        const r = cursorBox(s);
        const color = f.cursor_color;
        if (s.focused and f.cursor.visual_style == c.GHOSTTY_CURSOR_STYLE_BAR) {
            self.fill(box(r.x, r.y, @min(s.look.bar, r.w), r.h), color);
        } else if (s.focused and f.cursor.visual_style == c.GHOSTTY_CURSOR_STYLE_UNDERLINE) {
            const h = @min(s.look.underline, r.h);
            self.fill(box(r.x, r.y + r.h - h, r.w, h), color);
        } else {
            self.fill(box(r.x, r.y, r.w, 1), color);
            self.fill(box(r.x, r.y + r.h - 1, r.w, 1), color);
            self.fill(box(r.x, r.y, 1, r.h), color);
            self.fill(box(r.x + r.w - 1, r.y, 1, r.h), color);
        }
    }

    fn overlay(self: *Canvas) void {
        const s = self.s;
        const f = &s.frame;
        var y: usize = s.link_from.y;
        while (s.link and y <= s.link_to.y and y < f.row_count and y - s.link_from.y < 4) : (y += 1) {
            const r = cells(s, y, if (y == s.link_from.y) s.link_from.x else 0, if (y == s.link_to.y) @as(u32, s.link_to.x) + 1 else f.cols);
            self.fill(box(r.x, r.y + r.h - 1, r.w, 1), f.foreground);
        }
        self.cursor();
        const bar = s.scrollbar();
        if (s.on_surface or s.bar_dragging or bar.offset + bar.len < bar.total) {
            if (barGeometry(s, fl(s.view.width), fl(s.view.height))) |r| {
                var ink = f.foreground;
                ink.a = if (s.bar_hover or s.bar_dragging) 140 else 56;
                self.fill(r, ink);
            }
        }
    }

    fn put(self: *Canvas, r: Run, left: u16, right: u16, color: Color) void {
        const s = self.s;
        const l = @max(r.left, left);
        const h = @min(r.right, right);
        if (l >= h) return;
        s.grid_runs.appendAssumeCapacity(.{ .column = l, .bytes = if (r.ascii) h - l else r.bytes, .cells = h - l, .flags = r.flags, .color = color.literal(), .weight = if (r.bold) @max(s.look.weight, 0.4) else s.look.weight });
    }

    fn text(self: *Canvas, layer: Layer) void {
        if (self.rc != 0) return;
        const s = self.s;
        const f = &s.frame;
        var mono = c.VivaMonoCellMetricsArgs{ .size = @sizeOf(c.VivaMonoCellMetricsArgs), .font_size = s.look.size, .mono_face = s.look.face };
        self.rc = c.viva_mono_cell(s.call, self.ctx, &mono);
        if (self.rc != 0) return;
        const h = if (mono.height > 0) mono.height else s.look.cell_h;
        const range = if (block(s)) f.span() else [2]u16{ 0xffff, 0 };
        s.grid_runs.clearRetainingCapacity();
        s.grid_runs.ensureTotalCapacity(alloc, f.runs.items.len + 2 * f.row_count + 2) catch {
            self.rc = c.VIVA_ERR_INTERNAL;
            return;
        };
        var lines: [Session.max_rows]c.VivaGridLine = undefined;
        var count: u32 = 0;
        for (layer.row..layer.row + layer.rows) |y| {
            const row = f.rows[y];
            if (row.runs == 0) continue;
            const first = s.grid_runs.items.len;
            for (f.runs.items[row.run..][0..row.runs]) |r| {
                if (y != f.cursor.viewport_y or
                    r.right <= range[0] or
                    r.left >= range[1]) self.put(r, r.left, r.right, r.color) else if (!r.ascii) self.put(r, r.left, r.right, f.solid) else {
                    self.put(r, r.left, range[0], r.color);
                    self.put(r, range[0], range[1], f.solid);
                    self.put(r, range[1], r.right, r.color);
                }
            }
            const cols = @min(f.cols, f.runs.items[row.run + row.runs - 1].right + 1);
            lines[count] = .{ .item = row.item, .x = Session.pad_x, .y = Session.pad_y + fl(y) * s.look.cell_h + (s.look.cell_h - h) * 0.5, .width = fl(cols) * s.look.cell_w + 1, .height = h, .text = Session.str(f.text.items[row.text..][0..row.bytes]), .runs = s.grid_runs.items[first..].ptr, .run_count = @intCast(s.grid_runs.items.len - first) };
            count += 1;
        }
        if (count == 0) return;
        const args = c.VivaPaintGridArgs{ .size = @sizeOf(c.VivaPaintGridArgs), .line_count = count, .lines = &lines, .font_size = s.look.size, .cell_width = s.look.cell_w, .mono_face = s.look.face };
        self.rc = c.viva_paint_grid(s.call, self.ctx, &args);
    }
};

fn onPaint(ctx: c.VivaCtx, owner: u64, generation: u64, info: [*c]const c.VivaPaintInfo, user: ?*anyopaque) callconv(.c) i32 {
    const at: *PaintLayer = @ptrCast(@alignCast(user orelse return c.VIVA_ERR_INVALID_ARG));
    const s = at.owner;
    const f = &s.frame;
    if (!s.bound or owner != s.owner or generation != s.generation or info == null or info.*.size != @sizeOf(c.VivaPaintInfo)) return c.VIVA_ERR_INVALID_ARG;
    if (!s.visible or s.closing or at.index >= f.layer_count) return 0;
    var canvas = Canvas{ .s = s, .ctx = ctx };
    const layer = f.layers[at.index];
    if (at.index == 0) {
        placeCursor(s, info);
        canvas.fill(box(0, 0, fl(s.view.width), fl(s.view.height)), f.ground);
        canvas.images(c.GHOSTTY_IMAGE_LAYER_BELOW_BACKGROUND);
    }
    for (f.fills.items[layer.fill..][0..layer.fills]) |v| canvas.fill(cells(s, v.row, v.left, v.right), v.color);
    if (layer.under) {
        canvas.images(c.GHOSTTY_IMAGE_LAYER_BELOW_TEXT);
        for (f.rows[0..f.row_count], 0..) |row, y| if (row.select_to > row.select_from) canvas.fill(cells(s, y, row.select_from, row.select_to), s.look.selection);
        if (block(s)) canvas.fill(cursorBox(s), f.cursor_color);
    }
    if (layer.text) canvas.text(layer);
    if (at.index + 1 < f.layer_count) return canvas.rc;
    canvas.images(c.GHOSTTY_IMAGE_LAYER_ABOVE_TEXT);
    canvas.overlay();
    var next = f.cursor_next;
    if (s.held or s.animate_at != 0) {
        const left = (if (s.held) s.held_since + hold_limit else s.animate_at) - now();
        if (left <= 0) {
            _ = s.wake.?(s.owner);
        } else if (next == 0 or left < next) next = left;
    }
    if (canvas.rc != 0 or next <= 0) return canvas.rc;
    const frame = c.VivaRequestFrameArgs{ .size = @sizeOf(c.VivaRequestFrameArgs), .delay_ns = next };
    return c.viva_request_frame_in(s.call, ctx, &frame);
}

fn layout(s: *Session) c.VivaLayoutArgs {
    return .{ .size = @sizeOf(c.VivaLayoutArgs), .width = fl(s.view.width), .height = fl(s.view.height), .clip = 1, .mask = c.VIVA_LAYOUT_WIDTH | c.VIVA_LAYOUT_HEIGHT | c.VIVA_LAYOUT_CLIP };
}

fn children(ctx: c.VivaCtx, user: ?*anyopaque) callconv(.c) i32 {
    const s = Session.from(user);
    const full = layout(s);
    const flat = c.VivaLayoutArgs{ .size = @sizeOf(c.VivaLayoutArgs), .width = fl(s.view.width), .mask = c.VIVA_LAYOUT_WIDTH | c.VIVA_LAYOUT_HEIGHT | c.VIVA_LAYOUT_SHRINK };
    for (0..s.frame.layer_count) |i| {
        const last = i + 1 == s.frame.layer_count;
        s.paint_layers[i] = .{ .owner = s, .index = i };
        const draw = c.VivaDrawArgs{ .size = @sizeOf(c.VivaDrawArgs), .on_paint = onPaint, .user = &s.paint_layers[i], .owner = s.owner, .generation = s.generation };
        var rc = c.viva_draw(s.call, ctx, &draw);
        if (rc != 0) return rc;
        rc = c.viva_layout(s.call, ctx, if (last) &full else &flat);
        if (rc != 0) return rc;
        if (!last) {
            rc = c.viva_slot(s.call, ctx);
            if (rc != 0) return rc;
        }
    }
    const label = Session.str("Terminal");
    s.whole_keyboard = input.whole(s);
    var flags: u32 = c.VIVA_CONTROL_TEXT_NAVIGATION_KEYS;
    if (s.look.option_as_meta) flags |= c.VIVA_CONTROL_TEXT_ALT_SENDS_ESCAPE;
    if (s.whole_keyboard) flags |= c.VIVA_CONTROL_TEXT_KEY_RELEASES;
    const args = c.VivaControlArgs{ .size = @sizeOf(c.VivaControlArgs), .key = 1, .role = c.VIVA_ROLE_TERMINAL, .cursor = input.shape(s), .label = &label, .on_key = input.onKey, .key_user = s, .on_pointer = input.onPointer, .pointer_user = s, .on_scroll = input.onScroll, .scroll_user = s, .on_text = input.onText, .text_user = s, .owner = s.owner, .generation = s.generation, .text_flags = flags };
    var state: u32 = 0;
    return c.viva_control(s.call, ctx, &args, &state);
}

pub fn declare(s: *Session, ctx: c.VivaCtx) i32 {
    if (!s.visible or s.closing) return 0;
    // A failed VT refresh leaves the last complete frame usable. Once a
    // rebuild starts, prepare clears layer_count until planning succeeds.
    prepare(s, ctx) catch {
        if (s.frame.layer_count == 0) return c.VIVA_ERR_INTERNAL;
    };
    if (s.frame.layer_count == 1) return children(ctx, s);
    const rc = c.viva_layout(s.call, ctx, &layout(s));
    return if (rc != 0) rc else c.viva_column(s.call, ctx, 2, 0, 0, children, s);
}

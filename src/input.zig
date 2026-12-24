//! Host events are borrowed. Keep only the IME state Viva will read after return
//! and tracked Ghostty references (not raw grid cells) between callbacks.
const std = @import("std");
const c = @import("abi");
const Session = @import("session.zig");
const fl = Session.fl;
const alloc = @import("json.zig").alloc;
const paint = @import("paint.zig");
const primary = if (@import("builtin").os.tag == .macos) c.VIVA_MODIFIER_META else c.VIVA_MODIFIER_CONTROL;
const shift = c.VIVA_MODIFIER_SHIFT;
const Ref = c.GhosttyGridRef;
const Coord = c.GhosttyPointCoordinate;
const Selection = c.GhosttySelection;
const Pointer = c.VivaPointerEvent;

fn active(owner: u64, generation: u64, event: anytype, user: ?*anyopaque) ?*Session {
    if (user == null or event == null or event.*.size != @sizeOf(@TypeOf(event.*))) return null;
    const s = Session.from(user);
    return if (s.bound and !s.settings and s.owner == owner and s.generation == generation) s else null;
}

fn named(code: u32) c.GhosttyKey {
    if (code >= c.VIVA_KEYCODE_F1 and code < c.VIVA_KEYCODE_F1 + 12) return @as(u32, c.GHOSTTY_KEY_F1) + (code - c.VIVA_KEYCODE_F1);
    inline for (.{ "TAB", "ENTER", "SPACE", "ESCAPE", "HOME", "END", "BACKSPACE", "DELETE", "PAGE_UP", "PAGE_DOWN", "INSERT", "SHIFT_LEFT", "SHIFT_RIGHT", "CONTROL_LEFT", "CONTROL_RIGHT", "ALT_LEFT", "ALT_RIGHT", "META_LEFT", "META_RIGHT", "CAPS_LOCK" }) |name| if (code == @field(c, "VIVA_KEYCODE_" ++ name)) return @field(c, "GHOSTTY_KEY_" ++ name);
    inline for (.{ "LEFT", "RIGHT", "UP", "DOWN" }) |name| if (code == @field(c, "VIVA_KEYCODE_" ++ name)) return @field(c, "GHOSTTY_KEY_ARROW_" ++ name);
    return c.GHOSTTY_KEY_UNIDENTIFIED;
}

fn letter(ch: u8) c.GhosttyKey {
    const keys = [_]u32{ c.GHOSTTY_KEY_BACKQUOTE, c.GHOSTTY_KEY_BACKSLASH, c.GHOSTTY_KEY_BRACKET_LEFT, c.GHOSTTY_KEY_BRACKET_RIGHT, c.GHOSTTY_KEY_COMMA, c.GHOSTTY_KEY_EQUAL, c.GHOSTTY_KEY_MINUS, c.GHOSTTY_KEY_PERIOD, c.GHOSTTY_KEY_QUOTE, c.GHOSTTY_KEY_SEMICOLON, c.GHOSTTY_KEY_SLASH };
    if (std.ascii.isAlphabetic(ch)) return @as(u32, c.GHOSTTY_KEY_A) + (std.ascii.toLower(ch) - 'a');
    if (std.ascii.isDigit(ch)) return @as(u32, c.GHOSTTY_KEY_DIGIT_0) + (ch - '0');
    return keys[std.mem.findScalar(u8, "`\\[],=-.';/", ch) orelse return c.GHOSTTY_KEY_UNIDENTIFIED];
}

fn kitty(s: *Session) u8 {
    var flags: u8 = 0;
    _ = c.ghostty_terminal_get(s.term, c.GHOSTTY_TERMINAL_DATA_KITTY_KEYBOARD_FLAGS, &flags);
    return flags;
}

pub fn whole(s: *Session) bool {
    return kitty(s) & (c.GHOSTTY_KITTY_KEY_REPORT_EVENTS | c.GHOSTTY_KITTY_KEY_REPORT_ALL) != 0;
}

fn span(v: c.VivaStr) ?[]const u8 {
    if (v.len == 0) return "";
    if (v.data == null or v.len > Session.max_text) return null;
    return v.data[0..v.len];
}

fn keyInput(s: *Session, code: u32, mods: u32, text: []const u8, typed: []const u8, action: c.GhosttyKeyAction) bool {
    if (!s.canInput()) return false;
    const flags = kitty(s);
    const release = action == c.GHOSTTY_KEY_ACTION_RELEASE;
    if (release and flags & c.GHOSTTY_KITTY_KEY_REPORT_EVENTS == 0) return false;
    if (mods & c.VIVA_MODIFIER_META != 0 and flags == 0) {
        const line: []const u8 = switch (code) {
            c.VIVA_KEYCODE_LEFT => "\x01",
            c.VIVA_KEYCODE_RIGHT => "\x05",
            c.VIVA_KEYCODE_BACKSPACE => "\x15",
            else => return false,
        };
        return primary == c.VIVA_MODIFIER_META and mods == primary and s.input(line);
    }
    var key = named(code);
    var plain: u32 = 0;
    var utf8: []const u8 = "";
    var consumed: c.GhosttyMods = 0;
    if (code == c.VIVA_KEYCODE_SPACE) {
        plain = ' ';
        utf8 = " ";
    } else if (key == c.GHOSTTY_KEY_UNIDENTIFIED) {
        if (text.len == 0 or !std.unicode.utf8ValidateSlice(text) or !std.unicode.utf8ValidateSlice(typed)) return false;
        if ((std.unicode.utf8ByteSequenceLength(text[0]) catch return false) == text.len) plain = std.unicode.utf8Decode(text) catch return false;
        if (plain < 128) {
            key = letter(@intCast(plain));
            plain = std.ascii.toLower(@intCast(plain));
        }
        const shown = if (mods & (c.VIVA_MODIFIER_ALT | c.VIVA_MODIFIER_CONTROL) != 0 or typed.len == 0) text else typed;
        if (shown[0] >= 32 and shown[0] != 127) utf8 = shown;
        if (utf8.len != 0 and shown.ptr == typed.ptr) consumed = @intCast(mods & shift);
    }
    const option: c.GhosttyOptionAsAlt = c.GHOSTTY_OPTION_AS_ALT_TRUE;
    _ = c.ghostty_key_encoder_set_from_terminal(s.keys, s.term);
    _ = c.ghostty_key_encoder_set(s.keys, c.GHOSTTY_KEY_ENCODER_OPT_MACOS_OPTION_AS_ALT, &option);
    _ = c.ghostty_key_event_set_action(s.key_event, action);
    _ = c.ghostty_key_event_set_key(s.key_event, key);
    _ = c.ghostty_key_event_set_mods(s.key_event, @intCast(mods));
    _ = c.ghostty_key_event_set_consumed_mods(s.key_event, consumed);
    _ = c.ghostty_key_event_set_unshifted_codepoint(s.key_event, plain);
    _ = c.ghostty_key_event_set_utf8(s.key_event, .{ .ptr = utf8.ptr, .len = utf8.len });
    defer _ = c.ghostty_key_event_set_utf8(s.key_event, .{});
    var data: [256]u8 = undefined;
    var n: usize = 0;
    if (c.ghostty_key_encoder_encode(s.keys, s.key_event, &data, data.len, &n) != 0 or n == 0 or n > data.len) return false;
    const modifier = code >= c.VIVA_KEYCODE_SHIFT_LEFT and code <= c.VIVA_KEYCODE_META_RIGHT;
    return if (release or modifier) s.send(data[0..n]) else s.input(data[0..n]);
}

pub fn onKey(owner: u64, generation: u64, event: [*c]const c.VivaKeyEvent, user: ?*anyopaque) callconv(.c) i32 {
    const s = active(owner, generation, event, user) orelse return 0;
    const e = event.*;
    if (e.modifiers > 15) return 0;
    const release = e.flags & c.VIVA_KEY_RELEASE != 0;
    if (!s.whole_keyboard and (release or (e.key == 0 and e.modifiers & ~@as(u32, shift) == 0))) return 0;
    return @intFromBool(keyInput(s, e.key, e.modifiers, span(e.text) orelse return 0, span(e.typed) orelse return 0, if (release) c.GHOSTTY_KEY_ACTION_RELEASE else if (e.flags & c.VIVA_KEY_REPEAT != 0) c.GHOSTTY_KEY_ACTION_REPEAT else c.GHOSTTY_KEY_ACTION_PRESS));
}

fn paste(s: *Session, text: []const u8) bool {
    const data = alloc.dupe(u8, text) catch return false;
    defer alloc.free(data);
    const bracketed = s.mode(c.GHOSTTY_MODE_BRACKETED_PASTE);
    var n: usize = 0;
    _ = c.ghostty_paste_encode(data.ptr, data.len, bracketed, null, 0, &n);
    if (n == 0) return true;
    if (n > Session.max_text) return false;
    const out = alloc.alloc(u8, n) catch return false;
    defer alloc.free(out);
    return c.ghostty_paste_encode(data.ptr, data.len, bracketed, out.ptr, n, &n) == 0 and n <= out.len and s.input(out[0..n]);
}

pub fn onText(owner: u64, generation: u64, event: [*c]const c.VivaTextEvent, state: [*c]c.VivaTextState, user: ?*anyopaque) callconv(.c) i32 {
    const invalid = c.VIVA_ERR_INVALID_ARG;
    const s = active(owner, generation, event, user) orelse return invalid;
    const e = event.*;
    if (state == null or state.*.size != @sizeOf(c.VivaTextState) or !s.canInput()) return invalid;
    const text = span(e.text) orelse return invalid;
    var next = c.VivaTextState{ .size = state.*.size };
    var cells: u32 = 0;
    var n: u32 = 0;
    if (e.kind == c.VIVA_TEXT_EVENT_SET_MARKED) {
        const view = std.unicode.Utf8View.init(text) catch return invalid;
        var it = view.iterator();
        while (it.nextCodepoint()) |cp| {
            n += 1;
            cells += c.ghostty_unicode_codepoint_width(cp);
        }
    }
    // Clear the old composition before dispatching commands or writing input.
    if (s.composing != cells) {
        s.composing = cells;
        s.invalidate();
    }
    var sent = true;
    switch (e.kind) {
        c.VIVA_TEXT_EVENT_SET_MARKED => {
            if (e.marked_start > n or e.marked_end > n) return invalid;
            if (n != 0) {
                const copy = alloc.dupe(u8, text) catch return c.VIVA_ERR_INTERNAL;
                alloc.free(s.marked);
                s.marked = copy;
                next.value = Session.str(copy);
                next.flags = c.VIVA_TEXT_STATE_COMPOSING;
                next.composition_end = n;
                next.selection_start = e.marked_start;
                next.selection_end = e.marked_end;
            }
        },
        c.VIVA_TEXT_EVENT_INSERT => sent = text.len == 0 or s.input(text),
        c.VIVA_TEXT_EVENT_PASTE, c.VIVA_TEXT_EVENT_PASTE_NO_TEXT => sent = paste(s, text),
        c.VIVA_TEXT_EVENT_COMMAND => {
            const code: u32 = switch (e.command) {
                c.VIVA_TEXT_COMMAND_INSERT_NEWLINE, c.VIVA_TEXT_COMMAND_INSERT_LINE_BREAK => c.VIVA_KEYCODE_ENTER,
                c.VIVA_TEXT_COMMAND_INSERT_TAB => c.VIVA_KEYCODE_TAB,
                c.VIVA_TEXT_COMMAND_DELETE_BACKWARD => c.VIVA_KEYCODE_BACKSPACE,
                c.VIVA_TEXT_COMMAND_DELETE_FORWARD => c.VIVA_KEYCODE_DELETE,
                else => return invalid,
            };
            sent = keyInput(s, code, 0, "", "", c.GHOSTTY_KEY_ACTION_PRESS);
        },
        c.VIVA_TEXT_EVENT_UNMARK, c.VIVA_TEXT_EVENT_CANCEL_COMPOSITION => {},
        else => return invalid,
    }
    if (!sent) return c.VIVA_ERR_INTERNAL;
    state.* = next;
    return 0;
}

test "IME owns marked bytes, counts runes separately from cells and clears before commands" {
    const Host = struct {
        fn wake(_: u64) callconv(.c) i32 {
            return 0;
        }
    };
    const s = try std.testing.allocator.create(Session);
    defer std.testing.allocator.destroy(s);
    s.reset(null, 1, 2);
    defer alloc.free(s.marked);
    s.bound = true;
    s.visible = true;
    s.started = true;
    s.wake = Host.wake;
    var bytes = "界面e\u{0301}".*;
    var e = c.VivaTextEvent{ .size = @sizeOf(c.VivaTextEvent), .kind = c.VIVA_TEXT_EVENT_SET_MARKED, .text = Session.str(&bytes), .marked_end = 3 };
    var state = c.VivaTextState{ .size = @sizeOf(c.VivaTextState) };
    try std.testing.expect(onText(1, 2, &e, &state, s) == 0);
    @memset(&bytes, 0);
    try std.testing.expectEqualStrings("界面e\u{0301}", span(state.value).?);
    try std.testing.expect(state.composition_end == 4 and state.selection_end == 3 and s.composing == 5);
    e = .{ .size = @sizeOf(c.VivaTextEvent), .kind = c.VIVA_TEXT_EVENT_COMMAND, .command = 0xffffffff };
    try std.testing.expect(onText(1, 2, &e, &state, s) == c.VIVA_ERR_INVALID_ARG);
    try std.testing.expect(s.composing == 0 and state.composition_end == 4);
}

const Cell = struct { x: u16, y: u32, fx: f32, fy: f32 };

fn cellAt(s: *Session, x: f32, y: f32) Cell {
    const cx = @max(0, @min((x - s.view.origin_x - Session.pad_x) / s.look.cell_w, fl(s.cols) - 0.01));
    const cy = @max(0, @min((y - s.view.origin_y - Session.pad_y) / s.look.cell_h, fl(s.rows_count) - 0.01));
    return .{ .x = @intFromFloat(cx), .y = @intFromFloat(cy), .fx = cx - @floor(cx), .fy = cy - @floor(cy) };
}

fn refAt(s: *Session, at: Cell) ?Ref {
    var ref: Ref = undefined;
    if (c.ghostty_terminal_grid_ref(s.term, .{ .tag = c.GHOSTTY_POINT_TAG_VIEWPORT, .value = .{ .coordinate = .{ .x = at.x, .y = at.y } } }, &ref) != 0) return null;
    var cell: c.GhosttyCell = 0;
    var wide: c.GhosttyCellWide = c.GHOSTTY_CELL_WIDE_NARROW;
    _ = c.ghostty_grid_ref_cell(&ref, &cell);
    _ = c.ghostty_cell_get(cell, c.GHOSTTY_CELL_DATA_WIDE, &wide);
    if (wide == c.GHOSTTY_CELL_WIDE_SPACER_TAIL) ref.x -|= 1;
    return ref;
}

fn screen(s: *Session, ref: Ref) Coord {
    var p: Coord = .{};
    _ = c.ghostty_terminal_point_from_grid_ref(s.term, &ref, c.GHOSTTY_POINT_TAG_SCREEN, &p);
    return p;
}

fn position(s: *Session, ref: Ref) i64 {
    const p = screen(s, ref);
    return @as(i64, p.y) * Session.max_cols + p.x;
}

fn unit(s: *Session, ref: Ref) Selection {
    var found: Selection = undefined;
    if (s.unit == 1) {
        const T = c.GhosttyTerminalSelectWordOptions;
        if (c.ghostty_terminal_select_word(s.term, &T{ .size = @sizeOf(T), .ref = ref }, &found) == 0) return found;
    }
    if (s.unit == 2) {
        const T = c.GhosttyTerminalSelectLineOptions;
        if (c.ghostty_terminal_select_line(s.term, &T{ .size = @sizeOf(T), .ref = ref }, &found) == 0) return found;
    }
    return .{ .start = ref, .end = ref };
}

fn track(s: *Session, i: usize, ref: Ref) void {
    const p = c.GhosttyPoint{ .tag = c.GHOSTTY_POINT_TAG_SCREEN, .value = .{ .coordinate = screen(s, ref) } };
    if (s.anchor[i] != null) {
        _ = c.ghostty_tracked_grid_ref_set(s.anchor[i], s.term, p);
    } else _ = c.ghostty_terminal_grid_ref_track(s.term, p, &s.anchor[i]);
}

fn anchor(s: *Session, i: usize) ?Ref {
    var ref: Ref = undefined;
    const a = s.anchor[i];
    if (!s.anchored or a == null or !c.ghostty_tracked_grid_ref_has_value(a) or c.ghostty_tracked_grid_ref_snapshot(a, &ref) != 0) return null;
    return ref;
}

fn selectTo(s: *Session, ref: Ref) void {
    const first = anchor(s, 0) orelse return;
    const last = anchor(s, 1) orelse return;
    const to = unit(s, ref);
    const back = position(s, ref) < position(s, first);
    const sel = Selection{ .start = if (back) last else first, .end = if (back) to.start else to.end, .rectangle = s.block };
    _ = c.ghostty_terminal_set(s.term, c.GHOSTTY_TERMINAL_OPT_SELECTION, &sel);
}

fn extend(s: *Session, ref: Ref) bool {
    s.unit = 0;
    s.block = false;
    var current: Selection = undefined;
    var ordered: Selection = undefined;
    if (c.ghostty_terminal_get(s.term, c.GHOSTTY_TERMINAL_DATA_SELECTION, &current) == 0 and
        c.ghostty_terminal_selection_ordered(s.term, &current, c.GHOSTTY_SELECTION_ORDER_FORWARD, &ordered) == 0)
    {
        const p = position(s, ref);
        const far = if (p - position(s, ordered.start) < position(s, ordered.end) - p) ordered.end else ordered.start;
        track(s, 0, far);
        track(s, 1, far);
        s.anchored = true;
    }
    if (anchor(s, 0) == null) return false;
    s.dragging = true;
    selectTo(s, ref);
    return true;
}
const Link = struct { owned: []u8, text: []const u8, uri: bool, range: Selection };

fn linked(ref: Ref) bool {
    var cell: c.GhosttyCell = 0;
    var yes = false;
    return c.ghostty_grid_ref_cell(&ref, &cell) == 0 and c.ghostty_cell_get(cell, c.GHOSTTY_CELL_DATA_HAS_HYPERLINK, &yes) == 0 and yes;
}

fn linkAt(s: *Session, ref: Ref, guess: bool) ?Link {
    var n: usize = 0;
    var range = Selection{ .start = ref, .end = ref };
    if (linked(ref) and c.ghostty_grid_ref_hyperlink_uri(&ref, null, 0, &n) == c.GHOSTTY_OUT_OF_SPACE) {
        if (n > Session.max_text) return null;
        const bytes = alloc.alloc(u8, n) catch return null;
        if (c.ghostty_grid_ref_hyperlink_uri(&ref, bytes.ptr, n, &n) != 0 or n > bytes.len) {
            alloc.free(bytes);
            return null;
        }
        var at = ref;
        while (at.x > 0) {
            at.x -= 1;
            if (!linked(at)) break;
            range.start = at;
        }
        at = ref;
        while (at.x + 1 < s.cols) {
            at.x += 1;
            if (!linked(at)) break;
            range.end = at;
        }
        return .{ .owned = bytes, .text = bytes[0..n], .uri = true, .range = range };
    }
    if (!guess) return null;
    const bounds = [_]u32{ 0, ' ', '\t', '"', '\'', '`', '<', '>', '|', 0x2502, 0x3000 };
    const opts = c.GhosttyTerminalSelectWordOptions{ .size = @sizeOf(c.GhosttyTerminalSelectWordOptions), .ref = ref, .boundary_codepoints = &bounds, .boundary_codepoints_len = bounds.len };
    var cell: c.GhosttyCell = 0;
    var has = false;
    if (c.ghostty_grid_ref_cell(&ref, &cell) != 0 or
        c.ghostty_cell_get(cell, c.GHOSTTY_CELL_DATA_HAS_TEXT, &has) != 0 or
        !has or
        c.ghostty_terminal_select_word(s.term, &opts, &range) != 0) return null;
    const bytes = s.text(&range) catch return null;
    var text: []const u8 = bytes;
    const web = std.mem.find(u8, text, "https://") orelse std.mem.find(u8, text, "http://") orelse std.mem.find(u8, text, "file://");
    if (web) |i| {
        text = std.mem.trimEnd(u8, text[i..], ".,;:!?]}*");
        if (std.mem.endsWith(u8, text, ")") and std.mem.findScalar(u8, text, '(') == null) text = text[0 .. text.len - 1];
    }
    if (std.mem.trim(u8, text, " \r\n\t|`'\"<>").len == 0) {
        alloc.free(bytes);
        return null;
    }
    return .{ .owned = bytes, .text = text, .uri = web != null, .range = range };
}

fn hover(s: *Session, e: Pointer, at: Cell) bool {
    if (e.kind != c.VIVA_POINTER_MOVE and e.kind != c.VIVA_POINTER_EXIT) return false;
    const had = s.link;
    const from = s.link_from;
    const to = s.link_to;
    s.link = false;
    if (e.kind == c.VIVA_POINTER_MOVE and !s.bar_hover and !s.dragging and e.modifiers & shift == 0) {
        if (refAt(s, at)) |ref| {
            if (linkAt(s, ref, e.modifiers & primary != 0)) |v| {
                defer alloc.free(v.owned);
                s.link = c.ghostty_terminal_point_from_grid_ref(s.term, &v.range.start, c.GHOSTTY_POINT_TAG_VIEWPORT, &s.link_from) == 0 and
                    c.ghostty_terminal_point_from_grid_ref(s.term, &v.range.end, c.GHOSTTY_POINT_TAG_VIEWPORT, &s.link_to) == 0;
            }
        }
    }
    return had != s.link or (had and (!std.meta.eql(from, s.link_from) or !std.meta.eql(to, s.link_to)));
}

fn tracking(s: *Session) bool {
    var on = false;
    _ = c.ghostty_terminal_get(s.term, c.GHOSTTY_TERMINAL_DATA_MOUSE_TRACKING, &on);
    return on;
}

fn report(s: *Session, action: c.GhosttyMouseAction, button: u32, mods: u32, at: Cell) void {
    const size = c.GhosttyMouseEncoderSize{ .size = @sizeOf(c.GhosttyMouseEncoderSize), .screen_width = s.cols * s.cell_px_w, .screen_height = s.rows_count * s.cell_px_h, .cell_width = s.cell_px_w, .cell_height = s.cell_px_h };
    const pressed = s.mouse_button != 0;
    _ = c.ghostty_mouse_encoder_set_from_terminal(s.mice, s.term);
    _ = c.ghostty_mouse_encoder_set(s.mice, c.GHOSTTY_MOUSE_ENCODER_OPT_SIZE, &size);
    _ = c.ghostty_mouse_encoder_set(s.mice, c.GHOSTTY_MOUSE_ENCODER_OPT_ANY_BUTTON_PRESSED, &pressed);
    _ = c.ghostty_mouse_event_set_action(s.mouse_event, action);
    if (button != 0) {
        _ = c.ghostty_mouse_event_set_button(s.mouse_event, button);
    } else _ = c.ghostty_mouse_event_clear_button(s.mouse_event);
    _ = c.ghostty_mouse_event_set_mods(s.mouse_event, @truncate(mods & ~@as(u32, c.VIVA_MODIFIER_META)));
    _ = c.ghostty_mouse_event_set_position(s.mouse_event, .{ .x = (fl(at.x) + at.fx) * fl(s.cell_px_w), .y = (fl(at.y) + at.fy) * fl(s.cell_px_h) });
    var data: [128]u8 = undefined;
    var n: usize = 0;
    if (c.ghostty_mouse_encoder_encode(s.mice, s.mouse_event, &data, data.len, &n) == 0 and n <= data.len) _ = s.input(data[0..n]);
}

fn mouse(s: *Session, e: Pointer, at: Cell) bool {
    if (s.dragging) return false;
    if (!s.canInput()) {
        s.mouse_button = 0;
        return false;
    }
    switch (e.kind) {
        c.VIVA_POINTER_DOWN => {
            const buttons = [_]u32{ 0, c.GHOSTTY_MOUSE_BUTTON_LEFT, c.GHOSTTY_MOUSE_BUTTON_RIGHT, c.GHOSTTY_MOUSE_BUTTON_MIDDLE };
            if (!tracking(s) or e.modifiers & shift != 0 or e.button >= buttons.len or e.button == 0) return false;
            s.mouse_button = buttons[e.button];
            report(s, c.GHOSTTY_MOUSE_ACTION_PRESS, s.mouse_button, e.modifiers, at);
        },
        c.VIVA_POINTER_MOVE => {
            if (s.mouse_button == 0 and (!s.mode(c.GHOSTTY_MODE_MOUSE_EVENT_ANY) or e.modifiers & shift != 0)) return false;
            report(s, c.GHOSTTY_MOUSE_ACTION_MOTION, s.mouse_button, e.modifiers, at);
        },
        else => {
            const button = s.mouse_button;
            if (button == 0) return false;
            s.mouse_button = 0;
            report(s, c.GHOSTTY_MOUSE_ACTION_RELEASE, button, e.modifiers, at);
        },
    }
    return true;
}

fn barPointer(s: *Session, e: Pointer, changed: *bool) bool {
    const height = fl(s.view.height);
    const width = fl(s.view.width);
    const thumb = paint.barGeometry(s, width, height) orelse {
        changed.* = changed.* or s.bar_dragging or s.bar_hover;
        s.bar_dragging = false;
        s.bar_hover = false;
        return false;
    };
    const x = e.x - s.view.origin_x;
    const y = e.y - s.view.origin_y;
    const on = e.kind != c.VIVA_POINTER_EXIT and x >= width - 10 and x <= width and y >= 0 and y <= height;
    const over = on or s.bar_dragging;
    changed.* = changed.* or over != s.bar_hover;
    s.bar_hover = over;
    if (e.kind == c.VIVA_POINTER_DOWN) {
        if (!on or e.button > c.VIVA_POINTER_BUTTON_PRIMARY) return false;
        const page: isize = @max(1, s.rows_count -| 1);
        if (y < thumb.y) {
            _ = s.scroll(-page);
        } else if (y >= thumb.y + thumb.h) {
            _ = s.scroll(page);
        } else {
            s.bar_dragging = true;
            s.bar_grab = y - thumb.y;
        }
        return true;
    }
    if (!s.bar_dragging) return false;
    const room = height - thumb.h;
    if (e.kind != c.VIVA_POINTER_EXIT and room > 0) {
        const bar = s.scrollbar();
        const to = @max(0, @min(y - s.bar_grab, room));
        const target: isize = @intFromFloat(@round(to / room * fl(bar.total - bar.len)));
        _ = s.scroll(target - @as(isize, @intCast(bar.offset)));
    }
    if (e.kind != c.VIVA_POINTER_MOVE) {
        s.bar_dragging = false;
        s.bar_hover = on;
    }
    return true;
}

fn select(s: *Session, e: Pointer, at: Cell, changed: *bool) bool {
    if (e.kind == c.VIVA_POINTER_DOWN) {
        if (e.button > c.VIVA_POINTER_BUTTON_PRIMARY) return false;
        const ref = refAt(s, at) orelse return false;
        changed.* = true;
        if (e.click_count < 2 and e.modifiers & shift != 0 and extend(s, ref)) return true;
        _ = s.deselect();
        s.unit = if (e.click_count >= 3) 2 else if (e.click_count == 2) 1 else 0;
        s.block = s.unit == 0 and e.modifiers & c.VIVA_MODIFIER_ALT != 0;
        const around = unit(s, ref);
        track(s, 0, around.start);
        track(s, 1, around.end);
        s.anchored = true;
        s.dragging = true;
        if (s.unit != 0) _ = c.ghostty_terminal_set(s.term, c.GHOSTTY_TERMINAL_OPT_SELECTION, &around);
        return true;
    }
    const move = e.kind == c.VIVA_POINTER_MOVE;
    const captured = e.flags & c.VIVA_POINTER_CAPTURED != 0;
    if (!s.dragging) return !move and captured;
    if (move and !captured) return false;
    if (move) {
        const y = e.y - s.view.origin_y;
        if (y < 0) _ = s.scroll(@intFromFloat(@max(-100000, @floor(y / s.look.cell_h))));
        if (y > fl(s.view.height)) _ = s.scroll(@intFromFloat(@min(100000, @ceil((y - fl(s.view.height)) / s.look.cell_h))));
    }
    if (e.kind != c.VIVA_POINTER_EXIT) {
        if (refAt(s, at)) |ref| {
            const moved = if (anchor(s, 0)) |a| a.node != ref.node or a.x != ref.x or a.y != ref.y else false;
            var current: Selection = undefined;
            if (moved or s.unit != 0 or c.ghostty_terminal_get(s.term, c.GHOSTTY_TERMINAL_DATA_SELECTION, &current) == 0) {
                selectTo(s, ref);
                changed.* = true;
            }
        }
    }
    if (!move) s.dragging = false;
    return true;
}

pub fn onPointer(owner: u64, generation: u64, event: [*c]const Pointer, user: ?*anyopaque) callconv(.c) i32 {
    const s = active(owner, generation, event, user) orelse return 0;
    const e = event.*;
    if (!s.visible or s.closing or s.cols == 0 or !std.math.isFinite(e.x) or !std.math.isFinite(e.y)) return 0;
    const on = e.kind != c.VIVA_POINTER_EXIT;
    var changed = on != s.on_surface;
    s.on_surface = on;
    if (barPointer(s, e, &changed)) {
        s.invalidate();
        return 1;
    }
    const at = cellAt(s, e.x, e.y);
    changed = hover(s, e, at) or changed;
    var opened = false;
    if (e.kind == c.VIVA_POINTER_DOWN and e.button == c.VIVA_POINTER_BUTTON_PRIMARY and e.modifiers & primary != 0) {
        if (refAt(s, at)) |ref| {
            if (linkAt(s, ref, true)) |v| {
                defer alloc.free(v.owned);
                @import("look.zig").link(s, v.uri, v.text);
                opened = true;
            }
        }
    }
    const handled = opened or mouse(s, e, at) or select(s, e, at, &changed);
    if (changed) s.invalidate();
    return @intFromBool(handled or (changed and e.kind != c.VIVA_POINTER_DOWN));
}

fn steps(rest: *f32, delta: f32, cell: f32, precise: bool) i32 {
    if (!std.math.isFinite(delta)) return 0;
    const d = if (!precise and delta != 0 and @abs(delta) < cell) std.math.copysign(cell, delta) else delta;
    const total = rest.* + d / cell;
    const n = @trunc(total);
    rest.* = total - n;
    return @intFromFloat(std.math.clamp(n, -100000, 100000));
}

pub fn onScroll(owner: u64, generation: u64, event: [*c]const c.VivaScrollEvent, user: ?*anyopaque) callconv(.c) i32 {
    const s = active(owner, generation, event, user) orelse return 0;
    const e = event.*;
    if (!s.visible or s.closing or s.cols == 0) return 0;
    const precise = e.flags & c.VIVA_SCROLL_PRECISE != 0;
    const h = s.look.cell_h;
    if (tracking(s) and s.canInput() and e.modifiers & shift == 0) {
        const at = cellAt(s, e.x, e.y);
        const y = steps(&s.wheel_y, e.delta_y, h, precise);
        const x = steps(&s.wheel_x, e.delta_x, s.look.cell_w, precise);
        for (0..@min(5, @abs(y))) |_| report(s, c.GHOSTTY_MOUSE_ACTION_PRESS, if (y < 0) c.GHOSTTY_MOUSE_BUTTON_FOUR else c.GHOSTTY_MOUSE_BUTTON_FIVE, e.modifiers, at);
        for (0..@min(5, @abs(x))) |_| report(s, c.GHOSTTY_MOUSE_ACTION_PRESS, if (x < 0) c.GHOSTTY_MOUSE_BUTTON_SIX else c.GHOSTTY_MOUSE_BUTTON_SEVEN, e.modifiers, at);
        return 1;
    }
    if (e.modifiers & primary != 0 and e.modifiers & shift == 0) return 0;
    var delta = e.delta_y;
    if (e.pages != 0 and delta != 0) delta = std.math.copysign(@max(1, @floor(@abs(e.pages) * fl(s.view.height) * 7 / 8 / h)) * h, delta);
    const lines = steps(&s.wheel_y, delta, h, precise);
    if (lines == 0) return 1;
    if (s.alternate()) {
        if (s.mode(c.GHOSTTY_MODE_MOUSE_ALTERNATE_SCROLL)) {
            for (0..@min(5, @abs(lines))) |_| _ = keyInput(s, if (lines < 0) c.VIVA_KEYCODE_UP else c.VIVA_KEYCODE_DOWN, 0, "", "", c.GHOSTTY_KEY_ACTION_PRESS);
        }
        return 1;
    }
    if (s.scroll(lines)) {
        s.link = false;
        s.invalidate();
    }
    return 1;
}

pub fn shape(s: *Session) u32 {
    if (s.bar_dragging or s.bar_hover) return c.VIVA_CURSOR_DEFAULT;
    if (s.link) return c.VIVA_CURSOR_HAND;
    return if (tracking(s)) c.VIVA_CURSOR_DEFAULT else c.VIVA_CURSOR_TEXT;
}

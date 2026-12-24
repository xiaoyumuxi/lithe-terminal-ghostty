//! Synchronous Viva declarations. Child callbacks may borrow local data only
//! for the enclosing call. Config strings are owned by the document arena.
const std = @import("std");
const c = @import("abi");
const Session = @import("session.zig");
const j = @import("json.zig");
const Value = j.Value;
const Str = []const u8;
const str = Session.str;

fn part(s: *Session, key: Str) Value {
    return j.get(s.config.?.value, key);
}

fn word(s: *Session, key: Str) Str {
    return j.string(part(s, key));
}

fn label(s: *Session, key: Str) Str {
    return j.string(j.get(part(s, "labels"), key));
}

fn num(s: *Session, key: Str, name: Str) f64 {
    return j.number(j.get(part(s, key), name));
}

fn tint(s: *Session, key: Str, token: u32) c.VivaColor {
    const a = j.items(j.get(part(s, "colors"), key));
    var rgba: [4]u8 = @splat(0);
    if (a.len == 4) {
        for (a, 0..) |v, i| rgba[i] = @intFromFloat(std.math.clamp(j.number(v), 0, 255));
    }
    return if (rgba[3] == 0) .{ .token = token } else .{ .r = rgba[0], .g = rgba[1], .b = rgba[2], .a = rgba[3], .token = c.VIVA_COLOR_LITERAL };
}

fn tell(s: *Session, key: Str, v: Value) bool {
    var patch = Value{ .object = .empty };
    defer patch.object.deinit(j.alloc);
    patch.object.put(j.alloc, key, v) catch return false;
    const bytes = j.encode(patch) catch return false;
    defer j.alloc.free(bytes);
    return bytes.len <= Session.max_text and s.update.?(s.owner, bytes.ptr, @intCast(bytes.len)) == 0;
}
// A rejected update restores the old value, including absent members. The
// desktop takes a whole group except for scrollback, which is a scalar.

fn change(s: *Session, key: Str, member: ?Str, value: Value) void {
    const doc = &s.config.?;
    const arena = doc.arena.allocator();
    const root = &doc.value.object;
    if (member) |name| {
        const group = root.getOrPutValue(arena, key, .null) catch return;
        const entry = group.value_ptr;
        const old = entry.*;
        if (entry.* != .object) entry.* = .{ .object = .empty };
        const field = entry.object.getOrPutValue(arena, name, .null) catch {
            if (old != .object) entry.* = old;
            if (!group.found_existing) _ = root.orderedRemove(key);
            return;
        };
        const previous = field.value_ptr.*;
        if (field.found_existing and j.same(previous, value)) return;
        field.value_ptr.* = value;
        if (tell(s, key, if (j.eql(key, "scrollback")) value else entry.*)) return;
        if (field.found_existing) field.value_ptr.* = previous else _ = entry.object.orderedRemove(name);
        if (old != .object) {
            entry.object.deinit(arena);
            entry.* = old;
        }
        if (!group.found_existing) _ = root.orderedRemove(key);
    } else {
        const field = root.getOrPutValue(arena, key, .null) catch return;
        if (tell(s, key, value)) {
            field.value_ptr.* = value;
        } else if (!field.found_existing) _ = root.orderedRemove(key);
    }
}

fn setLines(s: *Session, lines: f64) void {
    const low = num(s, "scrollback", "min");
    const high = num(s, "scrollback", "max");
    const n = @trunc(@min(@max(lines, low), if (high > low) high else 1000000));
    s.lines_editing = false;
    s.lines_sync = true;
    if (n != num(s, "scrollback", "value") and @abs(n) <= 1e15) change(s, "scrollback", "value", .{ .integer = @intFromFloat(n) });
}

test "settings preserve unknown members and roll back host rejection" {
    const Host = struct {
        var accept = false;
        var patch: [256]u8 = undefined;
        var len: usize = 0;

        fn update(_: u64, bytes: [*c]const u8, n: u32) callconv(.c) i32 {
            if (n > patch.len) return c.LITHE_TERM_FAILED;
            @memcpy(patch[0..n], bytes[0..n]);
            len = n;
            return if (accept) 0 else c.LITHE_TERM_FAILED;
        }
    };
    const s = try std.testing.allocator.create(Session);
    defer std.testing.allocator.destroy(s);
    s.reset(null, 1, 1);
    s.update = Host.update;
    try std.testing.expectEqual(0, configure(s, "{\"behavior\":{\"unknown\":2.50},\"scrollback\":{\"value\":120,\"max\":1000}}"));
    defer s.config.?.deinit();
    change(s, "behavior", "optionAsMeta", .{ .bool = true });
    try std.testing.expect(!part(s, "behavior").object.contains("optionAsMeta"));
    try std.testing.expectEqualStrings("{\"behavior\":{\"unknown\":2.50,\"optionAsMeta\":true}}", Host.patch[0..Host.len]);
    change(s, "shell", null, .{ .string = "/bin/sh" });
    try std.testing.expect(!s.config.?.value.object.contains("shell"));
    change(s, "font", "lineSpacing", spacingOption(5).value);
    try std.testing.expect(!s.config.?.value.object.contains("font"));
    try std.testing.expectEqualStrings("{\"font\":{\"lineSpacing\":1.5}}", Host.patch[0..Host.len]);
    Host.accept = true;
    change(s, "font", "lineSpacing", spacingOption(10).value);
    try std.testing.expectEqualStrings("{\"font\":{\"lineSpacing\":2}}", Host.patch[0..Host.len]);
    setLines(s, 5000);
    try std.testing.expectEqualStrings("{\"scrollback\":1000}", Host.patch[0..Host.len]);
    try std.testing.expectEqual(1000, num(s, "scrollback", "value"));
    try std.testing.expectEqual(c.LITHE_TERM_INVALID, configure(s, "[]"));
    try std.testing.expectEqual(1000, num(s, "scrollback", "value"));
}

const Option = struct { title: Str, value: Value };

// A chosen value survives the draw call. Keep the decimal text in static
// storage, and send whole numbers without a decimal point as in the C patch.
const spacing_labels = blk: {
    var labels: [21][3]u8 = undefined;
    for (10..31, 0..) |v, i| labels[i] = .{ @intCast('0' + v / 10), '.', @intCast('0' + v % 10) };
    break :blk labels;
};

fn spacingOption(i: usize) Option {
    const title: Str = &spacing_labels[i];
    return .{ .title = title, .value = .{ .number_string = if (title[2] == '0') title[0..1] else title } };
}

const Choice = struct {
    title: Str,
    more: Str = "",
    key: Str,
    member: ?Str = null,
    options: []const Option,
    selected: i32 = -1,
    search: bool = false,
    disabled: bool = false,
};
const Toggle = struct { title: Str, more: Str, key: Str, member: Str, inverted: bool = false };
const Heading = struct { key: u32, title: Str, more: Str };
const Ui = struct {
    s: *Session,
    ctx: c.VivaCtx,
    rc: i32 = 0,
    const Failure = error{Host};

    fn check(u: *Ui, rc: i32) Failure!void {
        if (rc != 0) {
            u.rc = rc;
            return error.Host;
        }
    }

    fn layout(u: *Ui, args: c.VivaLayoutArgs) Failure!void {
        var a = args;
        a.size = @sizeOf(c.VivaLayoutArgs);
        try u.check(c.viva_layout(u.s.call, u.ctx, &a));
    }

    fn style(u: *Ui, args: c.VivaStyleArgs) Failure!void {
        var a = args;
        a.size = @sizeOf(c.VivaStyleArgs);
        try u.check(c.viva_style(u.s.call, u.ctx, &a));
    }

    fn text(u: *Ui, value: Str, size: f32, weight: f32, color: c.VivaColor, wide: bool) Failure!void {
        if (wide) try u.layout(.{ .mask = c.VIVA_LAYOUT_GROW | c.VIVA_LAYOUT_MIN_WIDTH, .grow = 1 });
        const span = str(value);
        const args = c.VivaParagraphArgs{ .size = @sizeOf(c.VivaParagraphArgs), .mask = c.VIVA_TEXT_FONT_SIZE | c.VIVA_TEXT_COLOR | c.VIVA_TEXT_WEIGHT, .text = &span, .font_size = size, .weight = weight, .color = color };
        try u.check(c.viva_paragraph(u.s.call, u.ctx, &args));
    }

    fn name(u: *Ui, value: Str, wide: bool) Failure!void {
        try u.text(value, 12, 0, tint(u.s, "text", c.VIVA_COLOR_FOREGROUND), wide);
    }

    fn tip(u: *Ui, value: Str) Failure!void {
        if (value.len != 0) try u.check(c.viva_tooltip(u.s.call, u.ctx, 0, value.ptr, @intCast(value.len)));
    }

    fn button(u: *Ui, key: u32, value: Str, tooltip: Str) Failure!bool {
        var hit: u32 = 0;
        try u.tip(tooltip);
        try u.check(c.viva_button_variant(u.s.call, u.ctx, key, c.VIVA_BUTTON_GHOST, value.ptr, @intCast(value.len), &hit));
        return hit != 0;
    }

    fn help(u: *Ui, key: u32, title: Str, value: Str) Failure!void {
        if (value.len == 0) return;
        try u.tip(value);
        try u.layout(.{ .width = 22, .height = 22, .mask = c.VIVA_LAYOUT_WIDTH | c.VIVA_LAYOUT_HEIGHT | c.VIVA_LAYOUT_PAD_LEFT | c.VIVA_LAYOUT_PAD_RIGHT | c.VIVA_LAYOUT_SHRINK });
        try u.style(.{ .mask = c.VIVA_STYLE_FOREGROUND, .foreground = tint(u.s, "accent", c.VIVA_COLOR_ACCENT) });
        if (try u.button(key, "ⓘ", "")) u.s.help_open = key;
        if (u.s.help_open != key) return;
        const title_span = str(title);
        const desc = str(value);
        const panel = c.VivaPopoverArgs{ .size = @sizeOf(c.VivaPopoverArgs), .key = key, .anchor_key = key, .flags = c.VIVA_POPOVER_INSTANT, .open = 1, .width = 320, .offset = 4, .title = &title_span, .description = &desc };
        var state: u32 = 0;
        try u.check(c.viva_popover(u.s.call, u.ctx, &panel, &state));
        if (state & c.VIVA_OVERLAY_OPEN == 0) u.s.help_open = 0;
    }
    // Capture by value for the duration of the synchronous children callback.

    fn children(u: *Ui, key: u32, height: f32, gap: f32, comptime body: anytype, data: anytype) Failure!void {
        const Scope = struct {
            s: *Session,
            arg: @TypeOf(data),

            fn run(ctx: c.VivaCtx, user: ?*anyopaque) callconv(.c) i32 {
                const scope: *@This() = @ptrCast(@alignCast(user.?));
                var ui = Ui{ .s = scope.s, .ctx = ctx };
                body(&ui, scope.arg) catch return ui.rc;
                return 0;
            }
        };
        var scope = Scope{ .s = u.s, .arg = data };
        if (height != 0) {
            try u.layout(.{ .mask = c.VIVA_LAYOUT_MIN_HEIGHT | c.VIVA_LAYOUT_ITEMS, .min_height = height, .items = c.VIVA_ALIGN_CENTER });
            try u.check(c.viva_row(u.s.call, u.ctx, key, 0, gap, Scope.run, &scope));
        } else try u.check(c.viva_column(u.s.call, u.ctx, key, 0, gap, Scope.run, &scope));
    }

    fn heading(u: *Ui, h: Heading) Failure!void {
        try u.text(h.title, 12, 0.23, tint(u.s, "muted", c.VIVA_COLOR_MUTED_FOREGROUND), false);
        try u.help(h.key, h.title, h.more);
    }

    fn card(u: *Ui, key: u32, title: Str, more: Str, comptime body: anytype) Failure!void {
        try u.children(key, 22, 4, heading, Heading{ .key = key + 2, .title = title, .more = more });
        try u.layout(.{ .pad_top = 7, .pad_bottom = 7, .pad_left = 14, .pad_right = 14, .items = c.VIVA_ALIGN_STRETCH, .mask = c.VIVA_LAYOUT_SHRINK | c.VIVA_LAYOUT_MIN_WIDTH | c.VIVA_LAYOUT_PAD_TOP | c.VIVA_LAYOUT_PAD_BOTTOM | c.VIVA_LAYOUT_PAD_LEFT | c.VIVA_LAYOUT_PAD_RIGHT | c.VIVA_LAYOUT_ITEMS });
        try u.style(.{ .background = tint(u.s, "card", c.VIVA_COLOR_CARD), .border_color = tint(u.s, "line", c.VIVA_COLOR_BORDER), .border_width = 0.5, .radius = 8, .mask = c.VIVA_STYLE_BACKGROUND | c.VIVA_STYLE_BORDER_COLOR | c.VIVA_STYLE_BORDER_WIDTH | c.VIVA_STYLE_RADIUS });
        try u.children(key + 1, 0, 6, body, {});
    }

    fn choice(u: *Ui, ch: Choice, width: f32) Failure!void {
        const s = u.s;
        var spans: [256]c.VivaStr = undefined;
        const title = str(ch.title);
        for (ch.options, 0..) |opt, i| spans[i] = str(opt.title);
        try u.layout(.{ .mask = c.VIVA_LAYOUT_WIDTH, .width = width });
        const current = if (ch.selected < ch.options.len) ch.selected else -1;
        var args = c.VivaChoiceArgs{ .size = @sizeOf(c.VivaChoiceArgs), .key = 2, .flags = c.VIVA_CHOICE_SET_VALUE, .value = current, .label = &title, .options = &spans, .count = @intCast(ch.options.len), .owner = s.owner, .generation = s.generation };
        if (ch.disabled) args.flags |= c.VIVA_CHOICE_DISABLED;
        var state = c.VivaChoiceState{ .size = @sizeOf(c.VivaChoiceState) };
        try u.check(if (ch.search) c.viva_combobox(s.call, u.ctx, &args, &state) else c.viva_select(s.call, u.ctx, &args, &state));
        if (state.flags & c.VIVA_CHOICE_CHANGED != 0 and
            state.value >= 0 and
            state.value < ch.options.len and
            state.value != current) change(s, ch.key, ch.member, ch.options[@intCast(state.value)].value);
    }

    fn choiceBody(u: *Ui, ch: Choice) Failure!void {
        try u.name(ch.title, ch.more.len == 0);
        if (ch.more.len != 0) {
            try u.help(1, ch.title, ch.more);
            try u.check(c.viva_spacer(u.s.call, u.ctx));
        }
        try u.choice(ch, 200);
    }

    fn choiceRow(u: *Ui, key: u32, ch: Choice) Failure!void {
        try u.children(key, 28, 4, choiceBody, ch);
    }

    fn switchBody(u: *Ui, w: Toggle) Failure!void {
        const s = u.s;
        const title = str(w.title);
        const args = c.VivaChoiceArgs{ .size = @sizeOf(c.VivaChoiceArgs), .key = 1, .flags = c.VIVA_CHOICE_SET_VALUE, .value = @intFromBool((num(s, w.key, w.member) != 0) != w.inverted), .label = &title, .owner = s.owner, .generation = s.generation };
        var state = c.VivaChoiceState{ .size = @sizeOf(c.VivaChoiceState) };
        try u.check(c.viva_switch(s.call, u.ctx, &args, &state));
        if (state.flags & c.VIVA_CHOICE_CHANGED != 0) change(s, w.key, w.member, .{ .bool = (state.flags & c.VIVA_CHOICE_CHECKED != 0) != w.inverted });
        try u.help(2, w.title, w.more);
    }

    fn toggle(u: *Ui, key: u32, comptime title: Str, group: Str, member: Str, inverted: bool) Failure!void {
        try u.children(key, 36, 6, switchBody, Toggle{ .title = label(u.s, title), .more = label(u.s, title ++ "Help"), .key = group, .member = member, .inverted = inverted });
    }

    fn family(u: *Ui, _: void) Failure!void {
        const s = u.s;
        const current = j.string(j.get(part(s, "font"), "family"));
        const missing = word(s, "fontMissingLabel");
        var options: [256]Option = undefined;
        const list = j.items(part(s, "fontFamilies"));
        const count = @min(options.len, list.len);
        var selected: i32 = -1;
        for (list[0..count], 0..) |v, i| {
            const value = j.string(v);
            const hit = v == .string and j.eql(value, current);
            if (hit and selected < 0) selected = @intCast(i);
            options[i] = .{ .title = if (i == 0) word(s, "fontAutoLabel") else if (hit and missing.len != 0) missing else value, .value = .{ .string = value } };
        }
        const loaded = j.number(part(s, "fontsLoaded")) != 0;
        const index = j.number(part(s, "fontPage"));
        const pages = j.number(part(s, "fontPages"));
        const title = label(s, "fontFamily");
        try u.name(title, true);
        const back = loaded and index > 0 and try u.button(1, "‹", label(s, "fontPrevious"));
        try u.choice(.{ .title = title, .key = "font", .member = "family", .options = options[0..count], .selected = selected, .search = true, .disabled = !loaded }, 300);
        const next = loaded and index + 1 < pages and try u.button(3, "›", label(s, "fontNext"));
        if (next != back and @abs(index) < 1e15) _ = tell(s, "fontPage", .{ .integer = @as(i64, @intFromFloat(index)) + @as(i64, if (next) 1 else -1) });
    }

    fn fonts(u: *Ui, _: void) Failure!void {
        const s = u.s;
        try u.children(1, 28, 4, family, {});
        var options: [67]Option = undefined;
        var digits: [67][12]u8 = undefined;
        for (6..73, 0..) |v, i| options[i] = .{ .title = std.fmt.bufPrint(&digits[i], "{d}", .{v}) catch unreachable, .value = .{ .integer = @intCast(v) } };
        const size: i32 = @intFromFloat(std.math.clamp(num(s, "font", "size"), 0, 1000));
        try u.choiceRow(2, .{ .title = label(s, "fontSize"), .key = "font", .member = "size", .options = &options, .selected = size - 6 });
        const weight: i32 = @intFromFloat(std.math.clamp(num(s, "font", "weight"), 0, 1000));
        var selected: i32 = -1;
        var n: usize = 0;
        for (1..10) |i| {
            const step: i32 = @intCast(i * 100);
            var v = if (weight > step - 100 and weight < step) weight else step;
            while (true) : (v = step) {
                if (v == weight) selected = @intCast(n);
                options[n] = .{ .title = std.fmt.bufPrint(&digits[n], "{d}", .{v}) catch unreachable, .value = .{ .integer = v } };
                n += 1;
                if (v == step) break;
            }
        }
        try u.choiceRow(3, .{ .title = label(s, "fontWeight"), .more = label(s, "fontWeightHelp"), .key = "font", .member = "weight", .options = options[0..n], .selected = selected });
        const spacing = num(s, "font", "lineSpacing");
        options[0] = .{ .title = word(s, "fontSpacingAutoLabel"), .value = .{ .integer = 0 } };
        for (0..spacing_labels.len) |i| options[i + 1] = spacingOption(i);
        try u.choiceRow(4, .{ .title = label(s, "fontSpacing"), .key = "font", .member = "lineSpacing", .options = options[0..22], .selected = if (spacing > 0) @as(i32, @intFromFloat(@round(@min(spacing, 1000) * 10))) - 9 else 0 });
        try u.toggle(5, "fontLigatures", "font", "ligatures", false);
    }

    fn cursorRow(u: *Ui, key: u32, title: Str, member: Str, labels: [3]Str, values: [3]Str, default: i32) Failure!void {
        const current = j.string(j.get(part(u.s, "cursor"), member));
        var opts: [3]Option = undefined;
        var selected = default;
        for (values, labels, 0..) |v, l, i| {
            opts[i] = .{ .title = label(u.s, l), .value = .{ .string = v } };
            if (j.eql(v, current)) selected = @intCast(i);
        }
        try u.choiceRow(key, .{ .title = label(u.s, title), .key = "cursor", .member = member, .options = &opts, .selected = selected });
    }

    fn cursor(u: *Ui, _: void) Failure!void {
        try u.cursorRow(1, "cursorShape", "shape", .{ "cursorShapeBlock", "cursorShapeBar", "cursorShapeUnderline" }, .{ "", "bar", "underline" }, 0);
        try u.cursorRow(2, "cursorThickness", "thickness", .{ "cursorThin", "cursorNormal", "cursorThick" }, .{ "thin", "", "thick" }, 1);
    }

    fn lines(u: *Ui, _: void) Failure!void {
        const s = u.s;
        const value = num(s, "scrollback", "value");
        const step = @max(1, num(s, "scrollback", "step"));
        const title = label(s, "scrollbackLines");
        try u.name(title, true);
        if (try u.button(1, "−", label(s, "scrollbackLess"))) setLines(s, value - step);
        try u.layout(.{ .mask = c.VIVA_LAYOUT_WIDTH, .width = 90 });
        var buf: [32]u8 = undefined;
        const n: i64 = @intFromFloat(@round(std.math.clamp(num(s, "scrollback", "value"), -1e15, 1e15)));
        const shown = str(std.fmt.bufPrint(&buf, "{d}", .{n}) catch unreachable);
        const caption = str(title);
        const args = c.VivaTextInputArgs{ .size = @sizeOf(c.VivaTextInputArgs), .key = 2, .label = &caption, .value = if (s.lines_sync) &shown else null, .owner = s.owner, .generation = s.generation };
        var state = c.VivaInputState{ .size = @sizeOf(c.VivaInputState) };
        try u.check(c.viva_text_field(s.call, u.ctx, &args, &state));
        s.lines_sync = false;
        if (state.flags & c.VIVA_INPUT_CHANGED != 0) s.lines_editing = true;
        if (state.flags & c.VIVA_INPUT_SUBMITTED != 0 or (s.lines_editing and state.flags & c.VIVA_INPUT_FOCUSED == 0)) {
            const v = state.value;
            const parsed: f64 = blk: {
                if (v.len == 0 or v.len > 7 or v.data == null) break :blk value;
                var total: u32 = 0;
                for (v.data[0..v.len]) |ch| {
                    if (!std.ascii.isDigit(ch)) break :blk value;
                    total = total * 10 + (ch - '0');
                }
                break :blk @floatFromInt(total);
            };
            setLines(s, parsed);
        }
        if (try u.button(3, "+", label(s, "scrollbackMore"))) setLines(s, value + step);
        if (try u.button(4, label(s, "scrollbackDefault"), "")) setLines(s, num(s, "scrollback", "default"));
    }

    fn scrollback(u: *Ui, _: void) Failure!void {
        try u.children(1, 28, 6, lines, {});
    }

    fn shell(u: *Ui, _: void) Failure!void {
        const s = u.s;
        const current = word(s, "shell");
        const missing = word(s, "shellMissingLabel");
        var opts: [256]Option = undefined;
        opts[0] = .{ .title = word(s, "shellAutoLabel"), .value = .{ .string = "" } };
        var n: usize = 1;
        for (j.items(part(s, "shells"))) |entry| {
            if (n >= opts.len - 1) break;
            if (entry != .object) continue;
            const path = j.string(j.get(entry, "path"));
            const title = j.string(j.get(entry, "label"));
            opts[n] = .{ .title = if (title.len == 0) path else title, .value = .{ .string = path } };
            n += 1;
        }
        var index: usize = 0;
        while (index < n and !j.eql(opts[index].value.string, current)) index += 1;
        if (index == n) {
            opts[n] = .{ .title = if (missing.len != 0) missing else current, .value = .{ .string = current } };
            n += 1;
        }
        try u.choiceRow(1, .{ .title = label(s, "defaultShellLabel"), .key = "shell", .options = opts[0..n], .selected = @intCast(index), .disabled = j.number(part(s, "shellsLoaded")) == 0 });
    }

    fn behavior(u: *Ui, _: void) Failure!void {
        try u.toggle(2, "shellIntegration", "behavior", "disableShellIntegration", true);
        if (j.number(part(u.s, "optionAsMetaOffered")) != 0) try u.toggle(1, "optionAsMeta", "behavior", "optionAsMeta", false);
        if (j.number(part(u.s, "ctrlVOffered")) != 0) try u.toggle(3, "ctrlVPaste", "behavior", "ctrlVSendsToProgram", true);
    }

    fn banner(u: *Ui, _: void) Failure!void {
        try u.text(word(u.s, "title"), 18, 0.23, tint(u.s, "text", c.VIVA_COLOR_FOREGROUND), false);
        try u.text(word(u.s, "badge"), 12, 0, tint(u.s, "muted", c.VIVA_COLOR_MUTED_FOREGROUND), false);
    }

    fn page(u: *Ui) Failure!void {
        const s = u.s;
        try u.children(1, 24, 8, banner, {});
        if (j.items(part(s, "fontFamilies")).len != 0) try u.card(10, label(s, "fontTitle"), label(s, "fontHelp"), fonts);
        try u.card(20, label(s, "cursorTitle"), label(s, "cursorHelp"), cursor);
        try u.card(30, label(s, "scrollbackTitle"), label(s, "scrollbackHelp"), scrollback);
        try u.card(40, label(s, "defaultShellTitle"), label(s, "defaultShellHelp"), shell);
        try u.card(50, label(s, "behaviorTitle"), "", behavior);
    }
};

fn contents(ctx: c.VivaCtx, user: ?*anyopaque) callconv(.c) i32 {
    var u = Ui{ .s = Session.from(user), .ctx = ctx };
    u.page() catch return u.rc;
    return 0;
}

pub fn draw(s: *Session, ctx: c.VivaCtx) i32 {
    if (s.config == null) return 0;
    var u = Ui{ .s = s, .ctx = ctx };
    u.layout(.{ .pad_top = 16, .pad_bottom = 20, .pad_left = 20, .pad_right = 20, .items = c.VIVA_ALIGN_STRETCH, .shrink = 1, .mask = c.VIVA_LAYOUT_PAD_TOP | c.VIVA_LAYOUT_PAD_BOTTOM | c.VIVA_LAYOUT_PAD_LEFT | c.VIVA_LAYOUT_PAD_RIGHT | c.VIVA_LAYOUT_ITEMS | c.VIVA_LAYOUT_SHRINK | c.VIVA_LAYOUT_MIN_HEIGHT }) catch return u.rc;
    const args = c.VivaScrollArgs{ .size = @sizeOf(c.VivaScrollArgs), .key = 1, .flags = c.VIVA_SCROLL_FLAG_SCROLLBARS, .direction = c.VIVA_SCROLL_DIRECTION_VERTICAL, .grow = 1, .gap = 8, .children = contents, .user = s };
    var state = c.VivaScrollState{ .size = @sizeOf(c.VivaScrollState) };
    return c.viva_scroll(s.call, ctx, &args, &state);
}

pub fn configure(s: *Session, bytes: Str) i32 {
    const next = j.parse(bytes) catch return c.LITHE_TERM_INVALID;
    const before = if (s.config != null) num(s, "scrollback", "value") else -1;
    if (s.config) |old| old.deinit();
    s.config = next;
    if (!s.lines_editing or num(s, "scrollback", "value") != before) {
        s.lines_editing = false;
        s.lines_sync = true;
    }
    return 0;
}

//! Only the four negotiated symbols cross the dynamic library boundary.
const std = @import("std");
const c = @import("abi");
const Session = @import("session.zig");
const paint = @import("paint.zig");
const page = @import("settings.zig");
const alloc = @import("json.zig").alloc;
const invalid = c.LITHE_TERM_INVALID;
const gone = c.LITHE_TERM_GONE;
const abi = c.LITHE_TERM_ABI;
const table = c.VivaPlugin{ .major = c.VIVA_ABI_MAJOR, .minor = c.VIVA_ABI_MINOR, .size = @sizeOf(c.VivaPlugin), .build_id = c.VIVA_BUILD_ID, .draw = draw, .stop = stop, .destroy = destroy };
comptime {
    @export(&table, .{ .name = "lithe_native_terminal_viva_v1_2d2aecb2bae0d71a8657feda4a51298832290fc41cacc7e893e793ed0fddfd13" });
}

fn draw(ctx: c.VivaCtx, p: ?*anyopaque) callconv(.c) i32 {
    if (p == null) return c.VIVA_ERR_NOT_ACTIVE;
    const s = Session.from(p);
    if (!s.bound) return c.VIVA_ERR_NOT_ACTIVE;
    return if (s.settings) page.draw(s, ctx) else paint.declare(s, ctx);
}

fn stop(p: ?*anyopaque) callconv(.c) i32 {
    if (p == null) return 0;
    const s = Session.from(p);
    if (s.bound) {
        if (s.settings) {
            if (s.config) |doc| doc.deinit();
        } else s.close();
        s.reset(s.call, s.owner, s.generation);
    }
    return 0;
}

fn destroy(p: ?*anyopaque) callconv(.c) i32 {
    _ = stop(p);
    if (p != null) alloc.destroy(Session.from(p));
    return 0;
}

export fn viva_plugin_open(call: c.VivaCall, word: u64, owner: u64, generation: u64, out: [*c][*c]const c.VivaPlugin, instance: [*c]?*anyopaque) callconv(.c) i32 {
    if (call == null or owner == 0 or out == null or instance == null) return c.VIVA_ERR_INVALID_ARG;
    if (word & 0xffff != c.VIVA_ABI_MAJOR or word >> 16 & 0xffff != c.VIVA_ABI_MINOR or word >> 32 & 0xffff != c.VIVA_BUILD_ID) return c.VIVA_ERR_INCOMPATIBLE;
    const s = alloc.create(Session) catch return c.VIVA_ERR_INTERNAL;
    s.reset(call, owner, generation);
    out.* = &table;
    instance.* = s;
    return 0;
}

fn active(p: ?*anyopaque, settings: bool) ?*Session {
    if (p == null) return null;
    const s = Session.from(p);
    return if (s.bound and s.settings == settings) s else null;
}

fn valid(ptr: anytype) bool {
    return ptr != null and ptr.*.size >= @sizeOf(@TypeOf(ptr.*)) and ptr.*.abi == abi;
}

fn start(p: ?*anyopaque, plan: [*c]const u8, n: u32) callconv(.c) i32 {
    const s = active(p, false) orelse return gone;
    return if (plan != null and n == 2 and std.mem.eql(u8, plan[0..2], "{}")) s.start() else invalid;
}

fn viewport(p: ?*anyopaque, v: [*c]const c.LitheViewportV1) callconv(.c) i32 {
    const s = active(p, false) orelse return gone;
    return if (valid(v)) s.viewport(v) else invalid;
}

fn pump(p: ?*anyopaque, e: u32, budget: u32) callconv(.c) i32 {
    return (active(p, false) orelse return gone).pump(e, budget);
}

fn beginClose(p: ?*anyopaque, _: u32) callconv(.c) i32 {
    return (active(p, false) orelse return gone).beginClose();
}

fn configure(p: ?*anyopaque, bytes: [*c]const u8, n: u32) callconv(.c) i32 {
    const s = active(p, false) orelse return gone;
    return if (bytes != null and n != 0 and n <= Session.max_text) s.configure(bytes[0..n]) else invalid;
}

fn caret(p: ?*anyopaque, out: [*c]c.LitheTerminalCaretV1) callconv(.c) i32 {
    const s = active(p, false) orelse return gone;
    if (!valid(out)) return invalid;
    var box: Session.Box = undefined;
    const rc = paint.caret(s, &box);
    if (rc == 0) {
        out.*.x = box.x;
        out.*.y = box.y;
        out.*.width = box.w;
        out.*.height = box.h;
    }
    return rc;
}

fn copy(p: ?*anyopaque, dst: [*c]u8, cap: u32, n: [*c]u32) callconv(.c) i32 {
    return (active(p, false) orelse return gone).output(true, dst, cap, n);
}

fn snapshot(p: ?*anyopaque, dst: [*c]u8, cap: u32, n: [*c]u32) callconv(.c) i32 {
    return (active(p, false) orelse return gone).output(false, dst, cap, n);
}

fn clear(p: ?*anyopaque) callconv(.c) i32 {
    return (active(p, false) orelse return gone).clear();
}

fn prefill(p: ?*anyopaque, bytes: [*c]const u8, n: u32) callconv(.c) i32 {
    const s = active(p, false) orelse return gone;
    if (s.started or s.closing) return gone;
    if (n > Session.max_text or (n != 0 and bytes == null)) return invalid;
    return s.prefill(if (n == 0) "" else bytes[0..n]);
}
const extras = c.LitheTerminalExtrasV1{ .size = @sizeOf(c.LitheTerminalExtrasV1), .abi = abi, .copy = copy, .clear = clear, .snapshot = snapshot, .prefill = prefill };

export fn lithe_native_terminal_bind_v1(p: ?*anyopaque, h: [*c]const c.LitheTerminalHostV1, cap: u32, out: [*c]c.LitheTerminalPluginV1) callconv(.c) i32 {
    const features: u32 = c.LITHE_TERM_STREAM | c.LITHE_TERM_INTERACTIVE | c.LITHE_TERM_HIDDEN_START | c.LITHE_TERM_RETAINED_TEXT | c.LITHE_TERM_CLEAR | c.LITHE_TERM_COPY;
    if (p == null or !valid(h) or out == null or cap < @sizeOf(c.LitheTerminalPluginV1)) return invalid;
    const s = Session.from(p);
    const host = h.*;
    if (s.bound or
        host.binding != s.owner or
        host.wake == null or
        host.emit == null or
        host.selection == null or
        host.selection_len == 0 or
        host.selection_len > Session.max_text or
        host.surface != null or
        !valid(host.stream)) return invalid;
    const stream = host.stream.*;
    if (stream.read == null or stream.write == null or stream.resize == null) return invalid;
    if (host.required & ~(features & host.allowed) != 0 or !@import("look.zig").matches(host.selection[0..host.selection_len])) return c.LITHE_TERM_UNSUPPORTED;
    s.stream = stream;
    s.wake = host.wake;
    s.emit = host.emit;
    s.open() catch {
        s.reset(s.call, s.owner, s.generation);
        return c.LITHE_TERM_FAILED;
    };
    s.bound = true;
    out.* = .{ .size = @sizeOf(c.LitheTerminalPluginV1), .abi = abi, .features = features, .start = start, .viewport = viewport, .pump = pump, .begin_close = beginClose, .extras = &extras, .configure = configure, .caret = caret };
    return 0;
}

fn configureSettings(p: ?*anyopaque, bytes: [*c]const u8, n: u32) callconv(.c) i32 {
    const s = active(p, true) orelse return gone;
    return if (bytes != null and n != 0 and n <= Session.max_text) page.configure(s, bytes[0..n]) else invalid;
}

export fn lithe_native_terminal_settings_bind_v1(p: ?*anyopaque, h: [*c]const c.LitheTerminalSettingsHostV1, cap: u32, out: [*c]c.LitheTerminalSettingsPluginV1) callconv(.c) i32 {
    if (p == null or !valid(h) or out == null or cap < @sizeOf(c.LitheTerminalSettingsPluginV1)) return invalid;
    const s = Session.from(p);
    if (s.bound or h.*.binding != s.owner or h.*.update == null) return invalid;
    s.update = h.*.update;
    s.bound = true;
    s.settings = true;
    out.* = .{ .size = @sizeOf(c.LitheTerminalSettingsPluginV1), .abi = abi, .configure = configureSettings };
    return 0;
}

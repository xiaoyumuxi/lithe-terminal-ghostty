//! Host JSON is borrowed for one call. A parsed document owns all strings,
//! including unescaped keys. Keep original number spellings in settings patches.
const std = @import("std");
pub const alloc = std.heap.c_allocator;
pub const Value = std.json.Value;
pub const Doc = std.json.Parsed(Value);

pub fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

pub fn parse(bytes: []const u8) !Doc {
    var scanner = std.json.Scanner.initCompleteInput(alloc, bytes);
    defer scanner.deinit();
    var depth: usize = 0;
    while (true) switch (try scanner.next()) {
        .object_begin, .array_begin => {
            depth += 1;
            if (depth > 64) return error.TooDeep;
        },
        .object_end, .array_end => depth -= 1,
        .end_of_document => break,
        else => {},
    };
    const doc = try std.json.parseFromSlice(Value, alloc, bytes, .{ .allocate = .alloc_always, .duplicate_field_behavior = .use_last, .parse_numbers = false });
    errdefer doc.deinit();
    if (doc.value != .object) return error.ExpectedObject;
    return doc;
}

pub fn get(v: Value, key: []const u8) Value {
    return if (v == .object) v.object.get(key) orelse .null else .null;
}

pub fn string(v: Value) []const u8 {
    // The host-facing accessors historically read NUL-terminated strings.
    return if (v == .string) std.mem.sliceTo(v.string, 0) else "";
}

pub fn items(v: Value) []const Value {
    return if (v == .array) v.array.items else &.{};
}

pub fn numeric(v: Value) bool {
    return v == .float or v == .integer or v == .number_string;
}

pub fn number(v: Value) f64 {
    return switch (v) {
        .integer => |n| @floatFromInt(n),
        .float => |n| n,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch 0,
        .bool => |b| if (b) 1 else 0,
        else => 0,
    };
}

pub fn same(a: Value, b: Value) bool {
    if (numeric(a) and numeric(b)) return number(a) == number(b);
    return switch (a) {
        .string => b == .string and eql(string(a), string(b)),
        .bool => |v| b == .bool and b.bool == v,
        .null => b == .null,
        else => false,
    };
}

pub fn encode(value: anytype) ![]u8 {
    return std.json.Stringify.valueAlloc(alloc, value, .{});
}

test "host values outlive the borrowed buffer and preserve number lexemes" {
    var buf = "{\"a\":1,\"a\":2.50,\"label\":\"abc\"}".*;
    const doc = try parse(&buf);
    defer doc.deinit();
    @memset(&buf, 0);
    try std.testing.expectEqualStrings("abc", string(get(doc.value, "label")));
    try std.testing.expectEqualStrings("2.50", get(doc.value, "a").number_string);
}

test "escaped NUL terminates host strings for reads and comparisons" {
    const doc = try parse("{\"label\":\"bar\\u0000suffix\"}");
    defer doc.deinit();
    const value = get(doc.value, "label");
    try std.testing.expectEqualStrings("bar", string(value));
    try std.testing.expect(same(value, .{ .string = "bar" }));
}

test "reject excessive nesting, malformed UTF-8 and non-objects" {
    const nested: [65]u8 = @splat('[');
    try std.testing.expectError(error.TooDeep, parse(&nested));
    try std.testing.expectError(error.ExpectedObject, parse("[]"));
    if (parse("{\"x\":\"\xff\"}")) |d| {
        d.deinit();
        return error.InvalidAccepted;
    } else |_| {}
}

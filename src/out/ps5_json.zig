//! 模拟 Windows PowerShell 5.1 的 ConvertTo-Json 输出格式。
//!
//! core.ps1 的 set_config / add_alias 用 ConvertTo-Json 写 config.json：
//! 4 空格缩进、冒号后两个空格、嵌套对象的缩进从「开括号所在列」起算，
//! 还会把 < > & 转义成 \u003c 之类的形式。这里逐字节对齐它，
//! 这样 scoop-fast 改配置后文件格式与原生一致。
const std = @import("std");
const json = @import("json.zig");

/// 写一个 JSON 值。col 表示当前行已经写出的列数（容器用它的位置作为缩进基准）。
pub fn writeValue(w: *std.Io.Writer, value: std.json.Value, col: usize) anyerror!void {
    switch (value) {
        .null => try w.writeAll("null"),
        .bool => |b| try w.writeAll(if (b) "true" else "false"),
        .integer => |i| try w.print("{d}", .{i}),
        .float => |f| try w.print("{d}", .{f}),
        .number_string => |s| try w.writeAll(s),
        .string => |s| try writePsString(w, s),
        .array => |arr| try writeArray(w, arr.items, col),
        .object => |obj| try writeObject(w, obj, col),
    }
}

/// 写对象：空容器的换行怪癖也照 PowerShell 5.1 复刻。
fn writeObject(w: *std.Io.Writer, obj: std.json.ObjectMap, col: usize) anyerror!void {
    try w.writeByte('{');
    if (obj.count() == 0) {
        try w.writeAll("\r\n\r\n");
        try writeIndent(w, col);
        try w.writeByte('}');
        return;
    }
    try w.writeAll("\r\n");
    var it = obj.iterator();
    var i: usize = 0;
    const total = obj.count();
    while (it.next()) |entry| {
        const indent = col + 4;
        try writeIndent(w, indent);
        try writePsString(w, entry.key_ptr.*);
        try w.writeAll(":  ");
        // 值所在的列 = 缩进 + "key"（含引号）+ ":  "（3 字符）
        const vcol = indent + entry.key_ptr.*.len + 2 + 3;
        try writeValue(w, entry.value_ptr.*, vcol);
        if (i + 1 < total) try w.writeByte(',');
        try w.writeAll("\r\n");
        i += 1;
    }
    try writeIndent(w, col);
    try w.writeByte('}');
}

/// 写数组。与对象一样，空数组也有多余的空行。
fn writeArray(w: *std.Io.Writer, items: []const std.json.Value, col: usize) anyerror!void {
    try w.writeByte('[');
    if (items.len == 0) {
        try w.writeAll("\r\n\r\n");
        try writeIndent(w, col);
        try w.writeByte(']');
        return;
    }
    try w.writeAll("\r\n");
    for (items, 0..) |item, i| {
        const indent = col + 4;
        try writeIndent(w, indent);
        try writeValue(w, item, indent);
        if (i + 1 < items.len) try w.writeByte(',');
        try w.writeAll("\r\n");
    }
    try writeIndent(w, col);
    try w.writeByte(']');
}

/// 写缩进。
fn writeIndent(w: *std.Io.Writer, n: usize) !void {
    var i: usize = 0;
    while (i < n) : (i += 1) try w.writeByte(' ');
}

/// 写字符串，对齐 PowerShell 5.1 的转义习惯（< > & 也走 \u00xx，非 ASCII 原样输出）。
fn writePsString(w: *std.Io.Writer, s: []const u8) !void {
    try w.writeByte('"');
    for (s) |c| {
        switch (c) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            8 => try w.writeAll("\\b"),
            12 => try w.writeAll("\\f"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            '<' => try w.writeAll("\\u003c"),
            '>' => try w.writeAll("\\u003e"),
            '&' => try w.writeAll("\\u0026"),
            0...7, 11, 14...31 => try w.print("\\u{x:0>4}", .{c}),
            else => try w.writeByte(c),
        }
    }
    try w.writeByte('"');
}

/// 把 std.json.Value 压成紧凑 JSON（给命令信封的 items 用）。
pub fn writeCompact(w: *std.Io.Writer, value: std.json.Value) anyerror!void {
    switch (value) {
        .null => try w.writeAll("null"),
        .bool => |b| try w.writeAll(if (b) "true" else "false"),
        .integer => |i| try w.print("{d}", .{i}),
        .float => |f| try w.print("{d}", .{f}),
        .number_string => |s| try w.writeAll(s),
        .string => |s| try json.writeJsonString(w, s),
        .array => |arr| {
            try w.writeByte('[');
            for (arr.items, 0..) |item, i| {
                if (i > 0) try w.writeByte(',');
                try writeCompact(w, item);
            }
            try w.writeByte(']');
        },
        .object => |obj| {
            try w.writeByte('{');
            var it = obj.iterator();
            var i: usize = 0;
            while (it.next()) |entry| {
                if (i > 0) try w.writeByte(',');
                try json.writeJsonString(w, entry.key_ptr.*);
                try w.writeByte(':');
                try writeCompact(w, entry.value_ptr.*);
                i += 1;
            }
            try w.writeByte('}');
        },
    }
}

// ===== 单元测试 =====
const testing = std.testing;
test "对象缩进对齐 PS 5.1" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const v = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), "{\"alias\":{\"a\":\"x\"},\"n\":true}", .{});
    var buf: [512]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try writeValue(&w, v, 0);
    const expect = "{\r\n    \"alias\":  {\r\n                  \"a\":  \"x\"\r\n              },\r\n    \"n\":  true\r\n}";
    try testing.expectEqualStrings(expect, w.buffered());
}
test "字符串转义" {
    var buf: [128]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try writePsString(&w, "a<b&c");
    try testing.expectEqualStrings("\"a\\u003cb\\u0026c\"", w.buffered());
}

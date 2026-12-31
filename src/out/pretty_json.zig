//! 4 空格缩进的 JSON 美化输出，对齐 scoop 的 ConvertToPrettyJson。
//!
//! 与原生实现的唯一差别：DateTime 统一输出成 "\/Date(ms)\/" 字符串，
//! 不复刻 .NET 的文化相关格式（原生会输出「2026年12月13日, 星期日 ...」）。
//! scoop import 只读 Name/Source/Version/Info，因此往返不受影响。

const std = @import("std");
const json = @import("json.zig");

/// 写一个 std.json.Value，indent 为当前缩进层级。
pub fn writeValue(w: *std.Io.Writer, value: std.json.Value, indent: usize) !void {
    switch (value) {
        .null => try w.writeAll("null"),
        .bool => |b| try w.writeAll(if (b) "true" else "false"),
        .integer => |i| try w.print("{d}", .{i}),
        .float => |f| try w.print("{d}", .{f}),
        .number_string => |s| try w.writeAll(s),
        .string => |s| try json.writeJsonString(w, s),
        .array => |arr| {
            if (arr.items.len == 0) {
                try w.writeAll("[]");
                return;
            }
            try w.writeAll("[\r\n");
            for (arr.items, 0..) |item, i| {
                try writeIndent(w, indent + 1);
                try writeValue(w, item, indent + 1);
                if (i + 1 < arr.items.len) try w.writeAll(",");
                try w.writeAll("\r\n");
            }
            try writeIndent(w, indent);
            try w.writeAll("]");
        },
        .object => |obj| {
            if (obj.count() == 0) {
                try w.writeAll("{}");
                return;
            }
            try w.writeAll("{\r\n");
            var it = obj.iterator();
            var i: usize = 0;
            const total = obj.count();
            while (it.next()) |entry| {
                try writeIndent(w, indent + 1);
                try json.writeJsonString(w, entry.key_ptr.*);
                try w.writeAll(": ");
                try writeValue(w, entry.value_ptr.*, indent + 1);
                if (i + 1 < total) try w.writeAll(",");
                try w.writeAll("\r\n");
                i += 1;
            }
            try writeIndent(w, indent);
            try w.writeAll("}");
        },
    }
}

/// 写缩进。
fn writeIndent(w: *std.Io.Writer, level: usize) !void {
    var i: usize = 0;
    while (i < level) : (i += 1) try w.writeAll("    ");
}

// ===== 单元测试 =====

const testing = std.testing;

test "空对象与空数组" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const v = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), "{\"a\":[],\"b\":{}}", .{});

    var buf: [128]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try writeValue(&w, v, 0);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "\"a\": []") != null);
}

test "嵌套缩进" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const v = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), "{\"a\":[1,2]}", .{});

    var buf: [256]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try writeValue(&w, v, 0);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "       1,") != null);
}

/// 对齐 lib/json.ps1 的 normalize_values：对象递归；字符串按行拆分（多行转数组）；
/// 单元素数组展开（元素本身是数组时保留）；数组里的对象不递归。
pub fn normalize(allocator: std.mem.Allocator, value: std.json.Value) anyerror!std.json.Value {
    return switch (value) {
        .object => |obj| blk: {
            var out: std.json.ObjectMap = .{};
            var it = obj.iterator();
            while (it.next()) |entry| {
                const v = try normalizeProperty(allocator, entry.value_ptr.*);
                try out.put(allocator, entry.key_ptr.*, v);
            }
            break :blk .{ .object = out };
        },
        else => value,
    };
}

/// 处理单个属性值：嵌套对象递归、字符串拆行、数组展平。
fn normalizeProperty(allocator: std.mem.Allocator, value: std.json.Value) anyerror!std.json.Value {
    if (value == .object) return try normalize(allocator, value);
    if (value == .string) {
        var parts = try splitLinesTrimmed(allocator, value.string);
        if (parts.items.len > 1) return .{ .array = parts };
        parts.deinit(); // 单行时释放临时数组，保留原字符串
        return value;
    }
    if (value == .array) {
        const items = value.array.items;
        if (items.len == 1) {
            if (items[0] == .array) return value;
            return items[0];
        }
        if (items.len > 1) {
            var arr = std.array_list.Managed(std.json.Value).init(allocator);
            for (items) |el| {
                if (el == .array and el.array.items.len == 1) {
                    try arr.append(el.array.items[0]);
                } else {
                    try arr.append(el);
                }
            }
            return .{ .array = arr };
        }
        return value;
    }
    return value;
}

/// 按 \r?\n 拆行并 trim 每行，返回 std.json.Value 数组的底层 array list。
fn splitLinesTrimmed(allocator: std.mem.Allocator, s: []const u8) !std.json.Array {
    var arr = std.array_list.Managed(std.json.Value).init(allocator);
    var it = std.mem.splitScalar(u8, s, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        const trimmed = std.mem.trim(u8, line, " \t\r\n");
        try arr.append(.{ .string = trimmed });
    }
    return arr;
}

/// 按 ConvertToPrettyJson 的流程输出：先 normalize，再按 4 空格格式写。
pub fn writePretty(allocator: std.mem.Allocator, w: *std.Io.Writer, value: std.json.Value) !void {
    const normalized = try normalize(allocator, value);
    try writeValue(w, normalized, 0);
}

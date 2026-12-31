//! JSON 信封：把命令结果序列化成 PowerShell hook 能直接还原成对象的形状。
//!
//! 信封格式：
//!   { "ok": true, "typename": "ScoopApps",
//!     "preamble": [{"text":"...","color":"none"}],
//!     "items": [ {...} ] }
//!
//! ok=false 时携带 reason，hook 会静默回退到原生 scoop，保证不破坏用户。

const std = @import("std");

/// 输出颜色，对齐 PowerShell 的 -ForegroundColor。
pub const Color = enum {
    none,
    red,
    darkred,
    yellow,
    darkyellow,
    gray,
    darkgray,
    green,
    darkgreen,
    cyan,

    pub fn name(self: Color) []const u8 {
        return @tagName(self);
    }
};

/// 前置提示行（对应 Write-Host）。
pub const PreambleLine = struct {
    text: []const u8,
    color: Color = .none,
    no_newline: bool = false,
};

/// 写一个成功信封。items_json 已是序列化好的 JSON 数组文本。
pub fn writeSuccess(
    writer: *std.Io.Writer,
    typename: ?[]const u8,
    preamble: []const PreambleLine,
    items_json: []const u8,
) !void {
    return writeSuccessExit(writer, typename, preamble, items_json, 0);
}

/// 带退出码的成功信封（hook 会把退出码同步到 $LASTEXITCODE）。
pub fn writeSuccessExit(
    writer: *std.Io.Writer,
    typename: ?[]const u8,
    preamble: []const PreambleLine,
    items_json: []const u8,
    exit_code: u8,
) !void {
    try writer.writeAll("{\"ok\":true");
    if (typename) |t| {
        try writer.writeAll(",\"typename\":");
        try writeJsonString(writer, t);
    }
    if (exit_code != 0) try writer.print(",\"exitCode\":{d}", .{exit_code});
    try writer.writeAll(",\"preamble\":[");
    for (preamble, 0..) |line, i| {
        if (i > 0) try writer.writeAll(",");
        try writer.writeAll("{\"text\":");
        try writeJsonString(writer, line.text);
        try writer.writeAll(",\"color\":");
        try writeJsonString(writer, line.color.name());
        if (line.no_newline) try writer.writeAll(",\"noNewline\":true");
        try writer.writeAll("}");
    }
    try writer.writeAll("],\"items\":");
    try writer.writeAll(items_json);
    try writer.writeAll("}\n");
}

/// 写一个纯文本信封，用于 which 这类只输出一行的命令。
pub fn writeText(writer: *std.Io.Writer, text: []const u8) !void {
    try writer.writeAll("{\"ok\":true,\"text\":");
    try writeJsonString(writer, text);
    try writer.writeAll("}\n");
}

/// 写一个失败信封，触发 hook 回退。
pub fn writeFailure(writer: *std.Io.Writer, reason: []const u8) !void {
    try writer.writeAll("{\"ok\":false,\"reason\":");
    try writeJsonString(writer, reason);
    try writer.writeAll("}\n");
}

/// 写 JSON 字符串，转义控制字符与非 ASCII（保守做法，PS 侧无编码歧义）。
pub fn writeJsonString(writer: *std.Io.Writer, s: []const u8) !void {
    try writer.writeByte('"');
    for (s) |c| {
        switch (c) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            0...8, 11, 12, 14...31 => try writer.print("\\u{x:0>4}", .{c}),
            else => try writer.writeByte(c),
        }
    }
    try writer.writeByte('"');
}

// ===== 单元测试 =====

const testing = std.testing;

test "转义引号与反斜杠" {
    var buf: [256]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try writeJsonString(&w, "a\"b\\c");
    try testing.expectEqualStrings("\"a\\\"b\\\\c\"", w.buffered());
}

test "转义换行" {
    var buf: [64]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try writeJsonString(&w, "a\nb");
    try testing.expectEqualStrings("\"a\\nb\"", w.buffered());
}

test "失败信封" {
    var buf: [256]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try writeFailure(&w, "not supported");
    try testing.expectEqualStrings("{\"ok\":false,\"reason\":\"not supported\"}\n", w.buffered());
}

test "成功信封" {
    var buf: [512]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try writeSuccess(&w, "ScoopApps", &[_]PreambleLine{.{ .text = "Installed apps:" }}, "[]");
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "\"ok\":true") != null);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "\"typename\":\"ScoopApps\"") != null);
}

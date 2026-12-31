//! 直接输出命令用的控制台打印，对齐 lib/core.ps1 的 info/warn/error/success/abort。
//!
//! 只有 stdout 真的是控制台时才加 ANSI 颜色；被管道/重定向时只输出纯文本，
//! 这样脚本抓输出做对比不会混入转义序列。
const std = @import("std");
const win32 = @import("win32.zig");

/// 与 PowerShell 控制台颜色近似对应的 ANSI 码。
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
    magenta,

    /// 取颜色对应的 ANSI SGR 参数。
    fn code(self: Color) ?[]const u8 {
        return switch (self) {
            .none => null,
            .red => "91",
            .darkred => "31",
            .yellow => "93",
            .darkyellow => "33",
            .gray => "37",
            .darkgray => "90",
            .green => "92",
            .darkgreen => "32",
            .cyan => "36",
            .magenta => "35",
        };
    }
};

/// 是否使用颜色（首次调用时探测并开启 VT）。
pub fn useColor() bool {
    const S = struct {
        var checked: bool = false;
        var enabled: bool = false;
    };
    if (!S.checked) {
        S.enabled = win32.stdoutIsConsole();
        S.checked = true;
    }
    return S.enabled;
}

/// 带颜色写一行（自动补换行）。colors 为 null 时不做颜色探测。
pub fn writeLine(w: *std.Io.Writer, color: Color, enabled: bool, text: []const u8) !void {
    if (enabled) {
        if (color.code()) |c| try w.print("\x1b[{s}m", .{c});
    }
    try w.writeAll(text);
    if (enabled) {
        if (color.code() != null) try w.writeAll("\x1b[0m");
    }
    try w.writeAll("\r\n");
}

/// 只写文字不换行（对齐 Write-Host -NoNewline）。
pub fn writeText(w: *std.Io.Writer, color: Color, enabled: bool, text: []const u8) !void {
    if (enabled) {
        if (color.code()) |c| try w.print("\x1b[{s}m", .{c});
    }
    try w.writeAll(text);
    if (enabled) {
        if (color.code() != null) try w.writeAll("\x1b[0m");
    }
}

/// 输出 WARN 行（深黄）。
pub fn warn(w: *std.Io.Writer, comptime fmt: []const u8, args: anytype) !void {
    var buf: [4096]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, fmt, args) catch |e| switch (e) {
        error.NoSpaceLeft => blk: {
            // 超长消息降级截断，避免直接失败
            break :blk buf[0..];
        },
    };
    if (useColor()) {
        try writeText(w, .darkyellow, true, "WARN  ");
        try writeLine(w, .darkyellow, true, msg);
    } else {
        try w.print("WARN  {s}\r\n", .{msg});
    }
}

/// 输出 INFO 行（深灰）。
pub fn info(w: *std.Io.Writer, comptime fmt: []const u8, args: anytype) !void {
    var buf: [4096]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, fmt, args) catch buf[0..];
    if (useColor()) {
        try writeText(w, .darkgray, true, "INFO  ");
        try writeLine(w, .darkgray, true, msg);
    } else {
        try w.print("INFO  {s}\r\n", .{msg});
    }
}

/// 输出 ERROR 行（深红，不换行风格由调用方决定是否加换行）。
pub fn err(w: *std.Io.Writer, comptime fmt: []const u8, args: anytype) !void {
    var buf: [4096]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, fmt, args) catch buf[0..];
    if (useColor()) {
        try writeText(w, .darkred, true, "ERROR ");
        try writeLine(w, .darkred, true, msg);
    } else {
        try w.print("ERROR {s}\r\n", .{msg});
    }
}

/// 输出成功行（深绿）。
pub fn success(w: *std.Io.Writer, comptime fmt: []const u8, args: anytype) !void {
    var buf: [4096]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, fmt, args) catch buf[0..];
    try writeLine(w, .darkgreen, useColor(), msg);
}

/// 输出红色 abort 消息（调用方随后返回 1 退出码）。
pub fn abort(w: *std.Io.Writer, comptime fmt: []const u8, args: anytype) !void {
    var buf: [4096]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, fmt, args) catch buf[0..];
    try writeLine(w, .red, useColor(), msg);
}

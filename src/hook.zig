//! PowerShell 集成钩子：把 src/hook/scoop.ps1 原样输出。
//!
//! 用 @embedFile 而不是内联字符串，避免 Zig 与 PowerShell 的双重转义。

const std = @import("std");

/// 钩子脚本内容，编译期嵌入。
pub const script = @embedFile("hook/scoop.ps1");

/// 把 hook 文本写到 writer。
pub fn write(writer: *std.Io.Writer) !void {
    try writer.writeAll(script);
}

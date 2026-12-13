//! PowerShell 集成钩子：把同目录的 hook.ps1 原样输出。
//!
//! 用 @embedFile 而不是内联字符串，避免 Zig 与 PowerShell 的双重转义：
//! PowerShell 里满是 $、{}、反引号，写成 Zig 字符串要逐个转义，
//! 改一行就得重新数反斜杠。独立 .ps1 文件还能直接被编辑器按 PowerShell 高亮。

const std = @import("std");

/// 钩子脚本内容，编译期嵌入（与 hook.zig 同目录）。
pub const script = @embedFile("hook.ps1");

/// 把 hook 文本写到 writer。
pub fn write(writer: *std.Io.Writer) !void {
    try writer.writeAll(script);
}

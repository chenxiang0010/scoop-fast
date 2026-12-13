//! 文件大小格式化，对齐 lib/core.ps1 的 filesize。
//!
//! 注意 PowerShell 的 {0:n1} 是千分位 + 1 位小数，且用 -gt 而非 -ge。

const std = @import("std");

/// 把字节数格式化成 "1.2 GB" / "3.4 MB" / "5.6 KB" / "789 B"。
/// 调用方负责释放。
pub fn format(allocator: std.mem.Allocator, length: u64) ![]u8 {
    const gb: f64 = 1024.0 * 1024.0 * 1024.0;
    const mb: f64 = 1024.0 * 1024.0;
    const kb: f64 = 1024.0;
    const len: f64 = @floatFromInt(length);

    if (len > gb) return try oneDecimal(allocator, len / gb, "GB");
    if (len > mb) return try oneDecimal(allocator, len / mb, "MB");
    if (len > kb) return try oneDecimal(allocator, len / kb, "KB");
    return try std.fmt.allocPrint(allocator, "{d} B", .{length});
}

/// 一位小数 + 千分位分隔，对齐 {0:n1}。
fn oneDecimal(allocator: std.mem.Allocator, value: f64, unit: []const u8) ![]u8 {
    const rounded = @round(value * 10.0) / 10.0;
    const int_part: u64 = @intFromFloat(@floor(rounded));
    const frac: u64 = @intFromFloat(@round((rounded - @floor(rounded)) * 10.0));

    var int_buf = std.array_list.Managed(u8).init(allocator);
    defer int_buf.deinit();
    var digits: [24]u8 = undefined;
    const s = try std.fmt.bufPrint(&digits, "{d}", .{int_part});
    for (s, 0..) |c, i| {
        if (i > 0 and (s.len - i) % 3 == 0) try int_buf.append(',');
        try int_buf.append(c);
    }
    return std.fmt.allocPrint(allocator, "{s}.{d} {s}", .{ int_buf.items, frac, unit });
}

// ===== 单元测试 =====

const testing = std.testing;

test "小于 1KB 输出字节" {
    const s = try format(testing.allocator, 789);
    defer testing.allocator.free(s);
    try testing.expectEqualStrings("789 B", s);
}

test "KB 与千分位" {
    // 1000 KB 仍在 KB 分支（< 1MB），验证千分位分隔
    const s = try format(testing.allocator, 1000 * 1024);
    defer testing.allocator.free(s);
    try testing.expectEqualStrings("1,000.0 KB", s);
}

test "MB" {
    const s = try format(testing.allocator, 5 * 1024 * 1024 + 512 * 1024);
    defer testing.allocator.free(s);
    try testing.expectEqualStrings("5.5 MB", s);
}

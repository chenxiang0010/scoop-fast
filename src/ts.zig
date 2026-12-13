//! 时间戳处理：把 i96 纳秒转成 JSON 可安全表示的形式。
//!
//! JSON 数字在 PowerShell 里会变成 Double，超过 2^53 会丢精度。
//! 所以这里输出 ISO-8601 UTC 字符串，PS 的 ConvertFrom-Json 会自动转成 [datetime]。
//! 小数位用 7 位（100ns tick），与 .NET DateTime 的精度对齐。

const std = @import("std");

/// 纳秒时间戳是否可用（0 表示未取到）。
pub fn valid(ns: i96) bool {
    return ns > 0;
}

/// 转成 Unix 毫秒。用于排序与比较。
pub fn toMillis(ns: i96) i64 {
    return @intCast(@divTrunc(ns, std.time.ns_per_ms));
}

/// 写 ISO-8601 UTC 字符串（yyyy-MM-ddTHH:mm:ss.fffffffZ），null 时写 null。
pub fn writeIso(w: *std.Io.Writer, ns: ?i96) !void {
    const v = ns orelse {
        try w.writeAll("null");
        return;
    };
    if (!valid(v)) {
        try w.writeAll("null");
        return;
    }

    const secs: i64 = @intCast(@divTrunc(v, std.time.ns_per_s));
    // 取 100ns tick（7 位小数）
    const ticks: i64 = @intCast(@divTrunc(@mod(v, std.time.ns_per_s), 100));

    const es = std.time.epoch.EpochSeconds{ .secs = @intCast(secs) };
    const epoch_day = es.getEpochDay();
    const day_secs = es.getDaySeconds();
    const year_day = epoch_day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();

    try w.writeByte('"');
    try w.print("{d}-", .{year_day.year});
    try writePad(w, month_day.month.numeric(), 2);
    try w.writeByte('-');
    try writePad(w, month_day.day_index + 1, 2);
    try w.writeByte('T');
    try writePad(w, day_secs.getHoursIntoDay(), 2);
    try w.writeByte(':');
    try writePad(w, day_secs.getMinutesIntoHour(), 2);
    try w.writeByte(':');
    try writePad(w, day_secs.getSecondsIntoMinute(), 2);
    try w.writeByte('.');
    try writePad(w, ticks, 7);
    try w.writeAll("Z\"");
}

/// 左补零到固定宽度。
fn writePad(w: *std.Io.Writer, value: anytype, width: usize) !void {
    var buf: [24]u8 = undefined;
    const s = try std.fmt.bufPrint(&buf, "{d}", .{value});
    var pad = width -| s.len;
    while (pad > 0) : (pad -= 1) try w.writeByte('0');
    try w.writeAll(s);
}

// ===== 单元测试 =====

const testing = std.testing;

test "零值写 null" {
    var buf: [64]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try writeIso(&w, 0);
    try testing.expectEqualStrings("null", w.buffered());
}

test "已知时间戳" {
    var buf: [64]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    // 2024-01-02T03:04:05.000Z
    const ns: i96 = 1704164645 * std.time.ns_per_s;
    try writeIso(&w, ns);
    try testing.expectEqualStrings("\"2024-01-02T03:04:05.0000000Z\"", w.buffered());
}

test "含 tick 的时间戳" {
    var buf: [64]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    // 2024-01-02T03:04:05.1234567Z
    const ns: i96 = 1704164645 * std.time.ns_per_s + 123456700;
    try writeIso(&w, ns);
    try testing.expectEqualStrings("\"2024-01-02T03:04:05.1234567Z\"", w.buffered());
}

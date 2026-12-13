//! scoop info 用到的时间格式化。
//!
//! 原生输出的是 PowerShell 的 DateTime（本地时区、不补零小时），
//! 这里对齐它的显示格式。

const std = @import("std");
const win32 = @import("../../win32.zig");

/// 把 ISO 时间串转成本地时区的 "yyyy/M/d H:mm:ss"，对齐 PowerShell 的 DateTime 输出。
pub fn formatIsoToLocal(allocator: std.mem.Allocator, iso: []const u8) ![]u8 {
    // ISO 串本身带时区偏移（Z 或 +08:00），先归一化到 UTC 再转本地时区
    if (iso.len < 19) return allocator.dupe(u8, iso);

    const year = std.fmt.parseInt(i64, iso[0..4], 10) catch return allocator.dupe(u8, iso);
    const month = std.fmt.parseInt(i64, iso[5..7], 10) catch return allocator.dupe(u8, iso);
    const day = std.fmt.parseInt(i64, iso[8..10], 10) catch return allocator.dupe(u8, iso);
    const hour = std.fmt.parseInt(i64, iso[11..13], 10) catch return allocator.dupe(u8, iso);
    const minute = std.fmt.parseInt(i64, iso[14..16], 10) catch return allocator.dupe(u8, iso);
    const second = std.fmt.parseInt(i64, iso[17..19], 10) catch return allocator.dupe(u8, iso);

    var utc_secs: i64 = daysFromCivil(year, month, day) * 86400 + hour * 3600 + minute * 60 + second;
    if (iso.len >= 25 and (iso[19] == '+' or iso[19] == '-')) {
        const oh = std.fmt.parseInt(i64, iso[20..22], 10) catch 0;
        const om = std.fmt.parseInt(i64, iso[23..25], 10) catch 0;
        const offset = oh * 3600 + om * 60;
        utc_secs -= if (iso[19] == '+') offset else -offset;
    }

    if (win32.unixToLocal(utc_secs)) |local| {
        return std.fmt.allocPrint(allocator, "{d}/{d}/{d} {d}:{d:0>2}:{d:0>2}", .{
            local.year, local.month, local.day, local.hour, local.minute, local.second,
        });
    }
    return std.fmt.allocPrint(allocator, "{d}/{d}/{d} {d}:{d:0>2}:{d:0>2}", .{ year, month, day, hour, minute, second });
}

/// 公历日期转 Unix 纪元天数。
pub fn daysFromCivil(y_in: i64, m: i64, d: i64) i64 {
    var y = y_in;
    if (m <= 2) y -= 1;
    const era = @divFloor(if (y >= 0) y else y - 399, 400);
    const yoe = y - era * 400;
    const mp = if (m > 2) m - 3 else m + 9;
    const doy = @divFloor(153 * mp + 2, 5) + d - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

/// 把纳秒时间戳格式化成 "yyyy/M/d H:mm:ss"（本地时区）。
pub fn formatLocalTime(allocator: std.mem.Allocator, ns: i96) ![]u8 {
    if (ns <= 0) return allocator.dupe(u8, "");
    const secs = @divTrunc(ns, std.time.ns_per_s);
    const es = std.time.epoch.EpochSeconds{ .secs = @intCast(secs) };
    const day = es.getEpochDay();
    const yd = day.calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.allocPrint(allocator, "{d}/{d}/{d} {d}:{d:0>2}:{d:0>2}", .{
        yd.year,
        md.month.numeric(),
        md.day_index + 1,
        ds.getHoursIntoDay(),
        ds.getMinutesIntoHour(),
        ds.getSecondsIntoMinute(),
    });
}

// ===== 单元测试 =====

const testing = std.testing;

test "daysFromCivil 已知日期" {
    try testing.expectEqual(@as(i64, 0), daysFromCivil(1970, 1, 1));
    try testing.expectEqual(@as(i64, 10957), daysFromCivil(2000, 1, 1));
}

test "formatIsoToLocal 处理 Z 结尾" {
    const s = try formatIsoToLocal(testing.allocator, "2026-11-30T20:24:10Z");
    defer testing.allocator.free(s);
    try testing.expect(std.mem.indexOf(u8, s, "2026/") != null);
}

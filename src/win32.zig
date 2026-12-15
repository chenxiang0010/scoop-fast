//! 少量 Windows API 绑定。
//!
//! 集中放这里，避免各命令模块自己 extern，也避免 std 未提供绑定时的重复声明。

const std = @import("std");
const builtin = @import("builtin");

const is_windows = builtin.target.os.tag == .windows;

/// 无效文件属性，等价 INVALID_FILE_ATTRIBUTES。
pub const INVALID_FILE_ATTRIBUTES: u32 = 0xFFFF_FFFF;

/// 重解析点标志位（Junction、符号链接、app-execution alias 都有）。
pub const FILE_ATTRIBUTE_REPARSE_POINT: u32 = 0x400;

/// 目录标志位。
pub const FILE_ATTRIBUTE_DIRECTORY: u32 = 0x10;

extern "kernel32" fn GetFileAttributesW(lpFileName: [*:0]const u16) callconv(.winapi) u32;

/// 取文件属性。路径不存在或出错返回 null。
///
/// 这是判断「路径是否存在」最稳的方式：不打开文件，
/// 所以遇到 WindowsApps 那种 app-execution-alias reparse point 也不会失败。
pub fn fileAttributes(path: []const u8) ?u32 {
    if (comptime !is_windows) return null;
    var buf: [std.fs.max_path_bytes]u16 = undefined;
    const len = std.unicode.utf8ToUtf16Le(&buf, path) catch return null;
    if (len >= buf.len) return null;
    buf[len] = 0;
    const attrs = GetFileAttributesW(@ptrCast(&buf));
    if (attrs == INVALID_FILE_ATTRIBUTES) return null;
    return attrs;
}

/// 路径是否存在（文件、目录、reparse point 都算）。
pub fn pathExists(path: []const u8) bool {
    return fileAttributes(path) != null;
}

/// 是否是目录。
pub fn isDirectory(path: []const u8) bool {
    const a = fileAttributes(path) orelse return false;
    return (a & FILE_ATTRIBUTE_DIRECTORY) != 0;
}

/// FindFirstFileW 的返回结构（WIN32_FIND_DATAW）。
pub const WIN32_FIND_DATAW = extern struct {
    dwFileAttributes: u32,
    ftCreationTime: [8]u8,
    ftLastAccessTime: [8]u8,
    ftLastWriteTime: [8]u8,
    nFileSizeHigh: u32,
    nFileSizeLow: u32,
    dwReserved0: u32,
    dwReserved1: u32,
    cFileName: [260]u16,
    cAlternateFileName: [14]u16,
};

extern "kernel32" fn FindFirstFileW(lpFileName: [*:0]const u16, lpFindFileData: *WIN32_FIND_DATAW) callconv(.winapi) *anyopaque;
extern "kernel32" fn FindClose(hFindFile: *anyopaque) callconv(.winapi) i32;

/// 取路径在磁盘上的真实文件名（保留原始大小写）。
///
/// Windows 文件系统大小写不敏感，自己拼出来的路径大小写可能和磁盘不一致；
/// git 的 pathspec 区分大小写，传错大小写 git log 就查不到这条文件的提交。
pub fn realFileName(allocator: std.mem.Allocator, path: []const u8) ?[]u8 {
    if (comptime !is_windows) return null;
    var buf: [std.fs.max_path_bytes]u16 = undefined;
    const len = std.unicode.utf8ToUtf16Le(&buf, path) catch return null;
    if (len >= buf.len) return null;
    buf[len] = 0;
    var data: WIN32_FIND_DATAW = undefined;
    const h = FindFirstFileW(@ptrCast(&buf), &data);
    // INVALID_HANDLE_VALUE == -1
    if (@intFromPtr(h) == std.math.maxInt(usize)) return null;
    _ = FindClose(h);
    const name_len = std.mem.indexOfScalar(u16, &data.cFileName, 0) orelse data.cFileName.len;
    return std.unicode.utf16LeToUtf8Alloc(allocator, data.cFileName[0..name_len]) catch null;
}

/// Windows 的 SYSTEMTIME 结构。
pub const SYSTEMTIME = extern struct {
    year: u16,
    month: u16,
    day_of_week: u16,
    day: u16,
    hour: u16,
    minute: u16,
    second: u16,
    milliseconds: u16,
};

extern "kernel32" fn SystemTimeToTzSpecificLocalTime(
    lpTimeZoneInformation: ?*const anyopaque,
    lpUniversalTime: *const SYSTEMTIME,
    lpLocalTime: *SYSTEMTIME,
) callconv(.winapi) i32;

/// 把 Unix 秒数（UTC）转换成本地时间。失败返回 null。
pub fn unixToLocal(utc_secs: i64) ?SYSTEMTIME {
    if (comptime !is_windows) return null;

    const days = @divFloor(utc_secs, 86400);
    const secs_of_day = utc_secs - days * 86400;
    const civil = civilFromDays(days);

    var utc = SYSTEMTIME{
        .year = @intCast(civil.year),
        .month = @intCast(civil.month),
        .day_of_week = 0,
        .day = @intCast(civil.day),
        .hour = @intCast(@divFloor(secs_of_day, 3600)),
        .minute = @intCast(@divFloor(@mod(secs_of_day, 3600), 60)),
        .second = @intCast(@mod(secs_of_day, 60)),
        .milliseconds = 0,
    };

    var local: SYSTEMTIME = undefined;
    if (SystemTimeToTzSpecificLocalTime(null, &utc, &local) == 0) return null;
    return local;
}

/// 从 1970-01-01 起的天数转公历年月日（Howard Hinnant 算法）。
fn civilFromDays(days_in: i64) struct { year: i64, month: i64, day: i64 } {
    const z = days_in + 719468;
    const era = @divFloor(if (z >= 0) z else z - 146096, 146097);
    const doe = z - era * 146097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    var y = yoe + era * 400;
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const d = doy - @divFloor(153 * mp + 2, 5) + 1;
    const m = if (mp < 10) mp + 3 else mp - 9;
    if (m <= 2) y += 1;
    return .{ .year = y, .month = m, .day = d };
}

// ===== 单元测试 =====

test "civilFromDays 已知日期" {
    try testing.expectEqual(@as(i64, 1970), civilFromDays(0).year);
    try testing.expectEqual(@as(i64, 1), civilFromDays(0).month);
    try testing.expectEqual(@as(i64, 1), civilFromDays(0).day);
    // 2000-01-01
    try testing.expectEqual(@as(i64, 2000), civilFromDays(10957).year);
    try testing.expectEqual(@as(i64, 1), civilFromDays(10957).month);
    try testing.expectEqual(@as(i64, 1), civilFromDays(10957).day);
}

const testing = std.testing;

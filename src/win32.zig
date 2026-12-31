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

extern "kernel32" fn GetStdHandle(nStdHandle: u32) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GetConsoleMode(hConsoleHandle: ?*anyopaque, lpMode: *u32) callconv(.winapi) i32;
extern "kernel32" fn SetConsoleMode(hConsoleHandle: ?*anyopaque, dwMode: u32) callconv(.winapi) i32;
extern "shell32" fn ShellExecuteW(hwnd: ?*anyopaque, lpOperation: [*:0]const u16, lpFile: [*:0]const u16, lpParameters: ?[*:0]const u16, lpDirectory: ?[*:0]const u16, nShowCmd: i32) callconv(.winapi) ?*anyopaque;
const std_output_handle: u32 = @bitCast(@as(i32, -11));

/// 获取标准输出句柄并判断是否是控制台，若是则开启 VT 转义序列支持。
pub fn stdoutIsConsole() bool {
    if (comptime !is_windows) return false;
    const handle = GetStdHandle(std_output_handle) orelse return false;
    var mode: u32 = 0;
    if (GetConsoleMode(handle, &mode) == 0) return false;
    // ENABLE_VIRTUAL_TERMINAL_PROCESSING = 0x0004
    if ((mode & 4) == 0) _ = SetConsoleMode(handle, mode | 4);
    return true;
}

/// 用系统默认方式打开 URL 或文件（对齐 Start-Process）。成功返回 true。
pub fn shellOpen(url: []const u8) bool {
    if (comptime !is_windows) return false;
    var file_buf: [4096]u16 = undefined;
    const len = std.unicode.utf8ToUtf16Le(&file_buf, url) catch return false;
    if (len >= file_buf.len - 1) return false;
    file_buf[len] = 0;
    var verb_buf: [8]u16 = undefined;
    const open_lit = "open";
    for (open_lit, 0..) |c, i| verb_buf[i] = c;
    verb_buf[open_lit.len] = 0;
    const result = ShellExecuteW(null, @ptrCast(&verb_buf), @ptrCast(&file_buf), null, null, 1);
    return @intFromPtr(result) > 32;
}

// ===== 注册表环境变量 =====

/// 注册表根键句柄（预定义常量）。
pub const HKEY_CURRENT_USER: usize = 0x80000001;
pub const HKEY_LOCAL_MACHINE: usize = 0x80000002;
const KEY_QUERY_VALUE: u32 = 0x0001;
const KEY_SET_VALUE: u32 = 0x0002;
const REG_SZ: u32 = 1;
const REG_EXPAND_SZ: u32 = 2;

extern "advapi32" fn RegOpenKeyExW(hKey: usize, lpSubKey: ?[*:0]const u16, ulOptions: u32, samDesired: u32, phkResult: *usize) callconv(.winapi) i32;
extern "advapi32" fn RegQueryValueExW(hKey: usize, lpValueName: [*:0]const u16, lpReserved: ?*u32, lpType: ?*u32, lpData: ?[*]u8, lpcbData: *u32) callconv(.winapi) i32;
extern "advapi32" fn RegSetValueExW(hKey: usize, lpValueName: [*:0]const u16, reserved: u32, dwType: u32, lpData: ?[*]const u8, cbData: u32) callconv(.winapi) i32;
extern "advapi32" fn RegDeleteValueW(hKey: usize, lpValueName: [*:0]const u16) callconv(.winapi) i32;
extern "advapi32" fn RegCloseKey(hKey: usize) callconv(.winapi) i32;
extern "user32" fn SendMessageTimeoutW(hWnd: ?*anyopaque, msg: u32, wParam: usize, lParam: ?*const anyopaque, fuFlags: u32, uTimeout: u32, lpdwResult: ?*usize) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn SetEnvironmentVariableW(lpName: [*:0]const u16, lpValue: ?[*:0]const u16) callconv(.winapi) i32;

/// Environment 子键的固定 UTF-16 字面量。
const env_subkey_user = std.unicode.utf8ToUtf16LeStringLiteral("Environment");
const env_subkey_global = std.unicode.utf8ToUtf16LeStringLiteral("SYSTEM\\CurrentControlSet\\Control\\Session Manager\\Environment");

/// 打开 Environment 子键。失败返回 null。
fn openEnvKey(global: bool, write: bool) ?usize {
    if (comptime !is_windows) return null;
    var key: usize = 0;
    const access: u32 = if (write) (KEY_QUERY_VALUE | KEY_SET_VALUE) else KEY_QUERY_VALUE;
    const root_key = if (global) HKEY_LOCAL_MACHINE else HKEY_CURRENT_USER;
    const sub = if (global) env_subkey_global else env_subkey_user;
    const rc = RegOpenKeyExW(root_key, sub.ptr, 0, access, &key);
    if (rc != 0) return null;
    return key;
}

/// 读取注册表环境变量（不展开 %VAR%），对齐 Get-EnvVar。
pub fn regGetEnv(allocator: std.mem.Allocator, name: []const u8, global: bool) ?[]u8 {
    const key = openEnvKey(global, false) orelse return null;
    defer _ = RegCloseKey(key);
    const wname = std.unicode.utf8ToUtf16LeAllocZ(allocator, name) catch return null;
    defer allocator.free(wname);
    var size: u32 = 0;
    var vtype: u32 = 0;
    if (RegQueryValueExW(key, wname.ptr, null, &vtype, null, &size) != 0) return null;
    if (size == 0) return allocator.dupe(u8, "") catch null;
    const bytes = allocator.alloc(u8, size + 2) catch return null;
    defer allocator.free(bytes);
    bytes[size] = 0;
    bytes[size + 1] = 0;
    var size2 = size;
    if (RegQueryValueExW(key, wname.ptr, null, &vtype, bytes.ptr, &size2) != 0) return null;
    const u16_slice: []const u16 = @as([*]const u16, @ptrCast(@alignCast(bytes.ptr)))[0 .. size2 / 2];
    var len = u16_slice.len;
    // 去掉结尾 NUL
    while (len > 0 and u16_slice[len - 1] == 0) len -= 1;
    var out = std.array_list.Managed(u8).init(allocator);
    std.unicode.utf16LeToUtf8ArrayList(&out, u16_slice[0..len]) catch return null;
    return out.toOwnedSlice() catch null;
}

/// 通知已打开的窗口环境变量变化（对齐 Publish-EnvVar）。
pub fn broadcastEnvChange() void {
    if (comptime !is_windows) return;
    var result: usize = 0;
    const env_fixed = std.unicode.utf8ToUtf16LeStringLiteral("Environment");
    _ = SendMessageTimeoutW(@ptrFromInt(0xffff), 0x001A, 0, env_fixed, 2, 5000, &result);
}

/// 写或删注册表环境变量，对齐 Set-EnvVar。value 为 null 或空串时删除。
pub fn regSetEnv(name: []const u8, value: ?[]const u8, global: bool) void {
    const key = openEnvKey(global, true) orelse return;
    defer _ = RegCloseKey(key);
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const wname = std.unicode.utf8ToUtf16LeAllocZ(a, name) catch return;
    if (value == null or value.?.len == 0) {
        _ = RegDeleteValueW(key, wname.ptr);
        broadcastEnvChange();
        return;
    }
    const val = value.?;
    // 决定类型：含 % 用 REG_EXPAND_SZ；否则沿用现有类型，没有则 REG_SZ
    var vtype: u32 = REG_SZ;
    if (std.mem.indexOfScalar(u8, val, '%') != null) {
        vtype = REG_EXPAND_SZ;
    } else {
        var old_type: u32 = 0;
        var old_size: u32 = 0;
        if (RegQueryValueExW(key, wname.ptr, null, &old_type, null, &old_size) == 0 and (old_type == REG_SZ or old_type == REG_EXPAND_SZ)) {
            vtype = old_type;
        }
    }
    const wval = std.unicode.utf8ToUtf16LeAllocZ(a, val) catch return;
    const bytes_len: u32 = @intCast(wval.len * 2);
    _ = RegSetValueExW(key, wname.ptr, 0, vtype, @ptrCast(wval.ptr), bytes_len);
    broadcastEnvChange();
}

/// 设置当前进程的环境变量（value 为 null 表示删除）。
pub fn setProcessEnv(name: []const u8, value: ?[]const u8) void {
    if (comptime !is_windows) return;
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const wname = std.unicode.utf8ToUtf16LeAllocZ(a, name) catch return;
    if (value) |v| {
        const wval = std.unicode.utf8ToUtf16LeAllocZ(a, v) catch return;
        _ = SetEnvironmentVariableW(wname.ptr, wval.ptr);
    } else {
        _ = SetEnvironmentVariableW(wname.ptr, null);
    }
}

extern "kernel32" fn GetEnvironmentVariableW(lpName: [*:0]const u16, lpBuffer: ?[*]u16, nSize: u32) callconv(.winapi) u32;

/// 读取当前进程环境变量（对齐 $env:NAME），不存在返回 null。
pub fn getProcessEnv(allocator: std.mem.Allocator, name: []const u8) ?[]u8 {
    if (comptime !is_windows) return null;
    const wname = std.unicode.utf8ToUtf16LeAllocZ(allocator, name) catch return null;
    defer allocator.free(wname);
    const buf = allocator.alloc(u16, 32768) catch return null;
    defer allocator.free(buf);
    const n = GetEnvironmentVariableW(wname.ptr, buf.ptr, @intCast(buf.len));
    if (n == 0) return null;
    var out = std.array_list.Managed(u8).init(allocator);
    var i: usize = 0;
    while (i < n and i < buf.len and buf[i] != 0) : (i += 1) {}
    std.unicode.utf16LeToUtf8ArrayList(&out, buf[0..i]) catch return null;
    return out.toOwnedSlice() catch null;
}

extern "ntdll" fn RtlGetVersion(lpVersionInformation: *RTL_OSVERSIONINFOW) callconv(.winapi) i32;

/// Windows OSVERSIONINFOW 结构。
const RTL_OSVERSIONINFOW = extern struct {
    dwOSVersionInfoSize: u32,
    dwMajorVersion: u32,
    dwMinorVersion: u32,
    dwBuildNumber: u32,
    dwPlatformId: u32,
    szCSDVersion: [128]u16,
};

/// 取 Windows build 号（对齐 [Environment]::OSVersion.Version.Build），失败返回 0。
pub fn osBuildNumber() u32 {
    if (comptime !is_windows) return 0;
    var info: RTL_OSVERSIONINFOW = std.mem.zeroes(RTL_OSVERSIONINFOW);
    info.dwOSVersionInfoSize = @sizeOf(RTL_OSVERSIONINFOW);
    _ = RtlGetVersion(&info);
    return info.dwBuildNumber;
}

/// SYSTEMTIME 结构。
pub const SystemTime = extern struct {
    wYear: u16,
    wMonth: u16,
    wDayOfWeek: u16,
    wDay: u16,
    wHour: u16,
    wMinute: u16,
    wSecond: u16,
    wMilliseconds: u16,
};
extern "kernel32" fn GetLocalTime(lpSystemTime: *SystemTime) callconv(.winapi) void;

/// 取当前本地日期（年/月/日）。
pub fn localDate() struct { y: u16, m: u16, d: u16 } {
    var st: SystemTime = std.mem.zeroes(SystemTime);
    if (comptime is_windows) GetLocalTime(&st);
    return .{ .y = st.wYear, .m = st.wMonth, .d = st.wDay };
}

extern "kernel32" fn SetFileAttributesW(lpFileName: [*:0]const u16, dwFileAttributes: u32) callconv(.winapi) i32;
extern "kernel32" fn CreateHardLinkW(lpFileName: [*:0]const u16, lpExistingFileName: [*:0]const u16, lpSecurityAttributes: ?*anyopaque) callconv(.winapi) i32;
extern "kernel32" fn RemoveDirectoryW(lpPathName: [*:0]const u16) callconv(.winapi) i32;
extern "kernel32" fn CreateFileW(lpFileName: [*:0]const u16, dwDesiredAccess: u32, dwShareMode: u32, lpSecurityAttributes: ?*anyopaque, dwCreationDisposition: u32, dwFlagsAndAttributes: u32, hTemplateFile: ?*anyopaque) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GetFileInformationByHandle(hFile: ?*anyopaque, lpFileInformation: *BY_HANDLE_FILE_INFORMATION) callconv(.winapi) i32;
extern "kernel32" fn CloseHandle(hObject: ?*anyopaque) callconv(.winapi) i32;

/// BY_HANDLE_FILE_INFORMATION 结构。
const BY_HANDLE_FILE_INFORMATION = extern struct {
    dwFileAttributes: u32,
    ftCreationTime: [8]u8,
    ftLastAccessTime: [8]u8,
    ftLastWriteTime: [8]u8,
    dwVolumeSerialNumber: u32,
    nFileSizeHigh: u32,
    nFileSizeLow: u32,
    nNumberOfLinks: u32,
    nFileIndexHigh: u32,
    nFileIndexLow: u32,
};

/// 是否是重解析点（junction / 符号链接）。
pub fn isReparsePoint(path: []const u8) bool {
    const a = fileAttributes(path) orelse return false;
    return (a & FILE_ATTRIBUTE_REPARSE_POINT) != 0;
}

/// 设置或清除只读属性（不清其他属性）。
pub fn setReadonly(path: []const u8, ro: bool) void {
    if (comptime !is_windows) return;
    const attrs = fileAttributes(path) orelse return;
    const ro_bit: u32 = 0x1;
    const new_attrs = if (ro) (attrs | ro_bit) else (attrs & ~ro_bit);
    var buf: [std.fs.max_path_bytes]u16 = undefined;
    const len = std.unicode.utf8ToUtf16Le(&buf, path) catch return;
    if (len >= buf.len) return;
    buf[len] = 0;
    _ = SetFileAttributesW(@ptrCast(&buf), new_attrs);
}

/// 创建硬链接（link 指向 existing）。成功返回 true。
pub fn createHardLink(link: []const u8, existing: []const u8) bool {
    if (comptime !is_windows) return false;
    var buf1: [std.fs.max_path_bytes]u16 = undefined;
    var buf2: [std.fs.max_path_bytes]u16 = undefined;
    const l1 = std.unicode.utf8ToUtf16Le(&buf1, link) catch return false;
    const l2 = std.unicode.utf8ToUtf16Le(&buf2, existing) catch return false;
    if (l1 >= buf1.len or l2 >= buf2.len) return false;
    buf1[l1] = 0;
    buf2[l2] = 0;
    return CreateHardLinkW(@ptrCast(&buf1), @ptrCast(&buf2), null) != 0;
}

/// 删除目录/链接本身（不递归）。对齐 Remove-Item 对 junction 的删除。
pub fn removeDirOnly(path: []const u8) bool {
    if (comptime !is_windows) return false;
    var buf: [std.fs.max_path_bytes]u16 = undefined;
    const len = std.unicode.utf8ToUtf16Le(&buf, path) catch return false;
    if (len >= buf.len) return false;
    buf[len] = 0;
    return RemoveDirectoryW(@ptrCast(&buf)) != 0;
}

/// 文件是否有多个硬链接（判断是否是硬链接）。
pub fn isHardLink(path: []const u8) bool {
    if (comptime !is_windows) return false;
    var buf: [std.fs.max_path_bytes]u16 = undefined;
    const len = std.unicode.utf8ToUtf16Le(&buf, path) catch return false;
    if (len >= buf.len) return false;
    buf[len] = 0;
    const h = CreateFileW(@ptrCast(&buf), 0x80, 7, null, 3, 0x02000000, null) orelse return false;
    defer _ = CloseHandle(h);
    var info: BY_HANDLE_FILE_INFORMATION = undefined;
    if (GetFileInformationByHandle(h, &info) == 0) return false;
    return info.nNumberOfLinks > 1;
}

extern "shell32" fn SHGetFolderPathW(hwnd: ?*anyopaque, csidl: i32, hToken: ?*anyopaque, dwFlags: u32, pszPath: [*]u16) callconv(.winapi) i32;

/// 取已知文件夹路径（CSIDL）。失败返回 null。
pub fn getFolderPath(allocator: std.mem.Allocator, csidl: i32) ?[]u8 {
    if (comptime !is_windows) return null;
    var buf: [260]u16 = undefined;
    const hr = SHGetFolderPathW(null, csidl | 0x8000, null, 0, &buf);
    if (hr < 0) return null;
    var len: usize = 0;
    while (len < buf.len and buf[len] != 0) : (len += 1) {}
    var out = std.array_list.Managed(u8).init(allocator);
    std.unicode.utf16LeToUtf8ArrayList(&out, buf[0..len]) catch return null;
    return out.toOwnedSlice() catch null;
}

extern "shell32" fn IsUserAnAdmin() callconv(.winapi) i32;

/// 当前进程是否管理员权限。
pub fn isAdmin() bool {
    if (comptime !is_windows) return false;
    return IsUserAnAdmin() != 0;
}

extern "kernel32" fn GetVolumePathNameW(lpszFileName: [*:0]const u16, lpszVolumePathName: [*]u16, cchBufferLength: u32) callconv(.winapi) i32;
extern "kernel32" fn GetVolumeInformationW(lpRootPathName: [*:0]const u16, lpVolumeNameBuffer: ?[*]u16, nVolumeNameSize: u32, lpVolumeSerialNumber: ?*u32, lpMaximumComponentLength: ?*u32, lpFileSystemFlags: ?*u32, lpFileSystemNameBuffer: ?[*]u16, nFileSystemNameSize: u32) callconv(.winapi) i32;

/// 读 HKLM 下 DWORD 值。失败返回 null。
pub fn regGetDwordHklm(subkey: []const u8, name: []const u8) ?u32 {
    if (comptime !is_windows) return null;
    var sub_w: [512]u16 = undefined;
    const sub_len = std.unicode.utf8ToUtf16Le(&sub_w, subkey) catch return null;
    if (sub_len + 1 >= sub_w.len) return null;
    sub_w[sub_len] = 0;
    var key: usize = 0;
    if (RegOpenKeyExW(HKEY_LOCAL_MACHINE, @ptrCast(&sub_w), 0, 0x20019, &key) != 0) return null;
    defer _ = RegCloseKey(key);
    var name_w: [256]u16 = undefined;
    const name_len = std.unicode.utf8ToUtf16Le(&name_w, name) catch return null;
    if (name_len + 1 >= name_w.len) return null;
    name_w[name_len] = 0;
    var data: u32 = 0;
    var size: u32 = 4;
    var vtype: u32 = 0;
    if (RegQueryValueExW(key, @ptrCast(&name_w), null, &vtype, @ptrCast(&data), &size) != 0) return null;
    return data;
}

/// 取路径所在卷的文件系统名（如 NTFS）。
pub fn volumeFormat(allocator: std.mem.Allocator, path: []const u8) ?[]u8 {
    if (comptime !is_windows) return null;
    var path_w: [std.fs.max_path_bytes]u16 = undefined;
    const plen = std.unicode.utf8ToUtf16Le(&path_w, path) catch return null;
    if (plen >= path_w.len) return null;
    path_w[plen] = 0;
    var root: [260]u16 = undefined;
    if (GetVolumePathNameW(@ptrCast(&path_w), &root, root.len) == 0) return null;
    var fsname: [64]u16 = undefined;
    if (GetVolumeInformationW(@ptrCast(&root), null, 0, null, null, null, &fsname, fsname.len) == 0) return null;
    var n: usize = 0;
    while (n < fsname.len and fsname[n] != 0) : (n += 1) {}
    var list = std.array_list.Managed(u8).init(allocator);
    std.unicode.utf16LeToUtf8ArrayList(&list, fsname[0..n]) catch return null;
    return list.toOwnedSlice() catch null;
}

extern "kernel32" fn ReadFile(hFile: ?*anyopaque, lpBuffer: [*]u8, nNumberOfBytesToRead: u32, lpNumberOfBytesRead: *u32, lpOverlapped: ?*anyopaque) callconv(.winapi) i32;

/// 读取标准输入全部内容。
pub fn readStdinAll(allocator: std.mem.Allocator) ![]u8 {
    var list = std.array_list.Managed(u8).init(allocator);
    const h = GetStdHandle(0xFFFFFFF6);
    if (h == null) return list.toOwnedSlice();
    var buf: [4096]u8 = undefined;
    while (true) {
        var n: u32 = 0;
        if (ReadFile(h, &buf, buf.len, &n, null) == 0 or n == 0) break;
        try list.appendSlice(buf[0..n]);
    }
    return list.toOwnedSlice();
}

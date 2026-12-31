//! scoop which 的 Zig 实现。
//!
//! 对齐 libexec/scoop-which.ps1 + lib/core.ps1 的 Get-CommandPath / Get-ShimTarget / friendly_path：
//!   - 在 PATH 里找命令
//!   - 落在 shim 目录里的，读 .shim 的 path = "..." 或脚本头部注释拿到真实目标
//!   - 把用户主目录前缀换成 ~

const std = @import("std");
const utils = @import("../utils.zig");
const env = @import("../env.zig");
const paths_mod = @import("../paths.zig");
const json = @import("../out/json.zig");

/// 按 PATHEXT 顺序尝试的扩展名（.ps1 排在前面，PowerShell 优先脚本）。
const extensions = [_][]const u8{ ".ps1", ".com", ".exe", ".bat", ".cmd", ".vbs", ".vbe", ".js", ".jse", ".wsf", ".wsh", ".msc", ".py", ".pyw", ".cpl" };

/// 在 PATH 里定位命令，返回完整路径。找不到返回 null。
pub fn resolveCommand(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const utils.Environ,
    command: []const u8,
) !?[]u8 {
    const path = utils.getEnv(environ, "PATH") orelse return null;

    // 命令自带扩展名时只按原名找
    const has_ext = std.fs.path.extension(command).len > 0;

    var it = std.mem.splitScalar(u8, path, ';');
    while (it.next()) |entry_raw| {
        const entry = std.mem.trim(u8, entry_raw, " \t\"");
        if (entry.len == 0) continue;

        if (has_ext) {
            const full = try std.fs.path.join(allocator, &[_][]const u8{ entry, command });
            if (utils.pathExists(io, full)) return full;
            allocator.free(full);
            continue;
        }

        for (extensions) |ext| {
            const file = try std.fmt.allocPrint(allocator, "{s}{s}", .{ command, ext });
            defer allocator.free(file);
            const full = try std.fs.path.join(allocator, &[_][]const u8{ entry, file });
            if (utils.pathExists(io, full)) return full;
            allocator.free(full);
        }

        // 无扩展名的脚本（scoop 的 sh shim 就是这种）
        const bare = try std.fs.path.join(allocator, &[_][]const u8{ entry, command });
        if (utils.pathExists(io, bare)) return bare;
        allocator.free(bare);
    }
    return null;
}

/// 取 shim 文件指向的真实路径，对齐 Get-ShimTarget。
fn shimTarget(allocator: std.mem.Allocator, io: std.Io, shim_path: []const u8) !?[]u8 {
    const content = utils.readFileOwned(allocator, io, shim_path, 64 * 1024) catch return null;
    defer allocator.free(content);

    var target: ?[]const u8 = null;

    if (std.mem.endsWith(u8, shim_path, ".shim")) {
        // .shim 第一行：path = "..."
        const first = firstLine(content);
        var line = std.mem.trim(u8, first, " \t\r");
        if (std.mem.startsWith(u8, line, "path = ")) line = line["path = ".len..];
        line = std.mem.trim(u8, line, "\"");
        if (line.len > 0) target = line;
    } else {
        // 脚本 shim：找第一行以 @rem 或 # 开头的注释内容
        var lines = std.mem.splitScalar(u8, content, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (std.mem.startsWith(u8, line, "@rem ")) {
                target = std.mem.trim(u8, line["@rem ".len..], " \t");
                break;
            }
            if (std.mem.startsWith(u8, line, "# ")) {
                target = std.mem.trim(u8, line["# ".len..], " \t");
                break;
            }
        }
        // 回退：取文件里最后一个引号串
        if (target == null) target = lastQuoted(content);
    }

    const t = target orelse return null;
    if (t.len == 0) return null;

    // Convert-Path：路径必须真实存在
    const owned = try allocator.dupe(u8, t);
    if (utils.pathExists(io, owned)) return owned;

    // Sysnative 兼容
    if (utils.indexOfIgnoreCase(owned, "\\sysnative\\")) |idx| {
        const replaced = try std.mem.concat(allocator, u8, &[_][]const u8{
            owned[0..idx],
            "\\System32\\",
            owned[idx + "\\Sysnative\\".len ..],
        });
        allocator.free(owned);
        if (utils.pathExists(io, replaced)) return replaced;
        allocator.free(replaced);
        return null;
    }
    allocator.free(owned);
    return null;
}

/// 取第一行。
fn firstLine(content: []const u8) []const u8 {
    const idx = std.mem.indexOfScalar(u8, content, '\n') orelse return content;
    return content[0..idx];
}

/// 取内容里最后一个双引号串。
fn lastQuoted(content: []const u8) ?[]const u8 {
    var result: ?[]const u8 = null;
    var i: usize = 0;
    while (i < content.len) : (i += 1) {
        if (content[i] != '"') continue;
        const end = std.mem.indexOfScalarPos(u8, content, i + 1, '"') orelse break;
        result = content[i + 1 .. end];
        i = end;
    }
    return result;
}

/// 把主目录前缀换成 ~，对齐 friendly_path。
fn friendlyPath(allocator: std.mem.Allocator, home: []const u8, path: []const u8) ![]u8 {
    if (home.len == 0) return allocator.dupe(u8, path);
    if (!std.ascii.startsWithIgnoreCase(path, home)) return allocator.dupe(u8, path);

    const rest = path[home.len..];
    if (rest.len == 0) return allocator.dupe(u8, "~");
    const sep_ok = rest[0] == '\\' or rest[0] == '/';
    if (!sep_ok) return allocator.dupe(u8, path);
    return std.fmt.allocPrint(allocator, "~{s}", .{rest});
}

/// 主入口。
pub fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const utils.Environ,
    rest: []const []const u8,
    out: *std.Io.Writer,
) !u8 {
    const command = if (rest.len > 0) rest[0] else {
        try json.writeFailure(out, "<command> missing");
        return 1;
    };

    const debug = utils.DebugLogger.init(io, false);
    var root = try env.resolveRoot(allocator, io, environ, debug);
    defer root.deinit();
    var p = try paths_mod.Paths.init(allocator, root);
    defer p.deinit();

    const found = try resolveCommand(allocator, io, environ, command);
    defer if (found) |f| allocator.free(f);

    const resolved = blk: {
        const f = found orelse break :blk null;
        // scoop 的别名脚本：shims/scoop-*.ps1 直接返回自身
        const base = std.fs.path.basename(f);
        const in_user_shims = std.ascii.startsWithIgnoreCase(f, p.shims);
        if (in_user_shims and std.ascii.startsWithIgnoreCase(base, "scoop-") and std.ascii.endsWithIgnoreCase(base, ".ps1")) {
            break :blk try allocator.dupe(u8, f);
        }
        // 落在 shim 目录：解析 .shim / 脚本头部
        const in_global_shims = std.ascii.startsWithIgnoreCase(f, p.shims_global);
        if (in_user_shims or in_global_shims) {
            const shim_path = if (std.ascii.endsWithIgnoreCase(f, ".exe"))
                try std.fmt.allocPrint(allocator, "{s}.shim", .{f[0 .. f.len - 4]})
            else
                try allocator.dupe(u8, f);
            defer allocator.free(shim_path);
            break :blk try shimTarget(allocator, io, shim_path);
        }
        // 非脚本的外部程序：直接返回
        if (!std.ascii.endsWithIgnoreCase(f, ".ps1")) break :blk try allocator.dupe(u8, f);
        break :blk null;
    };
    defer if (resolved) |r| allocator.free(r);

    const target = resolved orelse {
        try json.writeFailure(out, "not found, not a scoop shim, or a broken shim");
        return 2;
    };

    // friendly_path 用的是 (Get-PSProvider 'FileSystem').Home，即用户主目录
    const user_home = utils.getEnv(environ, "USERPROFILE") orelse root.home;
    const friendly = try friendlyPath(allocator, user_home, target);
    defer allocator.free(friendly);

    try json.writeText(out, friendly);
    return 0;
}

// ===== 单元测试 =====

const testing = std.testing;

test "friendlyPath 替换主目录" {
    const s = try friendlyPath(testing.allocator, "C:\\Users\\me", "C:\\Users\\me\\scoop\\apps\\git\\current\\cmd\\git.exe");
    defer testing.allocator.free(s);
    try testing.expectEqualStrings("~\\scoop\\apps\\git\\current\\cmd\\git.exe", s);
}

test "friendlyPath 非主目录原样返回" {
    const s = try friendlyPath(testing.allocator, "C:\\Users\\me", "C:\\Windows\\system32\\cmd.exe");
    defer testing.allocator.free(s);
    try testing.expectEqualStrings("C:\\Windows\\system32\\cmd.exe", s);
}

test "firstLine 与 lastQuoted" {
    try testing.expectEqualStrings("path = \"x\"", firstLine("path = \"x\"\nmore"));
    try testing.expectEqualStrings("b", lastQuoted("a \"x\" b \"b\" c").?);
}

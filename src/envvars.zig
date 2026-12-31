//! 环境变量与 PATH 操作，对齐 lib/system.ps1 的 Get/Set-EnvVar、Add/Remove-Path。
const std = @import("std");
const win32 = @import("win32.zig");

/// 忽略大小写的通配符匹配（-like 的简化版，支持 * 和 ?）。
pub fn likeMatch(text: []const u8, pattern: []const u8) bool {
    return likeRec(text, 0, pattern, 0);
}

/// 通配符匹配递归。
fn likeRec(text: []const u8, ti: usize, pattern: []const u8, pi: usize) bool {
    if (pi == pattern.len) return ti == text.len;
    switch (pattern[pi]) {
        '*' => {
            var k = ti;
            while (k <= text.len) : (k += 1) {
                if (likeRec(text, k, pattern, pi + 1)) return true;
            }
            return false;
        },
        '?' => {
            if (ti >= text.len) return false;
            return likeRec(text, ti + 1, pattern, pi + 1);
        },
        else => {
            if (ti >= text.len) return false;
            if (std.ascii.toLower(text[ti]) != std.ascii.toLower(pattern[pi])) return false;
            return likeRec(text, ti + 1, pattern, pi + 1);
        },
    }
}

/// Split-PathLikeEnvVar：把 PATH 里命中 pattern 的项与未命中的项分开。
pub const SplitResult = struct {
    in: []u8,
    rest: []u8,
};

/// 按 ';' 切分并去除空项，按顺序匹配 pattern，返回 (命中项, 剩余项) 两个 ';' 拼接串。
pub fn splitPathLike(allocator: std.mem.Allocator, patterns: []const []const u8, path: ?[]const u8) !SplitResult {
    var in_path = std.array_list.Managed([]const u8).init(allocator);
    defer in_path.deinit();
    var split_path = std.array_list.Managed([]const u8).init(allocator);
    defer split_path.deinit();
    const p = path orelse "";
    if (p.len > 0) {
        var it = std.mem.splitScalar(u8, p, ';');
        while (it.next()) |entry| {
            if (entry.len == 0) continue;
            try split_path.append(entry);
        }
    }
    for (patterns) |pat_in| {
        if (pat_in.len == 0) continue;
        var pat_it = std.mem.splitScalar(u8, pat_in, ';');
        while (pat_it.next()) |pat| {
            if (pat.len == 0) continue;
            var remaining = std.array_list.Managed([]const u8).init(allocator);
            defer remaining.deinit();
            for (split_path.items) |entry| {
                if (likeMatch(entry, pat)) {
                    try in_path.append(entry);
                } else {
                    try remaining.append(entry);
                }
            }
            split_path.clearRetainingCapacity();
            try split_path.appendSlice(remaining.items);
        }
    }
    const in_joined = try std.mem.join(allocator, ";", in_path.items);
    const rest_joined = try std.mem.join(allocator, ";", split_path.items);
    return .{ .in = in_joined, .rest = rest_joined };
}

/// 拼接 @($Path) + $strippedPath 的效果（保留空 strippedPath 时结尾的多余分号）。
pub fn joinPathList(allocator: std.mem.Allocator, paths: []const []const u8, rest: []const u8) ![]u8 {
    var out = std.array_list.Managed(u8).init(allocator);
    for (paths) |p| {
        try out.appendSlice(p);
        try out.append(';');
    }
    try out.appendSlice(rest);
    return out.toOwnedSlice();
}

/// 读 registry 里的环境变量。不存在返回 null。
pub fn getEnvVar(allocator: std.mem.Allocator, name: []const u8, global: bool) ?[]u8 {
    return win32.regGetEnv(allocator, name, global);
}

/// 写/删 registry 环境变量（对齐 Set-EnvVar）。
pub fn setEnvVar(name: []const u8, value: ?[]const u8, global: bool) void {
    win32.regSetEnv(name, value, global);
}

/// 把主目录替换成 ~，对齐 friendly_path。
pub fn friendlyPath(allocator: std.mem.Allocator, home: []const u8, path: []const u8) ![]u8 {
    if (home.len == 0) return allocator.dupe(u8, path);
    if (!std.ascii.startsWithIgnoreCase(path, home)) return allocator.dupe(u8, path);
    const rest = path[home.len..];
    if (rest.len == 0) return allocator.dupe(u8, "~");
    if (rest[0] != '\\' and rest[0] != '/') return allocator.dupe(u8, path);
    return std.fmt.allocPrint(allocator, "~{s}", .{rest});
}

/// Add-Path：先写 registry 持久化，再更新当前进程环境变量，并打印提示。
pub fn addPath(
    allocator: std.mem.Allocator,
    io: std.Io,
    out: *std.Io.Writer,
    paths: []const []const u8,
    target_env: []const u8,
    global: bool,
    force: bool,
    quiet: bool,
) !void {
    const reg_owned = win32.regGetEnv(allocator, target_env, global);
    defer if (reg_owned) |r| allocator.free(r);
    const sp = try splitPathLike(allocator, paths, reg_owned);
    defer allocator.free(sp.in);
    defer allocator.free(sp.rest);
    if (sp.in.len == 0 or force) {
        if (!quiet) {
            const home = std.process.getEnvVarOwned(allocator, "USERPROFILE") catch allocator.dupe(u8, "") catch return;
            defer allocator.free(home);
            for (paths) |p| {
                const fp = try friendlyPath(allocator, home, p);
                defer allocator.free(fp);
                try out.print("Adding {s} to {s} path.\r\n", .{ fp, if (global) "global" else "your" });
            }
        }
        const joined = try joinPathList(allocator, paths, sp.rest);
        defer allocator.free(joined);
        win32.regSetEnv(target_env, joined, global);
    }
    // 当前会话
    const session_path = win32.getProcessEnv(allocator, target_env);
    defer if (session_path) |s| allocator.free(s);
    const sp2 = try splitPathLike(allocator, paths, session_path);
    defer allocator.free(sp2.in);
    defer allocator.free(sp2.rest);
    if (sp2.in.len == 0 or force) {
        const joined2 = try joinPathList(allocator, paths, sp2.rest);
        defer allocator.free(joined2);
        win32.setProcessEnv(target_env, joined2);
    }
    _ = io;
}

/// Remove-Path：从 registry 与当前会话 PATH 移除匹配项，并打印提示。
pub fn removePath(
    allocator: std.mem.Allocator,
    out: *std.Io.Writer,
    paths: []const []const u8,
    target_env: []const u8,
    global: bool,
    quiet: bool,
) !void {
    const reg_owned = win32.regGetEnv(allocator, target_env, global);
    defer if (reg_owned) |r| allocator.free(r);
    const sp = try splitPathLike(allocator, paths, reg_owned);
    defer allocator.free(sp.in);
    defer allocator.free(sp.rest);
    if (sp.in.len > 0) {
        if (!quiet) {
            const home = std.process.getEnvVarOwned(allocator, "USERPROFILE") catch allocator.dupe(u8, "") catch return;
            defer allocator.free(home);
            for (paths) |p| {
                const fp = try friendlyPath(allocator, home, p);
                defer allocator.free(fp);
                try out.print("Removing {s} from {s} path.\r\n", .{ fp, if (global) "global" else "your" });
            }
        }
        win32.regSetEnv(target_env, sp.rest, global);
    }
    const session_path = win32.getProcessEnv(allocator, target_env);
    defer if (session_path) |s| allocator.free(s);
    const sp2 = try splitPathLike(allocator, paths, session_path);
    defer allocator.free(sp2.in);
    defer allocator.free(sp2.rest);
    if (sp2.in.len > 0) {
        win32.setProcessEnv(target_env, sp2.rest);
    }
}

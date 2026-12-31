//! 环境变量与 PATH 的安装相关操作，对齐 lib/system.ps1 与 lib/install.ps1。
const std = @import("std");
const utils = @import("utils.zig");
const env = @import("env.zig");
const win32 = @import("win32.zig");
const envvars = @import("envvars.zig");
const manifest = @import("manifest.zig");
const manifest_ext = @import("manifest_ext.zig");
const fsops = @import("fsops.zig");
const console = @import("console.zig");

/// 取配置里的 scoopPathEnvVar（PATH / SCOOP_PATH / 自定义大写）。
pub fn scoopPathEnvVar(allocator: std.mem.Allocator, root: env.Root) ![]u8 {
    if (env.configGetString(allocator, root, "use_isolated_path")) |v| {
        defer allocator.free(v);
        if (v.len > 0 and !std.mem.eql(u8, v, "true") and !std.mem.eql(u8, v, "false")) {
            const out = try allocator.alloc(u8, v.len);
            for (v, 0..) |c, i| out[i] = std.ascii.toUpper(c);
            return out;
        }
        if (std.mem.eql(u8, v, "true")) return allocator.dupe(u8, "SCOOP_PATH");
    }
    return allocator.dupe(u8, "PATH");
}

/// Get-AbsolutePath 的简化实现：解析相对路径并规范化。
pub fn absolutePath(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const resolved = try std.fs.path.resolve(allocator, &[_][]const u8{path});
    if (resolved.len > 3 and (resolved[resolved.len - 1] == '\\' or resolved[resolved.len - 1] == '/')) {
        const trimmed = try allocator.dupe(u8, resolved[0 .. resolved.len - 1]);
        allocator.free(resolved);
        return trimmed;
    }
    return resolved;
}

/// is_in_dir：check 是否等于 dir 或位于其下（忽略大小写）。
pub fn isInDir(allocator: std.mem.Allocator, dir: []const u8, check: []const u8) !bool {
    const d = try absolutePath(allocator, dir);
    defer allocator.free(d);
    const c = try absolutePath(allocator, check);
    defer allocator.free(c);
    if (std.ascii.eqlIgnoreCase(c, d)) return true;
    var db = std.array_list.Managed(u8).init(allocator);
    defer db.deinit();
    try db.appendSlice(d);
    if (d.len == 0 or (d[d.len - 1] != '\\' and d[d.len - 1] != '/')) try db.append('\\');
    if (c.len < db.items.len) return false;
    return std.ascii.eqlIgnoreCase(c[0..db.items.len], db.items);
}

/// 计算 env_add_path / env_add_path 的相对子路径绝对列表（过滤无效项）。
fn envPathList(allocator: std.mem.Allocator, m: manifest.Manifest, dir: []const u8, arch: []const u8, environ: *const utils.Environ) ![][]u8 {
    _ = environ;
    var out = std.array_list.Managed([]u8).init(allocator);
    const val = m.archSpecific("env_add_path", arch) orelse return out.toOwnedSlice();
    const trimmed_dir = std.mem.trimEnd(u8, dir, "\\/");
    var items = std.array_list.Managed([]const u8).init(allocator);
    defer items.deinit();
    switch (val) {
        .string => |s| if (s.len > 0) try items.append(s),
        .array => |arr| {
            for (arr.items) |it| {
                if (it == .string and it.string.len > 0) try items.append(it.string);
            }
        },
        else => {},
    }
    for (items.items) |rel| {
        const joined = try std.fs.path.join(allocator, &[_][]const u8{ trimmed_dir, rel });
        defer allocator.free(joined);
        const abs = try absolutePath(allocator, joined);
        if (try isInDir(allocator, trimmed_dir, abs)) {
            try out.append(abs);
        } else {
            allocator.free(abs);
        }
    }
    return out.toOwnedSlice();
}

/// env_add_path：把 manifest 的 env_add_path 加进 PATH（或隔离路径）。对齐 install.ps1。
pub fn envAddPath(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const utils.Environ,
    root: env.Root,
    m: manifest.Manifest,
    dir: []const u8,
    global: bool,
    arch: []const u8,
    out: *std.Io.Writer,
) !void {
    const has = m.archSpecific("env_add_path", arch) != null;
    if (!has) return;
    const target_env = try scoopPathEnvVar(allocator, root);
    defer allocator.free(target_env);
    if (env.configGetBool(allocator, root, "use_isolated_path")) {
        const var_ref = try std.fmt.allocPrint(allocator, "%{s}%", .{target_env});
        defer allocator.free(var_ref);
        try envvars.addPath(allocator, io, out, &[_][]const u8{var_ref}, "PATH", global, false, false);
    }
    const paths = try envPathList(allocator, m, dir, arch, environ);
    defer {
        for (paths) |pp| allocator.free(pp);
        allocator.free(paths);
    }
    var list = std.array_list.Managed([]const u8).init(allocator);
    defer list.deinit();
    for (paths) |pp| try list.append(pp);
    if (list.items.len > 0) {
        try envvars.addPath(allocator, io, out, list.items, target_env, global, true, false);
    }
}

/// env_rm_path：从 PATH 移除 manifest 的 env_add_path。
pub fn envRmPath(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const utils.Environ,
    root: env.Root,
    m: manifest.Manifest,
    dir: []const u8,
    global: bool,
    arch: []const u8,
    out: *std.Io.Writer,
) !void {
    _ = io;
    const has = m.archSpecific("env_add_path", arch) != null;
    if (!has) return;
    const target_env = try scoopPathEnvVar(allocator, root);
    defer allocator.free(target_env);
    const paths = try envPathList(allocator, m, dir, arch, environ);
    defer {
        for (paths) |pp| allocator.free(pp);
        allocator.free(paths);
    }
    var list = std.array_list.Managed([]const u8).init(allocator);
    defer list.deinit();
    for (paths) |pp| try list.append(pp);
    if (list.items.len > 0) {
        try envvars.removePath(allocator, out, list.items, "PATH", global, false);
        try envvars.removePath(allocator, out, list.items, target_env, global, false);
    }
}

/// 粗略展开 PowerShell 字符串里的 $env:NAME 变量（对齐 ExpandString 的常见用法）。
fn expandEnvString(allocator: std.mem.Allocator, s: []const u8, environ: *const utils.Environ) ![]u8 {
    var out = std.array_list.Managed(u8).init(allocator);
    var i: usize = 0;
    while (i < s.len) {
        if (i + 5 <= s.len and std.ascii.eqlIgnoreCase(s[i .. i + 5], "$env:")) {
            var j = i + 5;
            while (j < s.len and (std.ascii.isAlphanumeric(s[j]) or s[j] == '_')) : (j += 1) {}
            const name = s[i + 5 .. j];
            if (name.len > 0) {
                if (utils.getEnv(environ, name)) |val| {
                    try out.appendSlice(val);
                    i = j;
                    continue;
                }
            }
        }
        try out.append(s[i]);
        i += 1;
    }
    return out.toOwnedSlice();
}

/// env_set：遍历 manifest.env_set 的键写入环境变量（注册表 + 当前进程）。
pub fn envSet(
    allocator: std.mem.Allocator,
    environ: *const utils.Environ,
    m: manifest.Manifest,
    global: bool,
    arch: []const u8,
    out: *std.Io.Writer,
) !void {
    const val = m.archSpecific("env_set", arch) orelse return;
    if (val != .object) return;
    var it = val.object.iterator();
    while (it.next()) |entry| {
        const name = entry.key_ptr.*;
        if (entry.value_ptr.* != .string) continue;
        const expanded = try expandEnvString(allocator, entry.value_ptr.string, environ);
        defer allocator.free(expanded);
        try out.print("Setting {s} environment variable: \x1b[34m{s}\x1b[0m = \x1b[35m{s}\x1b[0m\r\n", .{ if (global) "system" else "user", name, expanded });
        win32.regSetEnv(name, expanded, global);
        win32.setProcessEnv(name, expanded);
    }
}

/// env_rm：删除 manifest.env_set 里定义的环境变量。
pub fn envRm(
    allocator: std.mem.Allocator,
    io: std.Io,
    m: manifest.Manifest,
    global: bool,
    arch: []const u8,
    out: *std.Io.Writer,
) !void {
    _ = io;
    const val = m.archSpecific("env_set", arch) orelse return;
    if (val != .object) return;
    var it = val.object.iterator();
    while (it.next()) |entry| {
        const name = entry.key_ptr.*;
        try out.print("Removing {s} environment variable: \x1b[34m{s}\x1b[0m\r\n", .{ if (global) "system" else "user", name });
        win32.regSetEnv(name, null, global);
        win32.setProcessEnv(name, null);
        _ = allocator;
    }
}

/// find_dir_or_subdir：把 PATH 里的 dir 及其子目录挑出来。
fn findDirOrSubdir(allocator: std.mem.Allocator, path_str: []const u8, dir: []const u8) !struct { fixed: []u8, removed: std.array_list.Managed([]u8) } {
    const trimmed = std.mem.trimEnd(u8, dir, "\\");
    var fixed = std.array_list.Managed(u8).init(allocator);
    var removed = std.array_list.Managed([]u8).init(allocator);
    var first = true;
    var it = std.mem.splitScalar(u8, path_str, ';');
    while (it.next()) |seg| {
        if (seg.len == 0) continue;
        var hit = std.ascii.eqlIgnoreCase(seg, trimmed);
        if (!hit) {
            if (seg.len > trimmed.len and std.ascii.startsWithIgnoreCase(seg, trimmed) and seg[trimmed.len] == '\\') hit = true;
        }
        if (hit) {
            try removed.append(try allocator.dupe(u8, seg));
        } else {
            if (!first) try fixed.append(';');
            try fixed.appendSlice(seg);
            first = false;
        }
    }
    return .{ .fixed = try fixed.toOwnedSlice(), .removed = removed };
}

/// ensure_install_dir_not_in_path：安装程序如果偷偷把安装目录加进 PATH，就移掉。
pub fn ensureInstallDirNotInPath(
    allocator: std.mem.Allocator,
    environ: *const utils.Environ,
    dir_in: []const u8,
    global: bool,
    out: *std.Io.Writer,
) !void {
    const dir = std.mem.trimEnd(u8, dir_in, "\\");
    if (win32.regGetEnv(allocator, "PATH", global)) |path_val| {
        defer allocator.free(path_val);
        var r = try findDirOrSubdir(allocator, path_val, dir);
        defer allocator.free(r.fixed);
        defer {
            for (r.removed.items) |x| allocator.free(x);
            r.removed.deinit();
        }
        if (r.removed.items.len > 0) {
            for (r.removed.items) |rem| {
                const fp = try fsops.friendlyPath(allocator, environ, rem);
                defer allocator.free(fp);
                try out.print("Installer added '{s}' to path. Removing.\r\n", .{fp});
            }
            win32.regSetEnv("PATH", r.fixed, global);
        }
    }
    if (!global) {
        if (win32.regGetEnv(allocator, "PATH", true)) |sys_path| {
            defer allocator.free(sys_path);
            var r = try findDirOrSubdir(allocator, sys_path, dir);
            defer allocator.free(r.fixed);
            defer {
                for (r.removed.items) |x| allocator.free(x);
                r.removed.deinit();
            }
            for (r.removed.items) |rem| {
                try console.warn(out, "Installer added '{s}' to system path. You might want to remove this manually (requires admin permission).", .{rem});
            }
        }
    }
}

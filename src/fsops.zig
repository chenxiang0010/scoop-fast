//! 文件系统操作：目录创建、junction、硬链接、只读属性。
const std = @import("std");
const utils = @import("utils.zig");
const env = @import("env.zig");
const win32 = @import("win32.zig");
const envvars = @import("envvars.zig");
const console = @import("console.zig");

/// 确保目录存在（递归创建）。
pub fn ensureDir(io: std.Io, path: []const u8) void {
    if (utils.pathExists(io, path)) return;
    std.Io.Dir.createDirPath(.cwd(), io, path) catch {};
}

/// 创建目录 junction（source 指向 target）。对齐 New-DirectoryJunction。
pub fn createJunction(allocator: std.mem.Allocator, io: std.Io, source: []const u8, target: []const u8) bool {
    const argv = [_][]const u8{ "cmd.exe", "/d", "/c", "mklink", "/j", source, target };
    const res = std.process.run(allocator, io, .{
        .argv = &argv,
        .cwd = .{ .path = "." },
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
        .create_no_window = true,
    }) catch return false;
    allocator.free(res.stdout);
    allocator.free(res.stderr);
    return switch (res.term) {
        .exited => |c| c == 0,
        else => false,
    };
}

/// 安全删除 junction（只删链接本身，不碰目标内容）。
pub fn removeJunction(io: std.Io, path: []const u8) void {
    win32.setReadonly(path, false);
    if (!win32.removeDirOnly(path)) {
        // 回退：cmd rmdir 不跟随 junction
        std.Io.Dir.deleteDirAbsolute(io, path) catch {};
    }
}

/// 删除目录（普通递归或 junction）。文件直接删。
pub fn removePath(io: std.Io, path: []const u8) void {
    if (!utils.pathExists(io, path)) return;
    if (win32.isReparsePoint(path) and win32.isDirectory(path)) {
        removeJunction(io, path);
        return;
    }
    if (win32.isDirectory(path)) {
        win32.setReadonly(path, false);
        std.Io.Dir.deleteTree(.cwd(), io, path) catch {};
        return;
    }
    win32.setReadonly(path, false);
    std.Io.Dir.deleteFileAbsolute(io, path) catch {};
}

/// 移动文件或目录（目标存在时先删除目标）。对齐 Move-Item -Force。
pub fn moveItem(allocator: std.mem.Allocator, io: std.Io, from: []const u8, to: []const u8) !void {
    if (utils.pathExists(io, to)) {
        if (win32.isDirectory(to) and !win32.isReparsePoint(to)) {
            std.Io.Dir.deleteTree(.cwd(), io, to) catch {};
        } else {
            removePath(io, to);
        }
    }
    if (std.fs.path.dirname(to)) |parent| ensureDir(io, parent);
    std.Io.Dir.renameAbsolute(from, to, io) catch {
        // 跨卷时递归复制后删除
        try copyItem(allocator, io, from, to);
        removePath(io, from);
    };
}

/// 递归复制文件或目录。
pub fn copyItem(allocator: std.mem.Allocator, io: std.Io, from: []const u8, to: []const u8) !void {
    if (win32.isDirectory(from)) {
        ensureDir(io, to);
        var dir = try std.Io.Dir.openDirAbsolute(io, from, .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            const src = try std.fs.path.join(allocator, &[_][]const u8{ from, entry.name });
            defer allocator.free(src);
            const dst = try std.fs.path.join(allocator, &[_][]const u8{ to, entry.name });
            defer allocator.free(dst);
            try copyItem(allocator, io, src, dst);
        }
    } else {
        if (std.fs.path.dirname(to)) |parent| ensureDir(io, parent);
        try std.Io.Dir.copyFileAbsolute(from, to, io, .{});
    }
}

/// 取 friendly path（把 USERPROFILE 换成 ~）。对齐 friendly_path。
pub fn friendlyPath(allocator: std.mem.Allocator, environ: *const utils.Environ, path: []const u8) ![]u8 {
    const home = utils.getEnv(environ, "USERPROFILE") orelse "";
    return envvars.friendlyPath(allocator, home, path);
}

/// 建立 <app>/current junction 指向 versiondir，并输出提示。对齐 link_current。
pub fn linkCurrent(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const utils.Environ,
    root: env.Root,
    versiondir: []const u8,
    out: *std.Io.Writer,
) ![]u8 {
    if (env.configGetBool(allocator, root, "no_junction")) return allocator.dupe(u8, versiondir);
    const parent = std.fs.path.dirname(versiondir) orelse "";
    const currentdir = try std.fs.path.join(allocator, &[_][]const u8{ parent, "current" });
    errdefer allocator.free(currentdir);
    if (std.ascii.eqlIgnoreCase(currentdir, versiondir)) {
        try console.abort(out, "Error: Version 'current' is not allowed!", .{});
        return error.Abort;
    }
    const friendly_current = try friendlyPath(allocator, environ, currentdir);
    defer allocator.free(friendly_current);
    const friendly_version = try friendlyPath(allocator, environ, versiondir);
    defer allocator.free(friendly_version);
    try out.print("Linking {s} => {s}\r\n", .{ friendly_current, friendly_version });
    if (utils.pathExists(io, currentdir)) {
        if (win32.isReparsePoint(currentdir) and win32.isDirectory(currentdir)) {
            removeJunction(io, currentdir);
        } else {
            removePath(io, currentdir);
        }
    }
    if (!createJunction(allocator, io, currentdir, versiondir)) {
        try console.err(out, "Failed to create junction '{s}' -> '{s}'.", .{ currentdir, versiondir });
    }
    win32.setReadonly(currentdir, true);
    return currentdir;
}

/// 删除 <app>/current junction，返回它（若不存在返回 versiondir）。对齐 unlink_current。
pub fn unlinkCurrent(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const utils.Environ,
    root: env.Root,
    versiondir: []const u8,
    out: *std.Io.Writer,
) ![]u8 {
    if (env.configGetBool(allocator, root, "no_junction")) return allocator.dupe(u8, versiondir);
    const parent = std.fs.path.dirname(versiondir) orelse "";
    const currentdir = try std.fs.path.join(allocator, &[_][]const u8{ parent, "current" });
    if (utils.pathExists(io, currentdir)) {
        const fp = try friendlyPath(allocator, environ, currentdir);
        defer allocator.free(fp);
        try out.print("Unlinking {s}\r\n", .{fp});
        win32.setReadonly(currentdir, false);
        if (win32.isReparsePoint(currentdir) and win32.isDirectory(currentdir)) {
            removeJunction(io, currentdir);
        } else {
            removePath(io, currentdir);
        }
        return currentdir;
    }
    allocator.free(currentdir);
    return allocator.dupe(u8, versiondir);
}

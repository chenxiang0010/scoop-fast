//! PowerShell 模块链接，对齐 lib/psmodules.ps1。
const std = @import("std");
const utils = @import("utils.zig");
const env = @import("env.zig");
const manifest = @import("manifest.zig");
const fsops = @import("fsops.zig");
const console = @import("console.zig");
const win32 = @import("win32.zig");

/// 计算 modules 目录。
pub fn modulesDir(allocator: std.mem.Allocator, root: env.Root, global: bool) ![]u8 {
    return root.join(allocator, global, &[_][]const u8{"modules"});
}

/// 从 manifest.psmodule 取 name。
fn psmoduleName(m: manifest.Manifest) ?[]const u8 {
    const v = m.field("psmodule") orelse return null;
    if (v != .object) return null;
    const n = v.object.get("name") orelse return null;
    if (n != .string or n.string.len == 0) return null;
    return n.string;
}

/// 确保目录在 PSModulePath（注册表 + 当前进程）。
fn ensureInPsModulePath(
    allocator: std.mem.Allocator,
    environ: *const utils.Environ,
    dir: []const u8,
    global: bool,
    out: *std.Io.Writer,
) !void {
    const path_owned = win32.regGetEnv(allocator, "PSModulePath", global);
    defer if (path_owned) |p| allocator.free(p);
    var path: []const u8 = path_owned orelse "";
    if (!global and path_owned == null) {
        const home = utils.getEnv(environ, "USERPROFILE") orelse "";
        path = try std.fs.path.join(allocator, &[_][]const u8{ home, "Documents", "WindowsPowerShell", "Modules" });
        defer allocator.free(path);
    }
    if (!utils.containsIgnoreCase(path, dir)) {
        const fp = try fsops.friendlyPath(allocator, environ, dir);
        defer allocator.free(fp);
        try out.print("Adding {s} to {s} PowerShell module path.\r\n", .{ fp, if (global) "global" else "your" });
        const new_val = if (path.len > 0) try std.fmt.allocPrint(allocator, "{s};{s}", .{ dir, path }) else try allocator.dupe(u8, dir);
        defer allocator.free(new_val);
        win32.regSetEnv("PSModulePath", new_val, global);
        win32.setProcessEnv("PSModulePath", new_val);
    }
}

/// install_psmodule：把模块名 junction 到 app 目录。
pub fn installPsmodule(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const utils.Environ,
    root: env.Root,
    m: manifest.Manifest,
    dir: []const u8,
    global: bool,
    out: *std.Io.Writer,
) !void {
    const pv = m.field("psmodule") orelse return;
    if (pv != .object) return;
    const name_opt = psmoduleName(m);
    if (name_opt == null) {
        try console.abort(out, "Invalid manifest: The 'name' property is missing from 'psmodule'.", .{});
        return error.Abort;
    }
    const name = name_opt.?;
    const targetdir = try modulesDir(allocator, root, global);
    defer allocator.free(targetdir);
    fsops.ensureDir(io, targetdir);
    try ensureInPsModulePath(allocator, environ, targetdir, global, out);
    const linkfrom = try std.fs.path.join(allocator, &[_][]const u8{ targetdir, name });
    defer allocator.free(linkfrom);
    try out.print("Installing PowerShell module '{s}'\r\n", .{name});
    const fp_link = try fsops.friendlyPath(allocator, environ, linkfrom);
    defer allocator.free(fp_link);
    const fp_dir = try fsops.friendlyPath(allocator, environ, dir);
    defer allocator.free(fp_dir);
    try out.print("Linking {s} => {s}\r\n", .{ fp_link, fp_dir });
    if (utils.pathExists(io, linkfrom)) {
        try console.warn(out, "{s} already exists. It will be replaced.", .{fp_link});
        if (win32.isReparsePoint(linkfrom)) {
            win32.setReadonly(linkfrom, false);
            fsops.removeJunction(io, linkfrom);
        } else fsops.removePath(io, linkfrom);
    }
    _ = fsops.createJunction(allocator, io, linkfrom, dir);
}

/// uninstall_psmodule：移除模块 junction。
pub fn uninstallPsmodule(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const utils.Environ,
    root: env.Root,
    m: manifest.Manifest,
    global: bool,
    out: *std.Io.Writer,
) !void {
    const pv = m.field("psmodule") orelse return;
    if (pv != .object) return;
    const name_opt = psmoduleName(m);
    if (name_opt == null) return;
    const name = name_opt.?;
    try out.print("Uninstalling PowerShell module '{s}'.\r\n", .{name});
    const targetdir = try modulesDir(allocator, root, global);
    defer allocator.free(targetdir);
    const linkfrom = try std.fs.path.join(allocator, &[_][]const u8{ targetdir, name });
    defer allocator.free(linkfrom);
    if (utils.pathExists(io, linkfrom)) {
        const fp = try fsops.friendlyPath(allocator, environ, linkfrom);
        defer allocator.free(fp);
        try out.print("Removing {s}\r\n", .{fp});
        if (win32.isReparsePoint(linkfrom)) {
            win32.setReadonly(linkfrom, false);
            fsops.removeJunction(io, linkfrom);
        } else fsops.removePath(io, linkfrom);
    }
}

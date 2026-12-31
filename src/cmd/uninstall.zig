//! scoop uninstall，对齐 libexec/scoop-uninstall.ps1。
const std = @import("std");
const utils = @import("../utils.zig");
const env = @import("../env.zig");
const paths_mod = @import("../paths.zig");
const getopt = @import("../getopt.zig");
const console = @import("../console.zig");
const buckets = @import("../buckets.zig");
const engine = @import("../install_engine.zig");
const shortcuts = @import("../shortcuts.zig");
const env_ops = @import("../env_ops.zig");
const persist = @import("../persist.zig");
const psmodules = @import("../psmodules.zig");
const fsops = @import("../fsops.zig");
const install_info = @import("../install_info.zig");
const win32 = @import("../win32.zig");
const install_cmd = @import("install.zig");
const envvars = @import("../envvars.zig");

/// 删除目录下所有文件/子目录（递归），保留目录本身不存在。
fn removeTree(io: std.Io, path: []const u8) void {
    fsops.removePath(io, path);
}

/// 列出目录里非 current 的子项名字。
fn listVersions(allocator: std.mem.Allocator, io: std.Io, app_dir: []const u8, out: *std.array_list.Managed([]u8)) !void {
    if (!utils.pathExists(io, app_dir)) return;
    var d = try std.Io.Dir.openDirAbsolute(io, app_dir, .{ .iterate = true });
    defer d.close(io);
    var it = d.iterate();
    while (try it.next(io)) |entry| {
        if (std.ascii.eqlIgnoreCase(entry.name, "current")) continue;
        try out.append(try allocator.dupe(u8, entry.name));
    }
}

/// 删除目录里除指定名字外的全部子项。
fn removeChildrenExcept(allocator: std.mem.Allocator, io: std.Io, dir_path: []const u8, keep: []const u8) !void {
    if (!utils.pathExists(io, dir_path)) return;
    var d = std.Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true }) catch return;
    defer d.close(io);
    var names = std.array_list.Managed([]u8).init(allocator);
    defer {
        for (names.items) |n| allocator.free(n);
        names.deinit();
    }
    var it = d.iterate();
    while (try it.next(io)) |entry| {
        if (std.ascii.eqlIgnoreCase(entry.name, keep)) continue;
        try names.append(try allocator.dupe(u8, entry.name));
    }
    for (names.items) |n| {
        const full = try std.fs.path.join(allocator, &[_][]const u8{ dir_path, n });
        defer allocator.free(full);
        fsops.removePath(io, full);
    }
}

/// 列出已安装 app 名。
fn installedApps(allocator: std.mem.Allocator, io: std.Io, p: paths_mod.Paths, global: bool) !std.array_list.Managed([]u8) {
    var out = std.array_list.Managed([]u8).init(allocator);
    const dir_path = p.appsDir(global);
    if (!utils.pathExists(io, dir_path)) return out;
    var d = std.Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true }) catch return out;
    defer d.close(io);
    var it = d.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .directory) continue;
        const cur = try std.fs.path.join(allocator, &[_][]const u8{ dir_path, entry.name, "current" });
        defer allocator.free(cur);
        if (utils.pathExists(io, cur)) try out.append(try allocator.dupe(u8, entry.name));
    }
    return out;
}

/// 卸载 scoop 自身和所有应用，对齐 bin/uninstall.ps1。
fn uninstallScoop(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const utils.Environ,
    root: env.Root,
    p: paths_mod.Paths,
    global_flag: bool,
    purge: bool,
    out: *std.Io.Writer,
) !u8 {
    if (purge) {
        try console.warn(out, "This will uninstall Scoop, all the programs that have been installed with Scoop and all persisted data!", .{});
    } else {
        try console.warn(out, "This will uninstall Scoop and all the programs that have been installed with Scoop!", .{});
    }
    try out.writeAll("Are you sure? (yN): ");
    try out.flush();
    const stdin_data = try win32.readStdinAll(allocator);
    defer allocator.free(stdin_data);
    var answer: []const u8 = "";
    if (stdin_data.len > 0) {
        const end = std.mem.indexOfAny(u8, stdin_data, "\r\n") orelse stdin_data.len;
        answer = std.mem.trim(u8, stdin_data[0..end], " \t");
    }
    if (!(answer.len > 0 and (answer[0] == 'y' or answer[0] == 'Y'))) return 0;

    var errors = false;
    var globals_to_do = std.array_list.Managed(struct { app: []u8, global: bool }).init(allocator);
    defer {
        for (globals_to_do.items) |x| allocator.free(x.app);
        globals_to_do.deinit();
    }
    if (global_flag) {
        var gl = try installedApps(allocator, io, p, true);
        defer gl.deinit();
        for (gl.items) |a| try globals_to_do.append(.{ .app = try allocator.dupe(u8, a), .global = true });
    }
    var local = try installedApps(allocator, io, p, false);
    defer local.deinit();
    for (local.items) |a| try globals_to_do.append(.{ .app = try allocator.dupe(u8, a), .global = false });

    for (globals_to_do.items) |item| {
        const app = item.app;
        const global = item.global;
        const version_opt = install_cmd.currentVersion(allocator, io, p, app, global);
        if (version_opt == null) continue;
        const version = version_opt.?;
        defer allocator.free(version);
        const dir = try p.versionDir(allocator, app, version, global);
        defer allocator.free(dir);
        var manifest_opt = try install_info.loadInstalledManifest(allocator, io, dir);
        defer if (manifest_opt) |*m| m.deinit();
        var info = try install_info.load(allocator, io, dir);
        defer info.deinit(allocator);
        const arch = info.architecture orelse "64bit";
        const persist_dir = try p.persistDir(allocator, app);
        defer allocator.free(persist_dir);
        try out.print("Uninstalling '{s}'\r\n", .{app});
        if (manifest_opt) |m| {
            engine.invokeInstaller(allocator, io, m, "uninstaller", dir, arch, app, global, out) catch {};
            engine.rmShims(allocator, io, p, app, m, global, arch, out) catch {};
        }
        const refdir = try fsops.unlinkCurrent(allocator, io, environ, root, dir, out);
        defer allocator.free(refdir);
        if (manifest_opt) |m| {
            try env_ops.envRmPath(allocator, io, environ, root, m, refdir, global, arch, out);
            try env_ops.envRm(allocator, io, m, global, arch, out);
        }
        const app_dir = try p.appDir(allocator, app, global);
        defer allocator.free(app_dir);
        if (utils.pathExists(io, app_dir)) {
            fsops.removePath(io, app_dir);
            if (utils.pathExists(io, app_dir)) {
                errors = true;
                const fp = try fsops.friendlyPath(allocator, environ, app_dir);
                defer allocator.free(fp);
                try console.warn(out, "Couldn't remove {s}", .{fp});
            }
        }
    }
    if (errors) {
        try console.abort(out, "Not all apps could be deleted. Try again or restart.", .{});
        return 1;
    }
    if (purge) {
        fsops.removePath(io, root.home);
        if (global_flag) fsops.removePath(io, root.global);
    } else {
        removeChildrenExcept(allocator, io, root.home, "persist") catch {};
        if (global_flag) removeChildrenExcept(allocator, io, root.global, "persist") catch {};
    }
    const shimdir = if (global_flag) p.shims_global else p.shims;
    try envvars.removePath(allocator, out, &[_][]const u8{shimdir}, "PATH", global_flag, false);
    if (env.configGetBool(allocator, root, "use_isolated_path")) {
        const var_ref = try std.fmt.allocPrint(allocator, "%{s}%", .{try env_ops.scoopPathEnvVar(allocator, root)});
        defer allocator.free(var_ref);
        try envvars.removePath(allocator, out, &[_][]const u8{var_ref}, "PATH", global_flag, false);
    }
    try console.success(out, "Scoop has been uninstalled.", .{});
    return 0;
}

/// 主入口。
pub fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const utils.Environ,
    rest: []const []const u8,
    out: *std.Io.Writer,
) !u8 {
    var g = try getopt.parse(allocator, rest, .{ .short = "gp", .long = &.{ "global", "purge" } });
    defer g.deinit(allocator);
    if (g.err) |e| {
        try console.err(out, "scoop uninstall: {s}", .{e});
        return 1;
    }
    const global_opt = g.has("g") or g.has("global");
    const purge = g.has("p") or g.has("purge");
    if (g.rem.len == 0) {
        try console.err(out, "<app> missing", .{});
        try out.writeAll("Usage: scoop uninstall <app> [options]\r\n");
        return 1;
    }
    if (global_opt and !win32.isAdmin()) {
        try console.err(out, "You need admin rights to uninstall global apps.", .{});
        return 1;
    }
    const debug = utils.DebugLogger.init(io, false);
    var root = try env.resolveRoot(allocator, io, environ, debug);
    defer root.deinit();
    var p = try paths_mod.Paths.init(allocator, root);
    defer p.deinit();

    for (g.rem) |app_in| {
        if (std.mem.eql(u8, app_in, "scoop")) {
            return try uninstallScoop(allocator, io, environ, root, p, global_opt, purge, out);
        }
        const parsed = buckets.parseApp(app_in);
        const app = parsed.app;
        var global = global_opt;
        if (!global) {
            if (!install_cmd.isInstalled(allocator, io, p, app, false) and install_cmd.isInstalled(allocator, io, p, app, true)) {
                global = true;
            }
        }
        const app_dir = try p.appDir(allocator, app, global);
        defer allocator.free(app_dir);
        const version_opt = install_cmd.currentVersion(allocator, io, p, app, global);
        if (version_opt == null) {
            try console.err(out, "'{s}' isn't installed", .{app});
            continue;
        }
        const version = version_opt.?;
        defer allocator.free(version);

        try out.print("Uninstalling '{s}' ({s}).\r\n", .{ app, version });
        const dir = try p.versionDir(allocator, app, version, global);
        defer allocator.free(dir);
        const persist_dir = try p.persistDir(allocator, app);
        defer allocator.free(persist_dir);

        var manifest_opt = try install_info.loadInstalledManifest(allocator, io, dir);
        defer if (manifest_opt) |*m| m.deinit();
        var info = try install_info.load(allocator, io, dir);
        defer info.deinit(allocator);
        const arch = info.architecture orelse "64bit";

        if (manifest_opt) |m| {
            engine.runHookScript(allocator, io, m, "pre_uninstall", arch, dir, dir, persist_dir, app, global, out) catch {};
            if (try engine.testRunningProcess(allocator, io, root, app_dir, app, out)) continue;
            engine.invokeInstaller(allocator, io, m, "uninstaller", dir, arch, app, global, out) catch {};
            engine.rmShims(allocator, io, p, app, m, global, arch, out) catch {};
            shortcuts.rmStartMenuShortcuts(allocator, io, environ, m, global, arch, out) catch {};
        }

        const refdir = try fsops.unlinkCurrent(allocator, io, environ, root, dir, out);
        defer allocator.free(refdir);

        if (manifest_opt) |m| {
            try psmodules.uninstallPsmodule(allocator, io, environ, root, m, global, out);
            try env_ops.envRmPath(allocator, io, environ, root, m, refdir, global, arch, out);
            try env_ops.envRm(allocator, io, m, global, arch, out);
            persist.unlinkPersistData(io, m, dir);
        }
        removeTree(io, dir);
        if (manifest_opt) |m| {
            engine.runHookScript(allocator, io, m, "post_uninstall", arch, dir, dir, persist_dir, app, global, out) catch {};
        }

        // 删除旧版本
        var olds = std.array_list.Managed([]u8).init(allocator);
        defer {
            for (olds.items) |o| allocator.free(o);
            olds.deinit();
        }
        try listVersions(allocator, io, app_dir, &olds);
        for (olds.items) |old_ver| {
            try out.print("Removing older version ({s}).\r\n", .{old_ver});
            const old_dir = try p.versionDir(allocator, app, old_ver, global);
            defer allocator.free(old_dir);
            if (manifest_opt) |m| persist.unlinkPersistData(io, m, old_dir);
            removeTree(io, old_dir);
        }
        const cur_dir = try std.fs.path.join(allocator, &[_][]const u8{ app_dir, "current" });
        defer allocator.free(cur_dir);
        if (utils.pathExists(io, cur_dir)) {
            if (win32.isReparsePoint(cur_dir)) fsops.removeJunction(io, cur_dir) else removeTree(io, cur_dir);
        }
        // 空目录时删除 appdir
        if (utils.pathExists(io, app_dir)) {
            var empty = true;
            if (std.Io.Dir.openDirAbsolute(io, app_dir, .{ .iterate = true })) |d| {
                var dd = d;
                defer dd.close(io);
                var it = dd.iterate();
                if ((it.next(io) catch null) != null) empty = false;
            } else |_| {}
            if (empty) removeTree(io, app_dir);
        }
        if (purge) {
            try out.writeAll("Removing persisted data.\r\n");
            if (utils.pathExists(io, persist_dir)) removeTree(io, persist_dir);
        }
        try console.success(out, "'{s}' was uninstalled.", .{app});
    }
    return 0;
}

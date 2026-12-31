//! scoop cleanup，对齐 libexec/scoop-cleanup.ps1。
const std = @import("std");
const utils = @import("../utils.zig");
const env = @import("../env.zig");
const paths_mod = @import("../paths.zig");
const getopt = @import("../getopt.zig");
const console = @import("../console.zig");
const buckets = @import("../buckets.zig");
const persist = @import("../persist.zig");
const fsops = @import("../fsops.zig");
const install_info = @import("../install_info.zig");
const manifest_ext = @import("../manifest_ext.zig");
const win32 = @import("../win32.zig");
const install_cmd = @import("install.zig");

/// 列出已安装的 app 名（有 current 目录）。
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
    std.mem.sort([]u8, out.items, {}, struct {
        fn less(_: void, a: []u8, b: []u8) bool {
            return std.ascii.lessThanIgnoreCase(a, b);
        }
    }.less);
    return out;
}

/// 清理单个 app。
fn cleanupApp(
    allocator: std.mem.Allocator,
    io: std.Io,
    p: paths_mod.Paths,
    app: []const u8,
    global: bool,
    verbose: bool,
    cache: bool,
    cache_dir: []const u8,
    out: *std.Io.Writer,
) !void {
    const cur_opt = install_cmd.currentVersion(allocator, io, p, app, global);
    defer if (cur_opt) |c| allocator.free(c);
    if (cache) {
        if (std.Io.Dir.openDirAbsolute(io, cache_dir, .{ .iterate = true })) |d| {
            var dd = d;
            defer dd.close(io);
            var it = dd.iterate();
            var prefix_buf = std.Io.Writer.Allocating.init(allocator);
            defer prefix_buf.deinit();
            try prefix_buf.writer.print("{s}#", .{app});
            var keep_buf = std.Io.Writer.Allocating.init(allocator);
            defer keep_buf.deinit();
            try keep_buf.writer.print("{s}#{s}#", .{ app, cur_opt orelse "" });
            while (it.next(io) catch null) |entry| {
                if (!std.ascii.startsWithIgnoreCase(entry.name, prefix_buf.written())) continue;
                if (std.ascii.startsWithIgnoreCase(entry.name, keep_buf.written())) continue;
                const fp = try std.fs.path.join(allocator, &[_][]const u8{ cache_dir, entry.name });
                defer allocator.free(fp);
                std.Io.Dir.deleteFileAbsolute(io, fp) catch {};
            }
        } else |_| {}
    }
    const app_dir = try p.appDir(allocator, app, global);
    defer allocator.free(app_dir);
    var versions = std.array_list.Managed([]u8).init(allocator);
    defer {
        for (versions.items) |v| allocator.free(v);
        versions.deinit();
    }
    if (std.Io.Dir.openDirAbsolute(io, app_dir, .{ .iterate = true })) |d| {
        var dd = d;
        defer dd.close(io);
        var it = dd.iterate();
        while (it.next(io) catch null) |entry| {
            if (std.ascii.eqlIgnoreCase(entry.name, "current")) continue;
            if (cur_opt) |c| if (std.ascii.eqlIgnoreCase(entry.name, c)) continue;
            try versions.append(try allocator.dupe(u8, entry.name));
        }
    } else |_| {}
    if (versions.items.len == 0) {
        if (verbose) try console.success(out, "{s} is already clean", .{app});
        return;
    }
    const msg = try std.fmt.allocPrint(allocator, "Removing {s}:", .{app});
    defer allocator.free(msg);
    try console.writeText(out, .yellow, console.useColor(), msg);
    for (versions.items) |ver| {
        const vmsg = try std.fmt.allocPrint(allocator, " {s}", .{ver});
        defer allocator.free(vmsg);
        try console.writeText(out, .yellow, console.useColor(), vmsg);
        const dir = try p.versionDir(allocator, app, ver, global);
        defer allocator.free(dir);
        if (install_info.loadInstalledManifest(allocator, io, dir) catch null) |m_val| {
            var m = m_val;
            persist.unlinkPersistData(io, m, dir);
            m.deinit();
        }
        fsops.removePath(io, dir);
    }
    // 只剩 current 链接时删掉，若 appdir 空了也删掉
    var left_count: usize = 0;
    var only_current = false;
    if (std.Io.Dir.openDirAbsolute(io, app_dir, .{ .iterate = true })) |d| {
        var dd = d;
        defer dd.close(io);
        var it = dd.iterate();
        while (it.next(io) catch null) |entry| {
            left_count += 1;
            only_current = std.ascii.eqlIgnoreCase(entry.name, "current");
        }
    } else |_| {}
    if (left_count == 1 and only_current) {
        const cur = try std.fs.path.join(allocator, &[_][]const u8{ app_dir, "current" });
        defer allocator.free(cur);
        if (win32.isReparsePoint(cur)) {
            win32.setReadonly(cur, false);
            fsops.removeJunction(io, cur);
        }
        left_count = 0;
    }
    if (left_count == 0) fsops.removePath(io, app_dir);
    try out.writeAll("\r\n");
}

/// 主入口。
pub fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const utils.Environ,
    rest: []const []const u8,
    out: *std.Io.Writer,
) !u8 {
    var g = try getopt.parse(allocator, rest, .{ .short = "agk", .long = &.{ "all", "global", "cache" } });
    defer g.deinit(allocator);
    if (g.err) |e| {
        try console.err(out, "scoop cleanup: {s}", .{e});
        return 1;
    }
    const global = g.has("g") or g.has("global");
    const cache = g.has("k") or g.has("cache");
    const all = g.has("a") or g.has("all");
    if (g.rem.len == 0 and !all) {
        try console.err(out, "<app> missing", .{});
        return 1;
    }
    if (global and !win32.isAdmin()) {
        try console.err(out, "you need admin rights to cleanup global apps", .{});
        return 1;
    }
    const debug = utils.DebugLogger.init(io, false);
    var root = try env.resolveRoot(allocator, io, environ, debug);
    defer root.deinit();
    var p = try paths_mod.Paths.init(allocator, root);
    defer p.deinit();
    const cache_dir = try manifest_ext.cacheDir(allocator, root, environ);
    defer allocator.free(cache_dir);

    var verbose = false;
    var targets = std.array_list.Managed(struct { app: []u8, global: bool }).init(allocator);
    defer {
        for (targets.items) |t| allocator.free(t.app);
        targets.deinit();
    }
    const is_all = all or (g.rem.len > 0 and std.mem.eql(u8, g.rem[0], "*"));
    if (is_all) {
        verbose = false;
        var local_apps = try installedApps(allocator, io, p, false);
        defer local_apps.deinit();
        for (local_apps.items) |a| try targets.append(.{ .app = try allocator.dupe(u8, a), .global = false });
        if (global) {
            var global_apps = try installedApps(allocator, io, p, true);
            defer global_apps.deinit();
            for (global_apps.items) |a| try targets.append(.{ .app = try allocator.dupe(u8, a), .global = true });
        }
    } else {
        verbose = true;
        for (g.rem) |app_in| {
            const parsed = buckets.parseApp(app_in);
            if (!install_cmd.isInstalled(allocator, io, p, parsed.app, global)) {
                try console.err(out, "'{s}' isn't installed", .{parsed.app});
                continue;
            }
            try targets.append(.{ .app = try allocator.dupe(u8, parsed.app), .global = global });
        }
    }
    for (targets.items) |t| {
        cleanupApp(allocator, io, p, t.app, t.global, verbose, cache, cache_dir, out) catch {};
    }
    if (cache) {
        if (std.Io.Dir.openDirAbsolute(io, cache_dir, .{ .iterate = true })) |d| {
            var dd = d;
            defer dd.close(io);
            var it = dd.iterate();
            while (it.next(io) catch null) |entry| {
                if (std.ascii.endsWithIgnoreCase(entry.name, ".download")) {
                    const fp = try std.fs.path.join(allocator, &[_][]const u8{ cache_dir, entry.name });
                    defer allocator.free(fp);
                    std.Io.Dir.deleteFileAbsolute(io, fp) catch {};
                }
            }
        } else |_| {}
    }
    if (!verbose) try console.success(out, "Everything is shiny now!", .{});
    return 0;
}

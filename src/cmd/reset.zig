//! scoop reset，对齐 libexec/scoop-reset.ps1。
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
const fsops = @import("../fsops.zig");
const install_info = @import("../install_info.zig");
const win32 = @import("../win32.zig");
const install_cmd = @import("install.zig");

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

/// 重置单个 app。
fn resetApp(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const utils.Environ,
    root: env.Root,
    p: paths_mod.Paths,
    app: []const u8,
    global: bool,
    explicit_global: bool,
    out: *std.Io.Writer,
) !void {
    var g = global;
    if (!explicit_global and install_cmd.isInstalled(allocator, io, p, app, true)) g = true;
    if (std.mem.eql(u8, app, "scoop")) return;
    if (!install_cmd.isInstalled(allocator, io, p, app, g)) {
        try console.err(out, "'{s}' isn't installed", .{app});
        return;
    }
    const version_opt = install_cmd.currentVersion(allocator, io, p, app, g);
    const version = version_opt orelse return;
    defer allocator.free(version);
    const original_dir = try p.versionDir(allocator, app, version, g);
    defer allocator.free(original_dir);
    var manifest_opt = try install_info.loadInstalledManifest(allocator, io, original_dir);
    defer if (manifest_opt) |*m| m.deinit();
    const m = manifest_opt orelse {
        try console.err(out, "'{s} ({s})' isn't installed", .{ app, version });
        return;
    };
    if (g and !win32.isAdmin()) {
        try console.warn(out, "'{s}' ({s}) is a global app. You need admin rights to reset it. Skipping.", .{ app, version });
        return;
    }
    try out.print("Resetting {s} ({s}).\r\n", .{ app, version });
    {
        const app_dir = try p.appDir(allocator, app, g);
        defer allocator.free(app_dir);
        if (try engine.testRunningProcess(allocator, io, root, app_dir, app, out)) return;
    }
    const persist_dir = try p.persistDir(allocator, app);
    defer allocator.free(persist_dir);
    var info = try install_info.load(allocator, io, original_dir);
    defer info.deinit(allocator);
    const arch = info.architecture orelse "64bit";

    const dir = try fsops.linkCurrent(allocator, io, environ, root, original_dir, out);
    defer allocator.free(dir);
    try engine.createShims(allocator, io, root, p, m, dir, g, arch, original_dir, persist_dir, out);
    try shortcuts.createStartMenuShortcuts(allocator, io, m, dir, g, arch, original_dir, persist_dir, out);
    try env_ops.envRmPath(allocator, io, environ, root, m, dir, g, arch, out);
    try env_ops.envRm(allocator, io, m, g, arch, out);
    try env_ops.envAddPath(allocator, io, environ, root, m, dir, g, arch, out);
    try env_ops.envSet(allocator, environ, m, g, arch, out);
    persist.unlinkPersistData(io, m, original_dir);
    try persist.persistData(allocator, io, m, original_dir, persist_dir, out);
    persist.persistPermission(allocator, io, root, m, g);
}

/// 主入口。
pub fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const utils.Environ,
    rest: []const []const u8,
    out: *std.Io.Writer,
) !u8 {
    var g = try getopt.parse(allocator, rest, .{ .short = "a", .long = &.{"all"} });
    defer g.deinit(allocator);
    if (g.err) |e| {
        try console.err(out, "scoop reset: {s}", .{e});
        return 1;
    }
    const all = g.has("a") or g.has("all");
    if (g.rem.len == 0 and !all) {
        try console.err(out, "<app> missing", .{});
        return 1;
    }
    const debug = utils.DebugLogger.init(io, false);
    var root = try env.resolveRoot(allocator, io, environ, debug);
    defer root.deinit();
    var p = try paths_mod.Paths.init(allocator, root);
    defer p.deinit();
    if (all or (g.rem.len > 0 and std.mem.eql(u8, g.rem[0], "*"))) {
        var local = try installedApps(allocator, io, p, false);
        defer local.deinit();
        for (local.items) |a| {
            try resetApp(allocator, io, environ, root, p, a, false, true, out);
        }
        var glob = try installedApps(allocator, io, p, true);
        defer glob.deinit();
        for (glob.items) |a| {
            try resetApp(allocator, io, environ, root, p, a, true, true, out);
        }
    } else {
        for (g.rem) |app_in| {
            const parsed = buckets.parseApp(app_in);
            try resetApp(allocator, io, environ, root, p, parsed.app, false, false, out);
        }
    }
    return 0;
}

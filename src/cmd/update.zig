//! scoop update，对齐 libexec/scoop-update.ps1 的核心流程。
const std = @import("std");
const utils = @import("../utils.zig");
const env = @import("../env.zig");
const paths_mod = @import("../paths.zig");
const manifest = @import("../manifest.zig");
const manifest_lookup = @import("../manifest_lookup.zig");
const manifest_ext = @import("../manifest_ext.zig");
const download = @import("../download.zig");
const engine = @import("../install_engine.zig");
const shortcuts = @import("../shortcuts.zig");
const env_ops = @import("../env_ops.zig");
const persist = @import("../persist.zig");
const fsops = @import("../fsops.zig");
const install_info = @import("../install_info.zig");
const console = @import("../console.zig");
const getopt = @import("../getopt.zig");
const buckets = @import("../buckets.zig");
const arch_mod = @import("../arch.zig");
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
    std.mem.sort([]u8, out.items, {}, struct {
        fn less(_: void, a: []u8, b: []u8) bool {
            return std.ascii.lessThanIgnoreCase(a, b);
        }
    }.less);
    return out;
}

/// 在 cache 下载并校验哈希，对齐 update 里的下载段。
fn downloadAndCheckCache(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const utils.Environ,
    root: env.Root,
    app: []const u8,
    version: []const u8,
    m: manifest.Manifest,
    arch: []const u8,
    check_hash: bool,
    out: *std.Io.Writer,
) !bool {
    const cache_dir = try manifest_ext.cacheDir(allocator, root, environ);
    defer allocator.free(cache_dir);
    const urls = try manifest_ext.archList(allocator, m, "url", arch);
    defer manifest_ext.freeStrings(allocator, urls);
    const cookie_val = m.field("cookie");
    const cookie: ?[]const u8 = if (cookie_val) |cv| (if (cv == .string) cv.string else null) else null;
    for (urls) |url| {
        download.cachedDownload(allocator, io, out, cache_dir, app, version, url, null, cookie, true) catch {
            try console.err(out, "URL {s} is not valid", .{url});
            return false;
        };
        if (check_hash) {
            const h = try download.hashForUrl(allocator, m, url, arch);
            defer if (h) |hh| allocator.free(hh);
            const cached = try download.cachePath(allocator, io, cache_dir, app, version, url);
            defer allocator.free(cached);
            var app_label = std.Io.Writer.Allocating.init(allocator);
            defer app_label.deinit();
            try app_label.writer.print("{s}", .{app});
            const ok = try download.checkHash(allocator, io, out, cached, h, app_label.written(), url);
            if (!ok) {
                std.Io.Dir.deleteFileAbsolute(io, cached) catch {};
                return false;
            }
        }
    }
    return true;
}

/// 更新单个 app。
fn updateApp(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const utils.Environ,
    root: env.Root,
    p: paths_mod.Paths,
    app: []const u8,
    global: bool,
    force: bool,
    quiet: bool,
    use_cache: bool,
    check_hash: bool,
    out: *std.Io.Writer,
) !void {
    const old_opt = install_cmd.currentVersion(allocator, io, p, app, global);
    if (old_opt == null) return;
    const old_version = old_opt.?;
    defer allocator.free(old_version);
    const old_dir = try p.versionDir(allocator, app, old_version, global);
    defer allocator.free(old_dir);
    var old_manifest_opt = try install_info.loadInstalledManifest(allocator, io, old_dir);
    defer if (old_manifest_opt) |*m| m.deinit();
    var info = try install_info.load(allocator, io, old_dir);
    defer info.deinit(allocator);
    const old_arch = info.architecture orelse arch_mod.defaultArchitecture(allocator, root, environ).name();
    const arch = try allocator.dupe(u8, old_arch);
    defer allocator.free(arch);

    // 解析新 manifest：优先 bucket，其次 url，否则按 app 查找
    var spec_buf = std.Io.Writer.Allocating.init(allocator);
    defer spec_buf.deinit();
    if (info.bucket) |b| {
        try spec_buf.writer.print("{s}/{s}", .{ b, app });
    } else if (info.url) |u| {
        try spec_buf.writer.writeAll(u);
    } else {
        try spec_buf.writer.writeAll(app);
    }
    var res = try manifest_lookup.resolve(allocator, io, environ, p, spec_buf.written());
    defer res.deinit();
    const m_opt = res.manifest;
    if (m_opt == null) {
        try console.err(out, "No manifest available for '{s}'.", .{app});
        return;
    }
    const m = m_opt.?;
    var version: []u8 = undefined;
    if (std.mem.eql(u8, m.str("version") orelse "", "nightly")) {
        version = try manifest_ext.nightlyVersion(allocator, out, quiet);
    } else {
        version = try allocator.dupe(u8, m.str("version") orelse "");
    }
    defer allocator.free(version);
    if (!force and std.mem.eql(u8, old_version, version)) {
        if (!quiet) try console.warn(out, "The latest version of '{s}' ({s}) is already installed.", .{ app, version });
        return;
    }
    if (version.len == 0) {
        try console.err(out, "No manifest available for '{s}'.", .{app});
        return;
    }
    try out.print("Updating '{s}' ({s} -> {s})\r\n", .{ app, old_version, version });
    try out.writeAll("Downloading new version\r\n");
    var check_hash_eff = check_hash;
    if (std.mem.eql(u8, m.str("version") orelse "", "nightly")) check_hash_eff = false;
    if (!try downloadAndCheckCache(allocator, io, environ, root, app, version, m, arch, check_hash_eff, out)) return;

    const persist_dir = try p.persistDir(allocator, app);
    defer allocator.free(persist_dir);
    if (old_manifest_opt) |m_old| {
        engine.runHookScript(allocator, io, m_old, "pre_uninstall", arch, old_dir, old_dir, persist_dir, app, global, out) catch {};
    }
    try out.print("Uninstalling '{s}' ({s})\r\n", .{ app, old_version });
    if (old_manifest_opt) |m_old| {
        engine.invokeInstaller(allocator, io, m_old, "uninstaller", old_dir, arch, app, global, out) catch {};
        engine.rmShims(allocator, io, p, app, m_old, global, arch, out) catch {};
    }
    const refdir = try fsops.unlinkCurrent(allocator, io, environ, root, old_dir, out);
    defer allocator.free(refdir);
    if (old_manifest_opt) |m_old| {
        try env_ops.envRmPath(allocator, io, environ, root, m_old, refdir, global, arch, out);
        try env_ops.envRm(allocator, io, m_old, global, arch, out);
    }
    if (force and std.mem.eql(u8, old_version, version)) {
        // 重命名旧目录为 _version.old
        const parent = std.fs.path.dirname(old_dir) orelse "";
        const base = try std.fmt.allocPrint(allocator, "_{s}.old", .{version});
        defer allocator.free(base);
        var target = try std.fs.path.join(allocator, &[_][]const u8{ parent, base });
        var counter: usize = 1;
        while (utils.pathExists(io, target)) : (counter += 1) {
            allocator.free(target);
            target = try std.fmt.allocPrint(allocator, "{s}\\{s}({d})", .{ parent, base, counter });
        }
        defer allocator.free(target);
        fsops.moveItem(allocator, io, old_dir, target) catch {};
    } else {
        fsops.removePath(io, old_dir);
    }
    if (old_manifest_opt) |m_old| {
        engine.runHookScript(allocator, io, m_old, "post_uninstall", arch, old_dir, old_dir, persist_dir, app, global, out) catch {};
    }
    const install_spec = spec_buf.written();
    _ = try engine.installApp(allocator, io, environ, root, p, install_spec, arch, global, use_cache, false, out);
}

/// 主入口。
pub fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const utils.Environ,
    rest: []const []const u8,
    out: *std.Io.Writer,
) !u8 {
    var g = try getopt.parse(allocator, rest, .{ .short = "gfiksqa", .long = &.{ "global", "force", "independent", "no-cache", "skip-hash-check", "quiet", "all" } });
    defer g.deinit(allocator);
    if (g.err) |e| {
        try console.err(out, "scoop update: {s}", .{e});
        return 1;
    }
    const global = g.has("g") or g.has("global");
    const force = g.has("f") or g.has("force");
    const check_hash = !(g.has("s") or g.has("skip-hash-check"));
    const use_cache = !(g.has("k") or g.has("no-cache"));
    const quiet = g.has("q") or g.has("quiet");
    const all = g.has("a") or g.has("all");
    const debug = utils.DebugLogger.init(io, false);
    var root = try env.resolveRoot(allocator, io, environ, debug);
    defer root.deinit();
    var p = try paths_mod.Paths.init(allocator, root);
    defer p.deinit();

    const apps_given = g.rem.len > 0;
    if (!apps_given and !all) {
        if (global) {
            try console.err(out, "scoop update: --global is invalid when <app> is not specified.", .{});
            return 1;
        }
        if (!use_cache) {
            try console.err(out, "scoop update: --no-cache is invalid when <app> is not specified.", .{});
            return 1;
        }
        // 简化自更新：git pull scoop 仓库和每个 bucket
        try out.writeAll("Updating Scoop...\r\n");
        const scoop_repo = try std.fs.path.join(allocator, &[_][]const u8{ p.apps, "scoop", "current" });
        defer allocator.free(scoop_repo);
        if (utils.pathExists(io, scoop_repo)) {
            const r = try std.process.run(allocator, io, .{
                .argv = &[_][]const u8{ "git", "-C", scoop_repo, "pull", "--tags", "--force", "-q" },
                .cwd = .{ .path = "." },
                .stdout_limit = .limited(1 << 20),
                .stderr_limit = .limited(1 << 20),
                .create_no_window = true,
            });
            allocator.free(r.stdout);
            allocator.free(r.stderr);
        }
        try out.writeAll("Updating Buckets...\r\n");
        const bl = try buckets.listBuckets(allocator, io, p);
        defer {
            for (bl) |b| allocator.free(b);
            allocator.free(bl);
        }
        for (bl) |b| {
            const bdir = try buckets.bucketDir(allocator, io, p, b);
            defer allocator.free(bdir);
            if (!utils.pathExists(io, bdir)) continue;
            const r = try std.process.run(allocator, io, .{
                .argv = &[_][]const u8{ "git", "-C", bdir, "pull", "-q" },
                .cwd = .{ .path = "." },
                .stdout_limit = .limited(1 << 20),
                .stderr_limit = .limited(1 << 20),
                .create_no_window = true,
            });
            allocator.free(r.stdout);
            allocator.free(r.stderr);
        }
        try console.success(out, "Scoop was updated successfully!", .{});
        return 0;
    }
    if (global and !win32.isAdmin()) {
        try console.err(out, "You need admin rights to update global apps.", .{});
        return 1;
    }

    var targets = std.array_list.Managed(struct { app: []u8, global: bool }).init(allocator);
    defer {
        for (targets.items) |t| allocator.free(t.app);
        targets.deinit();
    }
    const is_all = all or (g.rem.len > 0 and std.mem.eql(u8, g.rem[0], "*"));
    if (is_all) {
        var local = try installedApps(allocator, io, p, false);
        defer local.deinit();
        for (local.items) |a| {
            if (std.mem.eql(u8, a, "scoop")) continue;
            try targets.append(.{ .app = try allocator.dupe(u8, a), .global = false });
        }
        if (global) {
            var glob = try installedApps(allocator, io, p, true);
            defer glob.deinit();
            for (glob.items) |a| {
                if (std.mem.eql(u8, a, "scoop")) continue;
                try targets.append(.{ .app = try allocator.dupe(u8, a), .global = true });
            }
        }
    } else {
        for (g.rem) |app_in| {
            if (std.mem.eql(u8, app_in, "scoop")) continue;
            const parsed = buckets.parseApp(app_in);
            var g_flag = global;
            if (!g_flag and !install_cmd.isInstalled(allocator, io, p, parsed.app, false) and install_cmd.isInstalled(allocator, io, p, parsed.app, true)) {
                g_flag = true;
            }
            try targets.append(.{ .app = try allocator.dupe(u8, parsed.app), .global = g_flag });
        }
    }

    var outdated = std.array_list.Managed(struct { app: []u8, global: bool }).init(allocator);
    defer {
        for (outdated.items) |t| allocator.free(t.app);
        outdated.deinit();
    }
    for (targets.items) |t| {
        const old_opt = install_cmd.currentVersion(allocator, io, p, t.app, t.global);
        const old_ver = old_opt orelse {
            if (!is_all) try console.info(out, "Please reinstall it or fix the manifest.", .{});
            continue;
        };
        defer allocator.free(old_ver);
        const old_dir = try p.versionDir(allocator, t.app, old_ver, t.global);
        defer allocator.free(old_dir);
        var info = try install_info.load(allocator, io, old_dir);
        defer info.deinit(allocator);
        const held = info.hold;
        var res = try manifest_lookup.resolve(allocator, io, environ, p, t.app);
        defer res.deinit();
        const latest = if (res.manifest) |mm| (mm.str("version") orelse "") else "";
        const is_outdated = latest.len > 0 and !std.mem.eql(u8, latest, old_ver);
        if ((force or is_outdated) and !held) {
            try outdated.append(.{ .app = try allocator.dupe(u8, t.app), .global = t.global });
            var line = std.Io.Writer.Allocating.init(allocator);
            defer line.deinit();
            try line.writer.print("{s}: {s} -> {s}", .{ t.app, old_ver, latest });
            if (t.global) try line.writer.writeAll(" (global)");
            try console.writeLine(out, .yellow, console.useColor(), line.written());
        } else if (held and (force or is_outdated)) {
            try console.warn(out, "'{s}' is held to version {s}", .{ t.app, old_ver });
        } else if (!is_all) {
            if (latest.len == 0) {
                try console.info(out, "Please reinstall it or fix the manifest.", .{});
            } else {
                var line = std.Io.Writer.Allocating.init(allocator);
                defer line.deinit();
                try line.writer.print("{s}: {s} (latest version)", .{ t.app, old_ver });
                try console.writeLine(out, .green, console.useColor(), line.written());
            }
        }
    }
    if (outdated.items.len > 1) {
        const line = try std.fmt.allocPrint(allocator, "Updating {d} outdated apps:", .{outdated.items.len});
        defer allocator.free(line);
        try console.writeLine(out, .cyan, console.useColor(), line);
    } else if (outdated.items.len == 0) {
        try console.writeLine(out, .green, console.useColor(), "Latest versions for all apps are installed! For more information try 'scoop status'");
    } else {
        try console.writeLine(out, .cyan, console.useColor(), "Updating one outdated app:");
    }
    for (outdated.items) |t| {
        try updateApp(allocator, io, environ, root, p, t.app, t.global, force, quiet, use_cache, check_hash, out);
    }
    return 0;
}

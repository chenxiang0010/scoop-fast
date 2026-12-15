//! 一次遍历建立已安装应用索引，供 list/status/export/info 复用。
//!
//! 对齐 scoop-list.ps1 / scoop-status.ps1 的数据来源与 app_status 逻辑。

const std = @import("std");
const utils = @import("utils.zig");
const env = @import("env.zig");
const paths_mod = @import("paths.zig");
const install_info = @import("install_info.zig");
const buckets = @import("buckets.zig");
const version = @import("version.zig");
const parallel = @import("parallel.zig");
const Manifest = @import("manifest.zig").Manifest;

/// 一个已安装应用的快照。
pub const InstalledApp = struct {
    name: []const u8,
    /// 是否安装在全局目录
    global: bool,
    /// 当前版本号
    version: ?[]const u8,
    /// 安装信息
    info: install_info.InstallInfo,
    /// install.json 家族文件的 mtime
    updated: ?i96,
    /// 是否安装失败（有目录但没有 current）
    failed: bool,
    /// 是否已废弃
    deprecated: bool,
    /// 所属 bucket，来自 install.json
    bucket: ?[]const u8,
    /// bucket 里最新 manifest 的 version
    latest_version: ?[]const u8,
    /// manifest 是否已从 bucket 移除
    removed: bool,
    /// 是否有更新
    outdated: bool,
    /// 缺失的依赖名列表
    missing_deps: []const []const u8,
};

/// 索引，持有全部字符串内存。
pub const Index = struct {
    allocator: std.mem.Allocator,
    apps: []InstalledApp,
    buckets: []const []const u8,

    pub fn deinit(self: *Index) void {
        for (self.apps) |*a| {
            self.allocator.free(a.name);
            if (a.version) |v| self.allocator.free(v);
            if (a.latest_version) |v| self.allocator.free(v);
            for (a.missing_deps) |d| self.allocator.free(d);
            self.allocator.free(a.missing_deps);
            a.info.deinit(self.allocator);
        }
        self.allocator.free(self.apps);
        for (self.buckets) |b| self.allocator.free(b);
        self.allocator.free(self.buckets);
    }

    /// 按名字查找，忽略大小写。
    pub fn find(self: Index, name: []const u8) ?*const InstalledApp {
        for (self.apps) |*a| {
            if (std.ascii.eqlIgnoreCase(a.name, name)) return a;
        }
        return null;
    }
};

/// 建立索引。remote 为 false 时跳过 manifest 检查（对应 status -l）。
pub fn build(
    allocator: std.mem.Allocator,
    io: std.Io,
    p: paths_mod.Paths,
    root: env.Root,
    debug: utils.DebugLogger,
) !Index {
    return buildInternal(allocator, io, p, root, debug, true);
}

/// 一个待扫描的 app 目录（只 readdir 得到的名字）。
const Seed = struct {
    name: []u8,
    global: bool,
};

/// 并行扫描每个 app 的上下文。
const BuildCtx = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    p: paths_mod.Paths,
    no_junction: bool,
    force_update: bool,
    update_nightly: bool,
    check_manifest: bool,
    seeds: []const Seed,
    out: []InstalledApp,
    errs: []?anyerror,
};

/// 释放一个 InstalledApp 持有的全部内存。
fn freeApp(allocator: std.mem.Allocator, a: *InstalledApp) void {
    allocator.free(a.name);
    if (a.version) |v| allocator.free(v);
    if (a.latest_version) |v| allocator.free(v);
    for (a.missing_deps) |d| allocator.free(d);
    allocator.free(a.missing_deps);
    a.info.deinit(allocator);
}

/// 并行入口：把第 i 个 seed 的结果写进 out[i]。
fn buildApp(ctx: *BuildCtx, i: usize) void {
    if (buildOne(ctx, ctx.seeds[i])) |app| {
        ctx.out[i] = app;
    } else |e| {
        ctx.errs[i] = e;
    }
}

/// 扫描单个 app 目录，构建 InstalledApp。
fn buildOne(ctx: *BuildCtx, seed: Seed) !InstalledApp {
    const allocator = ctx.allocator;
    const io = ctx.io;

    var app = InstalledApp{
        .name = try allocator.dupe(u8, seed.name),
        .global = seed.global,
        .version = null,
        .info = .{},
        .updated = null,
        .failed = false,
        .deprecated = false,
        .bucket = null,
        .latest_version = null,
        .removed = false,
        .outdated = false,
        .missing_deps = try allocator.alloc([]const u8, 0),
    };
    errdefer freeApp(allocator, &app);

    const app_dir = try ctx.p.appDir(allocator, app.name, seed.global);
    defer allocator.free(app_dir);

    app.version = try install_info.selectCurrentVersion(allocator, io, app_dir, ctx.no_junction);

    // failed：有 app 目录但没有可用 current
    const has_current_path = blk: {
        const cp = try std.fs.path.join(allocator, &[_][]const u8{ app_dir, "current" });
        defer allocator.free(cp);
        break :blk utils.pathExists(io, cp);
    };
    app.failed = if (ctx.no_junction) false else (!has_current_path and app.version == null);

    // install info 与 Updated 都来自版本目录
    if (app.version) |v| {
        const vdir = try ctx.p.versionDir(allocator, app.name, v, seed.global);
        defer allocator.free(vdir);
        app.info = try install_info.load(allocator, io, vdir);
        app.bucket = app.info.bucket;
        if (try install_info.infoFilePath(allocator, io, vdir)) |info_path| {
            defer allocator.free(info_path);
            if (utils.statPath(io, info_path)) |s| app.updated = s.mtime.nanoseconds;
        }
    }

    // deprecated：buckets/<bucket>/deprecated/<app>.json 存在
    if (app.bucket) |b| {
        const dep_dir = try std.fs.path.join(allocator, &[_][]const u8{ ctx.p.buckets, b, "deprecated" });
        defer allocator.free(dep_dir);
        if (utils.pathExists(io, dep_dir)) {
            const sanitized = try buckets.sanitizePath(allocator, app.name);
            defer allocator.free(sanitized);
            const target = try std.fmt.allocPrint(allocator, "{s}.json", .{sanitized});
            defer allocator.free(target);
            const full = try std.fs.path.join(allocator, &[_][]const u8{ dep_dir, target });
            defer allocator.free(full);
            if (utils.pathExists(io, full)) app.deprecated = true;
        }
    }

    // manifest 检查：latest_version / removed / outdated / missing_deps
    if (ctx.check_manifest) {
        try fillManifestStatus(allocator, io, ctx.p, &app, ctx.force_update, ctx.update_nightly);
    } else if (app.version) |v| {
        app.latest_version = try allocator.dupe(u8, v);
    }

    return app;
}

/// 建立索引，可控制是否检查远程 manifest。
pub fn buildInternal(
    allocator: std.mem.Allocator,
    io: std.Io,
    p: paths_mod.Paths,
    root: env.Root,
    debug: utils.DebugLogger,
    check_manifest: bool,
) !Index {
    _ = debug;
    const no_junction = env.configGetBool(allocator, root, "no_junction");
    const force_update = env.configGetBool(allocator, root, "force_update");
    const update_nightly = env.configGetBool(allocator, root, "update_nightly");

    // 先只 readdir 收集 app 目录名（用户级在前，全局级在后）
    var seeds = std.array_list.Managed(Seed).init(allocator);
    defer {
        for (seeds.items) |s| allocator.free(s.name);
        seeds.deinit();
    }
    for ([_]bool{ false, true }) |global| {
        const apps_dir = p.appsDir(global);
        var dir = std.Io.Dir.openDirAbsolute(io, apps_dir, .{ .iterate = true }) catch continue;
        defer dir.close(io);

        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind != .directory) continue;
            if (std.mem.eql(u8, entry.name, "scoop")) continue;
            const name = try allocator.dupe(u8, entry.name);
            errdefer allocator.free(name);
            try seeds.append(.{ .name = name, .global = global });
        }
    }

    // 再按 app 并行读各自的 install.json / manifest（80 多个目录，串行 ~20ms）
    const out = try allocator.alloc(InstalledApp, seeds.items.len);
    const errs = try allocator.alloc(?anyerror, seeds.items.len);
    for (errs) |*e| e.* = null;
    defer allocator.free(errs);

    var ctx = BuildCtx{
        .allocator = allocator,
        .io = io,
        .p = p,
        .no_junction = no_junction,
        .force_update = force_update,
        .update_nightly = update_nightly,
        .check_manifest = check_manifest,
        .seeds = seeds.items,
        .out = out,
        .errs = errs,
    };
    try parallel.forEach(allocator, seeds.items.len, &ctx, buildApp);

    for (errs) |e| {
        if (e) |err| {
            for (out, 0..) |*a, j| {
                if (errs[j] == null) freeApp(allocator, a);
            }
            allocator.free(out);
            return err;
        }
    }

    const bucket_names = try buckets.listBuckets(allocator, io, p);

    return .{
        .allocator = allocator,
        .apps = out,
        .buckets = bucket_names,
    };
}

/// 填充 manifest 相关状态，对齐 app_status。
fn fillManifestStatus(
    allocator: std.mem.Allocator,
    io: std.Io,
    p: paths_mod.Paths,
    app: *InstalledApp,
    force_update: bool,
    update_nightly: bool,
) !void {
    var manifest = try buckets.loadManifest(allocator, io, p, app.name, app.info.bucket, app.info.url);
    defer if (manifest) |*m| m.deinit();

    app.removed = manifest == null;

    if (manifest) |m| {
        if (m.str("version")) |mv| {
            app.latest_version = try allocator.dupe(u8, mv);
        }
    }
    // manifest 缺失时 latest_version 保持为当前版本（对齐 PS：$status.latest_version = $status.version）
    if (app.latest_version == null) {
        if (app.version) |v| app.latest_version = try allocator.dupe(u8, v);
    }

    // outdated
    if (app.version != null and app.latest_version != null) {
        const today = try todayString(allocator, io);
        defer allocator.free(today);
        const ord = try version.compare(allocator, app.version.?, app.latest_version.?, update_nightly, today);
        app.outdated = if (force_update)
            (ord != .equal)
        else
            (ord == .greater);
    }

    // missing_deps：manifest.depends 里未安装的
    if (manifest) |m| {
        const deps = try m.archSpecificStrings("depends", "64bit", allocator);
        defer allocator.free(deps);

        var missing = std.array_list.Managed([]const u8).init(allocator);
        errdefer missing.deinit();
        for (deps) |d| {
            const parsed = buckets.parseApp(d);
            // 依赖名可能带 bucket 前缀，装目录只用最后一段
            const dep_name = parsed.app;
            if (!isInstalled(allocator, io, p, dep_name)) {
                try missing.append(try allocator.dupe(u8, d));
            }
        }
        app.missing_deps = try missing.toOwnedSlice();
    }
}

/// 判断某个 app 是否已安装（用户级或全局级）。
fn isInstalled(allocator: std.mem.Allocator, io: std.Io, p: paths_mod.Paths, name: []const u8) bool {
    const no_junction = false;
    for ([_]bool{ false, true }) |global| {
        const app_dir = p.appDir(allocator, name, global) catch continue;
        defer allocator.free(app_dir);
        if (!utils.pathExists(io, app_dir)) continue;
        const v = install_info.selectCurrentVersion(allocator, io, app_dir, no_junction) catch null;
        if (v) |vv| {
            allocator.free(vv);
            return true;
        }
    }
    return false;
}

/// 取今天的 yyyyMMdd，用于 nightly 版本比较。
fn todayString(allocator: std.mem.Allocator, io: std.Io) ![]u8 {
    const now = std.Io.Timestamp.now(io, .real);
    const secs = now.toSeconds();
    const es = std.time.epoch.EpochSeconds{ .secs = @intCast(secs) };
    const year_day = es.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    return std.fmt.allocPrint(allocator, "{d:0>4}{d:0>2}{d:0>2}", .{
        year_day.year,
        month_day.month.numeric(),
        month_day.day_index + 1,
    });
}

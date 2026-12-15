//! scoop status 的 Zig 实现。
//!
//! 与原生实现的最大差别：所有仓库的 git fetch 并行执行。
//! 原生串行 10 个 bucket 要 ~3s，并行后 ~200ms。
//!
//! 对齐 libexec/scoop-status.ps1：
//!   - -l/--local 关闭远程检查
//!   - 只输出有问题的 app（outdated/failed/deprecated/removed/missing_deps 任一）
//!   - 全无问题时输出 Everything is ok!
//!   - 成功时输出 Scoop is up to date.

const std = @import("std");
const utils = @import("../utils.zig");
const env = @import("../env.zig");
const paths_mod = @import("../paths.zig");
const scan = @import("../scan.zig");
const buckets = @import("../buckets.zig");
const git = @import("../git.zig");
const parallel = @import("../parallel.zig");
const json = @import("../out/json.zig");

/// 一个仓库的检查结果。
const RepoStatus = struct {
    /// 是否有新提交
    behind: bool = false,
    /// fetch 是否因网络失败（退出码 128）
    network_failure: bool = false,
    /// 是否是 git 仓库
    is_repo: bool = true,
};

/// 检查单个仓库：fetch 后看 HEAD..origin/<branch> 是否有提交。
fn checkRepo(
    allocator: std.mem.Allocator,
    io: std.Io,
    repo_path: []const u8,
    result: *RepoStatus,
) void {
    if (!git.isRepo(allocator, io, repo_path)) {
        // 不是 git 仓库时，PS 视为「需要更新」
        result.is_repo = false;
        result.behind = true;
        return;
    }

    const code = git.fetch(allocator, io, repo_path);
    if (code == 128) result.network_failure = true;

    const branch = git.currentBranch(allocator, io, repo_path) orelse return;
    defer allocator.free(branch);

    var r = git.logBehind(allocator, io, repo_path, branch) catch return;
    defer r.deinit(allocator);
    if (r.ok() and std.mem.trim(u8, r.stdout, " \r\n").len > 0) result.behind = true;
}

/// 并行检查用的上下文。
const CheckCtx = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    paths: []const []const u8,
    results: []RepoStatus,
};

/// 后台扫描已安装应用的上下文。
/// status 里本地扫描和网络 fetch 互不依赖（fetch 只动 .git，不改工作区文件），
/// 所以放两个线程并行跑，总耗时 = max(fetch, scan) 而不是两者相加。
const ScanJob = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    p: paths_mod.Paths,
    root: env.Root,
    debug: utils.DebugLogger,
    check_manifest: bool,
    index: ?scan.Index = null,
    err: ?anyerror = null,

    /// 在线程里跑 scan.buildInternal。
    fn run(self: *ScanJob) void {
        if (scan.buildInternal(self.allocator, self.io, self.p, self.root, self.debug, self.check_manifest)) |idx| {
            self.index = idx;
        } else |e| {
            self.err = e;
        }
    }
};

/// 检查所有仓库（scoop 自身 + 全部 bucket），并行执行。
fn checkAllRepos(
    allocator: std.mem.Allocator,
    io: std.Io,
    p: paths_mod.Paths,
    bucket_names: []const []const u8,
    debug: utils.DebugLogger,
) !struct { scoop_behind: bool, buckets_behind: bool, network_failure: bool } {
    // 收集要检查的仓库路径：scoop 自身 + 每个 bucket 的根目录
    var repo_paths = std.array_list.Managed([]const u8).init(allocator);
    defer {
        for (repo_paths.items) |r| allocator.free(r);
        repo_paths.deinit();
    }

    const scoop_current = try std.fs.path.join(allocator, &[_][]const u8{ p.apps, "scoop", "current" });
    try repo_paths.append(scoop_current);

    for (bucket_names) |b| {
        const root_dir = try std.fs.path.join(allocator, &[_][]const u8{ p.buckets, b });
        try repo_paths.append(root_dir);
    }

    const results = try allocator.alloc(RepoStatus, repo_paths.items.len);
    defer allocator.free(results);
    for (results) |*r| r.* = .{};

    const ctx = CheckCtx{
        .allocator = allocator,
        .io = io,
        .paths = repo_paths.items,
        .results = results,
    };

    const t0 = std.Io.Timestamp.now(io, .awake);
    try parallel.forEach(allocator, repo_paths.items.len, ctx, struct {
        fn work(c: CheckCtx, i: usize) void {
            checkRepo(c.allocator, c.io, c.paths[i], &c.results[i]);
        }
    }.work);
    const t1 = std.Io.Timestamp.now(io, .awake);
    const elapsed_ns: i96 = t1.nanoseconds - t0.nanoseconds;
    debug.log("git fetch {d} repos in {d}ms\n", .{ repo_paths.items.len, @divTrunc(elapsed_ns, std.time.ns_per_ms) });

    var scoop_behind = false;
    var buckets_behind = false;
    var network_failure = false;
    for (results, 0..) |r, i| {
        if (r.network_failure) network_failure = true;
        if (!r.behind) continue;
        if (i == 0) {
            scoop_behind = true;
        } else {
            buckets_behind = true;
        }
    }
    return .{
        .scoop_behind = scoop_behind,
        .buckets_behind = buckets_behind,
        .network_failure = network_failure,
    };
}

/// 输出一行 ScoopStatus 对象。
fn writeItem(
    allocator: std.mem.Allocator,
    w: *std.Io.Writer,
    name: []const u8,
    installed: ?[]const u8,
    latest: ?[]const u8,
    missing_deps: []const []const u8,
    info: []const u8,
) !void {
    const deps_joined = try std.mem.join(allocator, " | ", missing_deps);
    defer allocator.free(deps_joined);

    try w.writeAll("{\"Name\":");
    try json.writeJsonString(w, name);
    try w.writeAll(",\"Installed Version\":");
    if (installed) |v| try json.writeJsonString(w, v) else try w.writeAll("null");
    try w.writeAll(",\"Latest Version\":");
    if (latest) |v| try json.writeJsonString(w, v) else try w.writeAll("null");
    try w.writeAll(",\"Missing Dependencies\":");
    try json.writeJsonString(w, deps_joined);
    try w.writeAll(",\"Info\":");
    try json.writeJsonString(w, info);
    try w.writeAll("}");
}

/// 主入口。
pub fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const utils.Environ,
    rest: []const []const u8,
    out: *std.Io.Writer,
) !u8 {
    const debug = utils.DebugLogger.init(io, false);

    // -l / --local 关闭远程检查
    var local_only = false;
    for (rest) |a| {
        if (std.mem.eql(u8, a, "-l") or std.mem.eql(u8, a, "--local")) local_only = true;
    }

    var root = try env.resolveRoot(allocator, io, environ, debug);
    defer root.deinit();
    var p = try paths_mod.Paths.init(allocator, root);
    defer p.deinit();

    // 无 git 时等同于本地模式（对齐 PS：if (!(Get-Command git)) { $no_remotes = $true }）
    const has_git = hasGit(allocator, io, environ);
    if (!has_git) local_only = true;

    // 本地扫描放到另一个线程，和下面的网络 fetch 并行
    var scan_job = ScanJob{
        .allocator = allocator,
        .io = io,
        .p = p,
        .root = root,
        .debug = debug,
        .check_manifest = !local_only,
    };
    var scan_thread: ?std.Thread = null;
    if (!local_only) {
        scan_thread = std.Thread.spawn(.{}, ScanJob.run, .{&scan_job}) catch null;
    }

    // 远程检查（并行）
    var scoop_behind = false;
    var buckets_behind = false;
    var network_failure = false;
    if (!local_only) {
        const bucket_names = try buckets.listBuckets(allocator, io, p);
        defer {
            for (bucket_names) |b| allocator.free(b);
            allocator.free(bucket_names);
        }
        const res = checkAllRepos(allocator, io, p, bucket_names, debug) catch |e| {
            if (scan_thread) |t| t.join();
            return e;
        };
        scoop_behind = res.scoop_behind;
        buckets_behind = res.buckets_behind;
        network_failure = res.network_failure;
    }

    // 前置警告
    var preamble = std.array_list.Managed(json.PreambleLine).init(allocator);
    defer preamble.deinit();
    if (scoop_behind) {
        try preamble.append(.{ .text = "Scoop out of date. Run 'scoop update' to get the latest changes.", .color = .yellow });
    } else if (buckets_behind) {
        try preamble.append(.{ .text = "Scoop bucket(s) out of date. Run 'scoop update' to get the latest changes.", .color = .yellow });
    } else if (!network_failure and !local_only) {
        try preamble.append(.{ .text = "Scoop is up to date.", .color = .green });
    }

    // 等本地扫描结束（本地模式没起线程，这里同步跑）
    if (scan_thread) |t| t.join() else scan_job.run();
    if (scan_job.err) |e| return e;
    var index = scan_job.index.?;
    defer index.deinit();

    var allocating = std.Io.Writer.Allocating.init(allocator);
    defer allocating.deinit();
    const w = &allocating.writer;

    var count: usize = 0;
    try w.writeAll("[");
    for (index.apps) |a| {
        // 只输出有问题的
        const has_problem = a.outdated or a.failed or a.deprecated or a.removed or a.missing_deps.len > 0;
        if (!has_problem) continue;

        if (count > 0) try w.writeAll(",");

        // Info 拼接
        var info_parts = std.array_list.Managed([]const u8).init(allocator);
        defer info_parts.deinit();
        if (a.failed) try info_parts.append("Install failed");
        if (a.info.hold) try info_parts.append("Held package");
        if (a.deprecated) try info_parts.append("Deprecated");
        if (a.removed) try info_parts.append("Manifest removed");
        const info_joined = try std.mem.join(allocator, ", ", info_parts.items);
        defer allocator.free(info_joined);

        // Latest Version 只在 outdated 时填
        const latest = if (a.outdated) a.latest_version else null;

        try writeItem(allocator, w, a.name, a.version, latest, a.missing_deps, info_joined);
        count += 1;
    }
    try w.writeAll("]");

    // 全部正常时补一句 Everything is ok!
    if (count == 0 and !scoop_behind and !buckets_behind and !network_failure) {
        try preamble.append(.{ .text = "Everything is ok!", .color = .green });
    }

    try json.writeSuccess(out, "ScoopStatus", preamble.items, allocating.written());
    return 0;
}

/// PATH 里是否有 git。
fn hasGit(allocator: std.mem.Allocator, io: std.Io, environ: *const utils.Environ) bool {
    _ = allocator;
    const path = utils.getEnv(environ, "PATH") orelse return false;
    var it = std.mem.splitScalar(u8, path, ';');
    while (it.next()) |entry| {
        if (entry.len == 0) continue;
        var buf: [512]u8 = undefined;
        const exe = std.fmt.bufPrint(&buf, "{s}\\git.exe", .{entry}) catch continue;
        if (utils.pathExists(io, exe)) return true;
    }
    return false;
}

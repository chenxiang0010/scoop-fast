//! scoop export 的 Zig 实现。
//!
//! 对齐 libexec/scoop-export.ps1 + lib/buckets.ps1 的 list_buckets：
//!   -c/--config 带上配置（去掉 last_update/root_path/global_path/cache_path/alias）
//!   buckets 每项：Name / Source / Updated / Manifests
//!   apps 复用 scoop list 的数据
//!
//! 与原生唯一差别：Updated 输出 "\/Date(ms)\/" 字符串而不是 .NET 文化格式的 DateTime。

const std = @import("std");
const utils = @import("../utils.zig");
const env = @import("../env.zig");
const paths_mod = @import("../paths.zig");
const buckets = @import("../buckets.zig");
const git = @import("../git.zig");
const scan = @import("../scan.zig");
const arch = @import("../arch.zig");
const json = @import("../out/json.zig");
const pretty = @import("../out/pretty_json.zig");
const ts = @import("../ts.zig");
const parallel = @import("../parallel.zig");

/// 并行写 bucket 时的任务上下文。
const BucketJob = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    buckets_dir: []const u8,
    names: []const []const u8,
    user_home: []const u8,
    has_git: bool,
    bufs: []std.Io.Writer.Allocating,
    failed: []bool,
};

/// 写第 i 个 bucket 到自己的缓冲区（在线程里跑）。
fn writeBucketJob(job: *BucketJob, i: usize) void {
    const allocator = job.allocator;
    const root_dir = std.fs.path.join(allocator, &[_][]const u8{ job.buckets_dir, job.names[i] }) catch {
        job.failed[i] = true;
        return;
    };
    defer allocator.free(root_dir);
    writeBucket(allocator, job.io, &job.bufs[i].writer, job.names[i], root_dir, job.user_home, job.has_git) catch {
        job.failed[i] = true;
    };
}

/// 需要从配置里剔除的机器相关字段。
const stripped_config_keys = [_][]const u8{ "last_update", "root_path", "global_path", "cache_path", "alias" };

/// 把主目录前缀换成 ~。
fn friendlyPath(allocator: std.mem.Allocator, user_home: []const u8, path: []const u8) ![]u8 {
    if (user_home.len == 0) return allocator.dupe(u8, path);
    if (!std.ascii.startsWithIgnoreCase(path, user_home)) return allocator.dupe(u8, path);
    const rest = path[user_home.len..];
    if (rest.len == 0) return allocator.dupe(u8, "~");
    if (rest[0] != '\\' and rest[0] != '/') return allocator.dupe(u8, path);
    return std.fmt.allocPrint(allocator, "~{s}", .{rest});
}

/// 递归数 bucket 下的 *.json 文件。
fn countManifests(allocator: std.mem.Allocator, io: std.Io, dir_path: []const u8, depth: usize) usize {
    if (depth > 6) return 0;
    var dir = std.Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true }) catch return 0;
    defer dir.close(io);

    var count: usize = 0;
    var subdirs = std.array_list.Managed([]const u8).init(allocator);
    defer {
        for (subdirs.items) |s| allocator.free(s);
        subdirs.deinit();
    }

    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        switch (entry.kind) {
            .file => if (std.ascii.endsWithIgnoreCase(entry.name, ".json")) {
                count += 1;
            },
            .directory => {
                const sub = std.fs.path.join(allocator, &[_][]const u8{ dir_path, entry.name }) catch continue;
                subdirs.append(sub) catch {
                    allocator.free(sub);
                };
            },
            else => {},
        }
    }
    for (subdirs.items) |sd| count += countManifests(allocator, io, sd, depth + 1);
    return count;
}

/// 写 "\/Date(ms)\/" 形式的时间戳，对齐 .NET 的 JavaScriptSerializer 格式。
fn writeDotNetDate(w: *std.Io.Writer, ns: ?i96) !void {
    if (ns) |n| {
        const ms = @divTrunc(n, std.time.ns_per_ms);
        try w.print("\"\\/Date({d})\\/\"", .{ms});
    } else {
        try w.writeAll("null");
    }
}

/// 写一个 bucket 对象。
fn writeBucket(
    allocator: std.mem.Allocator,
    io: std.Io,
    w: *std.Io.Writer,
    name: []const u8,
    root_dir: []const u8,
    user_home: []const u8,
    has_git: bool,
) !void {
    try w.writeAll("{\r\n            \"Name\": ");
    try json.writeJsonString(w, name);

    // Source：git 仓库用 remote.origin.url，否则用 ~ 友好的本地路径
    try w.writeAll(",\r\n            \"Source\": ");
    const git_dir = try std.fs.path.join(allocator, &[_][]const u8{ root_dir, ".git" });
    defer allocator.free(git_dir);
    const is_repo = utils.pathExists(io, root_dir) and utils.pathExists(io, git_dir);

    if (is_repo and has_git) {
        // 先直接读 .git/config，省一次 git 进程启动（~60ms）；读不到再回退 git config
        var url_owned: ?[]u8 = git.readOriginUrl(allocator, io, root_dir);
        defer if (url_owned) |u| allocator.free(u);
        if (url_owned == null) {
            var res = git.run(allocator, io, root_dir, &[_][]const u8{ "config", "remote.origin.url" }) catch null;
            if (res) |*r| {
                defer r.deinit(allocator);
                const url = std.mem.trim(u8, r.stdout, " \r\n");
                if (r.ok() and url.len > 0) url_owned = try allocator.dupe(u8, url);
            }
        }
        if (url_owned) |u| {
            try json.writeJsonString(w, u);
        } else {
            const fp = try friendlyPath(allocator, user_home, root_dir);
            defer allocator.free(fp);
            try json.writeJsonString(w, fp);
        }
    } else {
        const fp = try friendlyPath(allocator, user_home, root_dir);
        defer allocator.free(fp);
        try json.writeJsonString(w, fp);
    }

    // Updated：git 仓库取最后一次提交时间，否则取 bucket 目录的 mtime
    try w.writeAll(",\r\n            \"Updated\": ");
    var updated: ?i96 = null;
    if (is_repo and has_git) {
        var res = git.run(allocator, io, root_dir, &[_][]const u8{ "log", "--format=%aI", "-n", "1" }) catch null;
        if (res) |*r| {
            defer r.deinit(allocator);
            const line = std.mem.trim(u8, r.stdout, " \r\n");
            if (r.ok() and line.len > 0) updated = parseIsoToNs(line);
        }
    }
    if (updated == null) {
        const manifest_dir = try std.fs.path.join(allocator, &[_][]const u8{ root_dir, "bucket" });
        defer allocator.free(manifest_dir);
        if (utils.statPath(io, manifest_dir)) |s| updated = s.mtime.nanoseconds;
    }
    try writeDotNetDate(w, updated);

    // Manifests：递归计数
    try w.writeAll(",\r\n            \"Manifests\": ");
    const manifest_dir = try std.fs.path.join(allocator, &[_][]const u8{ root_dir, "bucket" });
    defer allocator.free(manifest_dir);
    try w.print("{d}", .{countManifests(allocator, io, manifest_dir, 0)});
    try w.writeAll("\r\n        }");
}

/// 解析 git 输出的 ISO 时间（2026-12-13T00:26:55+08:00）成纳秒时间戳。
fn parseIsoToNs(s: []const u8) ?i96 {
    if (s.len < 19) return null;
    const year = std.fmt.parseInt(i64, s[0..4], 10) catch return null;
    const month = std.fmt.parseInt(i64, s[5..7], 10) catch return null;
    const day = std.fmt.parseInt(i64, s[8..10], 10) catch return null;
    const hour = std.fmt.parseInt(i64, s[11..13], 10) catch return null;
    const minute = std.fmt.parseInt(i64, s[14..16], 10) catch return null;
    const second = std.fmt.parseInt(i64, s[17..19], 10) catch return null;

    const days = daysFromCivil(year, month, day);
    var secs: i64 = days * 86400 + hour * 3600 + minute * 60 + second;

    // 时区偏移
    if (s.len >= 25) {
        const sign = s[19];
        if (sign == '+' or sign == '-') {
            const oh = std.fmt.parseInt(i64, s[20..22], 10) catch 0;
            const om = std.fmt.parseInt(i64, s[23..25], 10) catch 0;
            const offset = oh * 3600 + om * 60;
            secs -= if (sign == '+') offset else -offset;
        }
    }
    return @as(i96, secs) * std.time.ns_per_s;
}

/// 公历日期转 Unix 纪元天数。
fn daysFromCivil(y_in: i64, m: i64, d: i64) i64 {
    var y = y_in;
    if (m <= 2) y -= 1;
    const era = @divFloor(if (y >= 0) y else y - 399, 400);
    const yoe = y - era * 400;
    const mp = if (m > 2) m - 3 else m + 9;
    const doy = @divFloor(153 * mp + 2, 5) + d - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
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

    var include_config = false;
    for (rest) |a| {
        if (std.mem.eql(u8, a, "-c") or std.mem.eql(u8, a, "--config")) include_config = true;
    }

    var root = try env.resolveRoot(allocator, io, environ, debug);
    defer root.deinit();
    var p = try paths_mod.Paths.init(allocator, root);
    defer p.deinit();

    const user_home = utils.getEnv(environ, "USERPROFILE") orelse root.home;
    const has_git = hasGit(io, environ);

    var w = std.Io.Writer.Allocating.init(allocator);
    defer w.deinit();
    const wr = &w.writer;

    try wr.writeAll("{\r\n");

    // config
    if (include_config) {
        try wr.writeAll("    \"config\": ");
        if (root.config_json) |cfg| {
            var arena = std.heap.ArenaAllocator.init(allocator);
            defer arena.deinit();
            if (std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), cfg, .{})) |value| {
                if (value == .object) {
                    var obj = value.object;
                    for (stripped_config_keys) |key| _ = obj.orderedRemove(key);
                    try pretty.writeValue(wr, .{ .object = obj }, 1);
                } else {
                    try pretty.writeValue(wr, value, 1);
                }
            } else |_| {
                try wr.writeAll("{}");
            }
        } else {
            try wr.writeAll("{}");
        }
        try wr.writeAll(",\r\n");
    }

    // buckets
    try wr.writeAll("    \"buckets\": [");
    const bucket_names = try buckets.listBuckets(allocator, io, p);
    defer {
        for (bucket_names) |b| allocator.free(b);
        allocator.free(bucket_names);
    }
    // 每个 bucket 要跑两次 git（remote url + 最后一次提交时间）+ 递归数 manifest，
    // 串行 10 个 bucket 要 ~1 秒；这里按 bucket 并行写进各自的缓冲区再拼回顺序。
    if (bucket_names.len > 0) try wr.writeAll("\r\n        ");
    if (bucket_names.len > 0) {
        const bufs = try allocator.alloc(std.Io.Writer.Allocating, bucket_names.len);
        for (bufs) |*b| b.* = std.Io.Writer.Allocating.init(allocator);
        defer {
            for (bufs) |*b| b.deinit();
            allocator.free(bufs);
        }
        const failed = try allocator.alloc(bool, bucket_names.len);
        defer allocator.free(failed);
        for (failed) |*f| f.* = false;

        var job = BucketJob{
            .allocator = allocator,
            .io = io,
            .buckets_dir = p.buckets,
            .names = bucket_names,
            .user_home = user_home,
            .has_git = has_git,
            .bufs = bufs,
            .failed = failed,
        };
        try parallel.forEach(allocator, bucket_names.len, &job, writeBucketJob);
        for (failed, 0..) |f, i| {
            if (f) return error.ExportBucketFailed;
            if (i > 0) try wr.writeAll(",\r\n        ");
            try wr.writeAll(bufs[i].written());
        }
    }
    if (bucket_names.len > 0) try wr.writeAll("\r\n    ");
    try wr.writeAll("],\r\n");

    // apps：复用 list 的数据
    try wr.writeAll("    \"apps\": [");
    var index = try scan.buildInternal(allocator, io, p, root, debug, false);
    defer index.deinit();

    const default_arch = arch.defaultArchitecture(allocator, root, environ);
    const default_arch_name = default_arch.name();

    if (index.apps.len > 0) try wr.writeAll("\r\n        ");
    for (index.apps, 0..) |a, i| {
        if (i > 0) try wr.writeAll(",\r\n        ");

        // Info 拼接，与 scoop list 一致
        var info_parts = std.array_list.Managed([]const u8).init(allocator);
        defer info_parts.deinit();
        if (a.deprecated) try info_parts.append("Deprecated package");
        if (a.global) try info_parts.append("Global install");
        if (a.info.hold) try info_parts.append("Held package");
        if (a.info.architecture) |ia| {
            if (!std.mem.eql(u8, ia, default_arch_name)) try info_parts.append(ia);
        }
        const info_joined = try std.mem.join(allocator, ", ", info_parts.items);
        defer allocator.free(info_joined);

        // Source：bucket 名 / <auto-generated> / url
        const source = a.info.bucket orelse blk: {
            if (a.info.url) |u| {
                const auto_path = try std.fs.path.join(allocator, &[_][]const u8{ root.home, "workspace" });
                defer allocator.free(auto_path);
                const expected = try std.fmt.allocPrint(allocator, "{s}\\{s}.json", .{ auto_path, a.name });
                defer allocator.free(expected);
                if (std.ascii.eqlIgnoreCase(u, expected)) break :blk "<auto-generated>";
                break :blk u;
            }
            break :blk "";
        };

        try wr.writeAll("{\r\n            \"Name\": ");
        try json.writeJsonString(wr, a.name);
        try wr.writeAll(",\r\n            \"Version\": ");
        try json.writeJsonString(wr, a.version orelse "");
        try wr.writeAll(",\r\n            \"Source\": ");
        try json.writeJsonString(wr, source);
        try wr.writeAll(",\r\n            \"Updated\": ");
        try writeDotNetDate(wr, a.updated);
        try wr.writeAll(",\r\n            \"Info\": ");
        try json.writeJsonString(wr, info_joined);
        try wr.writeAll("\r\n        }");
    }
    if (index.apps.len > 0) try wr.writeAll("\r\n    ");
    try wr.writeAll("]\r\n}\r\n");

    try out.writeAll(w.written());
    return 0;
}

/// PATH 里是否有 git。
fn hasGit(io: std.Io, environ: *const utils.Environ) bool {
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

// ===== 单元测试 =====

const testing = std.testing;

test "daysFromCivil 已知日期" {
    // 1970-01-01 => 0
    try testing.expectEqual(@as(i64, 0), daysFromCivil(1970, 1, 1));
    // 2000-01-01 => 10957
    try testing.expectEqual(@as(i64, 10957), daysFromCivil(2000, 1, 1));
}

test "parseIsoToNs 解析带时区" {
    const ns = parseIsoToNs("1970-01-01T00:00:00+00:00");
    try testing.expectEqual(@as(i96, 0), ns.?);
    // +08:00 的 1970-01-01T08:00:00 等于 UTC 0 点
    const ns2 = parseIsoToNs("1970-01-01T08:00:00+08:00");
    try testing.expectEqual(@as(i96, 0), ns2.?);
}

//! bucket 列表数据收集，对齐 lib/buckets.ps1 的 list_buckets / Get-LocalBucket。
const std = @import("std");
const utils = @import("utils.zig");
const paths_mod = @import("paths.zig");
const git = @import("git.zig");
const parallel = @import("parallel.zig");

/// 一个 bucket 的展示数据。
pub const BucketInfo = struct {
    name: []u8,
    source: []u8,
    updated: ?i96,
    manifests: usize,

    /// 释放一个 bucket 条目。
    pub fn deinit(self: *BucketInfo, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.source);
    }
};

/// 读取 scoop 自带 buckets.json 的键顺序；读不到时退回内置列表。
pub fn knownNames(allocator: std.mem.Allocator, io: std.Io, p: paths_mod.Paths) ![][]const u8 {
    const fallback = [_][]const u8{ "main", "extras", "versions", "nirsoft", "sysinternals", "php", "nerd-fonts", "nonportable", "java", "games" };
    var out = std.array_list.Managed([]const u8).init(allocator);
    const json_path = try std.fs.path.join(allocator, &[_][]const u8{ p.root.home, "apps", "scoop", "current", "buckets.json" });
    defer allocator.free(json_path);
    const text = utils.readFileOwned(allocator, io, json_path, 1 << 20) catch {
        for (fallback) |n| try out.append(try allocator.dupe(u8, n));
        return out.toOwnedSlice();
    };
    defer allocator.free(text);
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, text, .{}) catch {
        for (fallback) |n| try out.append(try allocator.dupe(u8, n));
        return out.toOwnedSlice();
    };
    defer parsed.deinit();
    if (parsed.value == .object) {
        var it = parsed.value.object.iterator();
        while (it.next()) |entry| try out.append(try allocator.dupe(u8, entry.key_ptr.*));
    }
    if (out.items.len == 0) {
        for (fallback) |n| try out.append(try allocator.dupe(u8, n));
    }
    return out.toOwnedSlice();
}

/// 排序本地 bucket 名，对齐 Get-LocalBucket：已知 bucket 按 buckets.json 顺序排在前，其余按目录名。
fn localBucketNames(allocator: std.mem.Allocator, io: std.Io, p: paths_mod.Paths) ![][]const u8 {
    var dirs = std.array_list.Managed([]const u8).init(allocator);
    if (std.Io.Dir.openDirAbsolute(io, p.buckets, .{ .iterate = true })) |dir_const| {
        var dir = dir_const;
        defer dir.close(io);
        var it = dir.iterate();
        while (it.next(io) catch null) |entry| {
            if (entry.kind == .directory) try dirs.append(try allocator.dupe(u8, entry.name));
        }
    } else |_| {}
    // Get-ChildItem 默认按名称排序
    std.mem.sort([]const u8, dirs.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            const min = @min(a.len, b.len);
            for (0..min) |i| {
                const ca = std.ascii.toLower(a[i]);
                const cb = std.ascii.toLower(b[i]);
                if (ca != cb) return ca < cb;
            }
            return a.len < b.len;
        }
    }.less);
    const known = try knownNames(allocator, io, p);
    defer {
        for (known) |k| allocator.free(k);
        allocator.free(known);
    }
    var i = known.len;
    while (i > 0) {
        i -= 1;
        const k = known[i];
        for (dirs.items, 0..) |n, idx| {
            if (std.ascii.eqlIgnoreCase(n, k)) {
                const moved = dirs.orderedRemove(idx);
                try dirs.insert(0, moved);
                break;
            }
        }
    }
    return dirs.toOwnedSlice();
}

/// 把主目录前缀换成 ~。
fn friendlyPath(allocator: std.mem.Allocator, user_home: []const u8, path: []const u8) ![]u8 {
    if (user_home.len == 0) return allocator.dupe(u8, path);
    if (!std.ascii.startsWithIgnoreCase(path, user_home)) return allocator.dupe(u8, path);
    const rest = path[user_home.len..];
    if (rest.len == 0) return allocator.dupe(u8, "~");
    if (rest[0] != '\\' and rest[0] != '/') return allocator.dupe(u8, path);
    return std.fmt.allocPrint(allocator, "~{s}", .{rest});
}

/// 递归数 bucket/bucket 下 *.json 文件数。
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
                subdirs.append(sub) catch allocator.free(sub);
            },
            else => {},
        }
    }
    for (subdirs.items) |sd| count += countManifests(allocator, io, sd, depth + 1);
    return count;
}

/// PATH 上是否有 git.exe。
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

/// 解析 ISO 时间（带时区）为纳秒时间戳，对齐 Get-Date 对 git %aI 的解析。
fn parseIsoToNs(s: []const u8) ?i96 {
    if (s.len < 19) return null;
    const year = std.fmt.parseInt(i64, s[0..4], 10) catch return null;
    const month = std.fmt.parseInt(i64, s[5..7], 10) catch return null;
    const day = std.fmt.parseInt(i64, s[8..10], 10) catch return null;
    const hour = std.fmt.parseInt(i64, s[11..13], 10) catch return null;
    const minute = std.fmt.parseInt(i64, s[14..16], 10) catch return null;
    const second = std.fmt.parseInt(i64, s[17..19], 10) catch return null;
    var y = year;
    if (month <= 2) y -= 1;
    const era = @divFloor(if (y >= 0) y else y - 399, 400);
    const yoe = y - era * 400;
    const mp = if (month > 2) month - 3 else month + 9;
    const doy = @divFloor(153 * mp + 2, 5) + day - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    const days = era * 146097 + doe - 719468;
    var secs: i64 = days * 86400 + hour * 3600 + minute * 60 + second;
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

/// 并行收集任务上下文。
const CollectCtx = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    buckets_dir: []const u8,
    names: []const []const u8,
    user_home: []const u8,
    has_git: bool,
    out: []BucketInfo,
    errs: []?anyerror,
};

/// 收集单个 bucket 的信息（线程里跑）。
fn collectOne(ctx: *CollectCtx, i: usize) void {
    const allocator = ctx.allocator;
    const io = ctx.io;
    const name = ctx.names[i];
    const root_dir = std.fs.path.join(allocator, &[_][]const u8{ ctx.buckets_dir, name }) catch {
        ctx.errs[i] = error.OutOfMemory;
        return;
    };
    defer allocator.free(root_dir);
    const dotgit = std.fs.path.join(allocator, &[_][]const u8{ root_dir, ".git" }) catch {
        ctx.errs[i] = error.OutOfMemory;
        return;
    };
    defer allocator.free(dotgit);
    const is_repo = utils.pathExists(io, dotgit);
    var source: []u8 = undefined;
    var updated: ?i96 = null;
    if (is_repo and ctx.has_git) {
        var url = git.readOriginUrl(allocator, io, root_dir);
        if (url == null) {
            if (git.run(allocator, io, root_dir, &[_][]const u8{ "config", "remote.origin.url" })) |res_const| {
                var res = res_const;
                defer res.deinit(allocator);
                const u = std.mem.trim(u8, res.stdout, " \r\n");
                if (res.ok() and u.len > 0) url = allocator.dupe(u8, u) catch null;
            } else |_| {}
        }
        if (url) |u| {
            source = u;
        } else {
            source = friendlyPath(allocator, ctx.user_home, root_dir) catch {
                ctx.errs[i] = error.OutOfMemory;
                return;
            };
        }
        if (git.run(allocator, io, root_dir, &[_][]const u8{ "log", "--format=%aI", "-n", "1" })) |res_const| {
            var res = res_const;
            defer res.deinit(allocator);
            const line = std.mem.trim(u8, res.stdout, " \r\n");
            if (res.ok() and line.len > 0) updated = parseIsoToNs(line);
        } else |_| {}
    } else {
        source = friendlyPath(allocator, ctx.user_home, root_dir) catch {
            ctx.errs[i] = error.OutOfMemory;
            return;
        };
        const manifest_dir = std.fs.path.join(allocator, &[_][]const u8{ root_dir, "bucket" }) catch {
            ctx.errs[i] = error.OutOfMemory;
            return;
        };
        defer allocator.free(manifest_dir);
        if (utils.statPath(io, manifest_dir)) |st| updated = st.mtime.nanoseconds;
    }
    const manifest_dir = std.fs.path.join(allocator, &[_][]const u8{ root_dir, "bucket" }) catch {
        allocator.free(source);
        ctx.errs[i] = error.OutOfMemory;
        return;
    };
    defer allocator.free(manifest_dir);
    const manifests = countManifests(allocator, io, manifest_dir, 0);
    ctx.out[i] = .{
        .name = allocator.dupe(u8, name) catch {
            allocator.free(source);
            ctx.errs[i] = error.OutOfMemory;
            return;
        },
        .source = source,
        .updated = updated,
        .manifests = manifests,
    };
}

/// 收集全部本地 bucket 的展示数据（并行 git log）。
pub fn collect(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const utils.Environ,
    p: paths_mod.Paths,
    user_home: []const u8,
) ![]BucketInfo {
    const names = try localBucketNames(allocator, io, p);
    defer {
        for (names) |n| allocator.free(n);
        allocator.free(names);
    }
    const out = try allocator.alloc(BucketInfo, names.len);
    const errs = try allocator.alloc(?anyerror, names.len);
    defer allocator.free(errs);
    @memset(errs, null);
    var ctx = CollectCtx{
        .allocator = allocator,
        .io = io,
        .buckets_dir = p.buckets,
        .names = names,
        .user_home = user_home,
        .has_git = hasGit(io, environ),
        .out = out,
        .errs = errs,
    };
    try parallel.forEach(allocator, names.len, &ctx, struct {
        fn run(c: *CollectCtx, i: usize) void {
            collectOne(c, i);
        }
    }.run);
    for (errs) |e| if (e) |err| return err;
    return out;
}

/// 释放 collect 的结果。
pub fn freeInfos(allocator: std.mem.Allocator, infos: []BucketInfo) void {
    for (infos) |*info| info.deinit(allocator);
    allocator.free(infos);
}

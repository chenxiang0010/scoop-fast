//! bucket 目录与 manifest 查找。
//!
//! 对齐 lib/core.ps1 的 Find-BucketDirectory / Get-LocalBucket
//! 与 lib/manifest.ps1 的 manifest_path / manifest。

const std = @import("std");
const utils = @import("utils.zig");
const win32 = @import("win32.zig");
const paths_mod = @import("paths.zig");
const Manifest = @import("manifest.zig").Manifest;

/// 已知 bucket 的排序优先级，对齐 known_buckets（越靠前越先显示）。
const known_buckets = [_][]const u8{ "main", "extras", "versions", "nirsoft", "sysinternals", "php", "nerd-fonts", "nonportable", "java" };

/// 返回 bucket 的根目录（buckets/<name>）。空名按 main 处理。
/// 调用方负责释放。
pub fn bucketRoot(allocator: std.mem.Allocator, p: paths_mod.Paths, name_in: ?[]const u8) ![]u8 {
    const name = if (name_in) |n| (if (n.len == 0) "main" else n) else "main";
    return std.fs.path.join(allocator, &[_][]const u8{ p.buckets, name });
}

/// 返回 bucket 的 manifest 目录。存在 <root>/bucket 时用子目录。
/// 调用方负责释放。
pub fn bucketDir(allocator: std.mem.Allocator, io: std.Io, p: paths_mod.Paths, name: ?[]const u8) ![]u8 {
    const root_dir = try bucketRoot(allocator, p, name);
    const sub = try std.fs.path.join(allocator, &[_][]const u8{ root_dir, "bucket" });
    if (utils.pathExists(io, sub)) {
        allocator.free(root_dir);
        return sub;
    }
    allocator.free(sub);
    return root_dir;
}

/// 在 bucket 目录里递归找 <app>.json，返回完整路径。找不到返回 null。
pub fn manifestPath(
    allocator: std.mem.Allocator,
    io: std.Io,
    p: paths_mod.Paths,
    app: []const u8,
    bucket: ?[]const u8,
) !?[]u8 {
    const dir_path = try bucketDir(allocator, io, p, bucket);
    defer allocator.free(dir_path);

    const sanitized = try sanitizePath(allocator, app);
    defer allocator.free(sanitized);
    const target = try std.fmt.allocPrint(allocator, "{s}.json", .{sanitized});
    defer allocator.free(target);

    var dir = std.Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true }) catch return null;
    defer dir.close(io);

    // 先看当前层
    const direct = try std.fs.path.join(allocator, &[_][]const u8{ dir_path, target });
    if (utils.pathExists(io, direct)) {
        // Windows 大小写不敏感：拼出来的路径大小写可能和磁盘上不一致。
        // git 的 pathspec 区分大小写，传错大小写 git log 查不到这条文件的提交。
        if (win32.realFileName(allocator, direct)) |real| {
            defer allocator.free(real);
            allocator.free(direct);
            return try std.fs.path.join(allocator, &[_][]const u8{ dir_path, real });
        }
        return direct;
    }
    allocator.free(direct);

    // 再递归（深度上限 3，够覆盖 bucket 的常见布局）
    return try searchRecursive(allocator, io, dir_path, target, 0, 3);
}

/// 递归搜索文件名。
fn searchRecursive(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir_path: []const u8,
    target: []const u8,
    depth: usize,
    max_depth: usize,
) !?[]u8 {
    if (depth > max_depth) return null;

    var dir = std.Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true }) catch return null;
    defer dir.close(io);

    var subdirs = std.array_list.Managed([]const u8).init(allocator);
    defer {
        for (subdirs.items) |s| allocator.free(s);
        subdirs.deinit();
    }

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind == .directory) {
            try subdirs.append(try std.fs.path.join(allocator, &[_][]const u8{ dir_path, entry.name }));
            continue;
        }
        // Windows 文件名大小写不敏感，必须忽略大小写比较
        if (!std.ascii.eqlIgnoreCase(entry.name, target)) continue;
        return try std.fs.path.join(allocator, &[_][]const u8{ dir_path, entry.name });
    }

    for (subdirs.items) |sd| {
        if (try searchRecursive(allocator, io, sd, target, depth + 1, max_depth)) |found| return found;
    }
    return null;
}

/// 取 app 的 manifest。bucket 优先；没有 bucket 时用 url（本地路径）。
pub fn loadManifest(
    allocator: std.mem.Allocator,
    io: std.Io,
    p: paths_mod.Paths,
    app: []const u8,
    bucket: ?[]const u8,
    url: ?[]const u8,
) !?Manifest {
    // bucket 优先
    if (bucket) |b| {
        if (b.len > 0) {
            if (try manifestPath(allocator, io, p, app, b)) |path| {
                defer allocator.free(path);
                return try @import("manifest.zig").loadFromFile(allocator, io, path);
            }
            // 回退到 deprecated 目录
            const dep_dir = try std.fs.path.join(allocator, &[_][]const u8{ p.buckets, b, "deprecated" });
            defer allocator.free(dep_dir);
            if (utils.pathExists(io, dep_dir)) {
                const sanitized = try sanitizePath(allocator, app);
                defer allocator.free(sanitized);
                const target = try std.fmt.allocPrint(allocator, "{s}.json", .{sanitized});
                defer allocator.free(target);
                if (try searchRecursive(allocator, io, dep_dir, target, 0, 2)) |path| {
                    defer allocator.free(path);
                    return try @import("manifest.zig").loadFromFile(allocator, io, path);
                }
            }
            return null;
        }
    }
    // 没有 bucket：url 可能是远程 manifest 或本地路径
    if (url) |u| {
        if (u.len == 0) return null;
        if (std.mem.startsWith(u8, u, "http://") or std.mem.startsWith(u8, u, "https://")) {
            const body = @import("http.zig").get(allocator, io, u, 8 << 20) orelse return null;
            defer allocator.free(body);
            return try @import("manifest.zig").loadFromText(allocator, body);
        }
        return try @import("manifest.zig").loadFromFile(allocator, io, u);
    }
    return null;
}

/// 在所有本地 bucket 里找 app 的 manifest，返回 (manifest, bucket)。
/// 对齐 lib/manifest.ps1 的 Find-AppBucket。同名出现在多个 bucket 时取第一个。
/// 返回的 bucket 名是新分配的，调用方负责释放。
pub fn findAppBucket(
    allocator: std.mem.Allocator,
    io: std.Io,
    p: paths_mod.Paths,
    app: []const u8,
) !?struct { manifest: Manifest, bucket: []u8 } {
    const names = try listBuckets(allocator, io, p);
    defer {
        for (names) |n| allocator.free(n);
        allocator.free(names);
    }

    for (names) |name| {
        if (try manifestPath(allocator, io, p, app, name)) |path| {
            defer allocator.free(path);
            const m = try @import("manifest.zig").loadFromFile(allocator, io, path);
            if (m) |manifest| return .{ .manifest = manifest, .bucket = try allocator.dupe(u8, name) };
        }
    }
    return null;
}

/// 列出本地 bucket 名，known_buckets 优先排在前面。
pub fn listBuckets(allocator: std.mem.Allocator, io: std.Io, p: paths_mod.Paths) ![][]const u8 {
    var names = std.array_list.Managed([]const u8).init(allocator);
    errdefer {
        for (names.items) |n| allocator.free(n);
        names.deinit();
    }

    var dir = std.Io.Dir.openDirAbsolute(io, p.buckets, .{ .iterate = true }) catch return names.toOwnedSlice();
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        try names.append(try allocator.dupe(u8, entry.name));
    }

    // 把 known_buckets 里的名字按顺序提到前面
    var ordered = std.array_list.Managed([]const u8).init(allocator);
    errdefer ordered.deinit();
    for (known_buckets) |kb| {
        for (names.items, 0..) |n, idx| {
            if (std.mem.eql(u8, n, kb)) {
                try ordered.append(n);
                _ = names.orderedRemove(idx);
                break;
            }
        }
    }
    try ordered.appendSlice(names.items);
    names.deinit();
    return ordered.toOwnedSlice();
}

/// 去掉路径非法字符，对齐 sanitary_path。
pub fn sanitizePath(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    var out = try allocator.alloc(u8, s.len);
    var n: usize = 0;
    for (s) |c| {
        switch (c) {
            '/', '\\', '?', ':', '*', '<', '>', '|' => {},
            else => {
                out[n] = c;
                n += 1;
            },
        }
    }
    return allocator.realloc(out, n);
}

/// parse_app：把 "bucket/app@version" 拆成三段。
pub fn parseApp(app: []const u8) struct { app: []const u8, bucket: ?[]const u8, version: ?[]const u8 } {
    var rest = app;
    var bucket: ?[]const u8 = null;
    var version: ?[]const u8 = null;

    // 版本：最后一个 '@'
    if (std.mem.lastIndexOfScalar(u8, rest, '@')) |at| {
        if (at > 0) {
            version = rest[at + 1 ..];
            rest = rest[0..at];
        }
    }
    // bucket：第一个 '/'
    if (std.mem.indexOfScalar(u8, rest, '/')) |slash| {
        if (slash > 0) {
            bucket = rest[0..slash];
            rest = rest[slash + 1 ..];
        }
    }
    return .{ .app = rest, .bucket = bucket, .version = version };
}

// ===== 单元测试 =====

const testing = std.testing;

test "parse_app 拆分" {
    const a = parseApp("extras/vscode");
    try testing.expectEqualStrings("vscode", a.app);
    try testing.expectEqualStrings("extras", a.bucket.?);
    try testing.expect(a.version == null);

    const b = parseApp("main/git@2.40.0");
    try testing.expectEqualStrings("git", b.app);
    try testing.expectEqualStrings("main", b.bucket.?);
    try testing.expectEqualStrings("2.40.0", b.version.?);

    const c = parseApp("git");
    try testing.expectEqualStrings("git", c.app);
    try testing.expect(c.bucket == null);
}

test "sanitizePath 去掉非法字符" {
    const s = try sanitizePath(testing.allocator, "a/b\\c:d*e?f<g>h|i");
    defer testing.allocator.free(s);
    try testing.expectEqualStrings("abcdefghi", s);
}

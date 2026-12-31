//! 对齐 lib/manifest.ps1 的 Get-Manifest（以及 manifest / Find-AppBucket 的查找规则）。
//!
//! 返回 (app, manifest, bucket, url) 四元组，供 home / cat / install 等命令复用。
const std = @import("std");
const utils = @import("utils.zig");
const env = @import("env.zig");
const paths_mod = @import("paths.zig");
const buckets = @import("buckets.zig");
const install_info = @import("install_info.zig");
const Manifest = @import("manifest.zig").Manifest;

/// 解析结果的归属信息。
pub const Resolved = struct {
    app: []u8,
    manifest: ?Manifest,
    bucket: ?[]u8,
    url: ?[]u8,
    warnings: std.array_list.Managed([]u8),
    allocator: std.mem.Allocator,

    /// 释放所有资源。
    pub fn deinit(self: *Resolved) void {
        self.allocator.free(self.app);
        if (self.manifest) |*m| m.deinit();
        if (self.bucket) |b| self.allocator.free(b);
        if (self.url) |u| self.allocator.free(u);
        for (self.warnings.items) |w| self.allocator.free(w);
        self.warnings.deinit();
    }
};

/// 判断是否以 http/https/ftp/ftps:// 或 UNC 开头（对齐 Get-Manifest 的正则）。
pub fn isUrlOrUnc(s: []const u8) bool {
    if (std.ascii.startsWithIgnoreCase(s, "http://") or std.ascii.startsWithIgnoreCase(s, "https://") or
        std.ascii.startsWithIgnoreCase(s, "ftp://") or std.ascii.startsWithIgnoreCase(s, "ftps://"))
    {
        return true;
    }
    return std.mem.startsWith(u8, s, "\\\\");
}

/// 从 URL 或路径取 app 名：取最后一个路径段，去掉末尾 .json（大小写不敏感）。
pub fn appnameFromUrl(allocator: std.mem.Allocator, url: []const u8) ![]u8 {
    const leaf_start = if (lastIndexOfSep(url)) |idx| idx + 1 else 0;
    var leaf = url[leaf_start..];
    if (std.mem.lastIndexOfScalar(u8, leaf, '?')) |q| leaf = leaf[0..q];
    if (std.mem.lastIndexOfScalar(u8, leaf, '#')) |h| leaf = leaf[0..h];
    if (leaf.len > 5 and std.ascii.endsWithIgnoreCase(leaf, ".json")) leaf = leaf[0 .. leaf.len - 5];
    return allocator.dupe(u8, leaf);
}

/// 读远程或 UNC 的 manifest，对齐 url_manifest。
pub fn urlManifest(allocator: std.mem.Allocator, io: std.Io, url: []const u8, warnings: *std.array_list.Managed([]u8)) !?Manifest {
    var body: ?[]u8 = null;
    if (std.mem.startsWith(u8, url, "\\\\")) {
        if (utils.readFileOwned(allocator, io, url, 8 << 20)) |t| {
            body = t;
        } else |_| {}
    } else {
        body = @import("http.zig").get(allocator, io, url, 8 << 20);
    }
    const text = body orelse return null;
    defer allocator.free(text);
    if (@import("manifest.zig").loadFromText(allocator, text) catch null) |m| return m;
    const w = try std.fmt.allocPrint(allocator, "Error parsing JSON at '{s}'.", .{url});
    try warnings.append(w);
    return null;
}

/// 取绝对路径（对齐 Convert-Path，只对存在的路径调用）。
fn convertPath(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ![]u8 {
    const real = std.Io.Dir.realPathFileAlloc(.cwd(), io, path, allocator) catch return allocator.dupe(u8, path);
    defer allocator.free(real);
    return allocator.dupe(u8, real);
}

/// 找最后一个路径分隔符（/ 或 \\）。
fn lastIndexOfSep(s: []const u8) ?usize {
    var i = s.len;
    while (i > 0) {
        i -= 1;
        if (s[i] == '/' or s[i] == '\\') return i;
    }
    return null;
}

/// 判断应用是否已安装（本地或全局），对齐 installed。
fn isInstalled(allocator: std.mem.Allocator, io: std.Io, p: paths_mod.Paths, app: []const u8, global: ?bool, no_junction: bool) !bool {
    const leaf = blk: {
        if (lastIndexOfSep(app)) |idx| break :blk app[idx + 1 ..];
        break :blk app;
    };
    if (global) |g| {
        const app_dir = try p.appDir(allocator, leaf, g);
        defer allocator.free(app_dir);
        if (!utils.pathExists(io, app_dir)) return false;
        const v = try install_info.selectCurrentVersion(allocator, io, app_dir, no_junction);
        defer if (v) |ver| allocator.free(ver);
        return v != null;
    }
    if (try isInstalled(allocator, io, p, leaf, false, no_junction)) return true;
    return isInstalled(allocator, io, p, leaf, true, no_junction);
}

/// 在本地 bucket 里找到的 manifest 与 bucket 名。
pub const FoundManifest = struct { manifest: Manifest, bucket: []u8 };

/// 在本地 bucket 里找 manifest，并记录多 bucket 命中的警告。
pub fn findAppBucketAll(
    allocator: std.mem.Allocator,
    io: std.Io,
    p: paths_mod.Paths,
    app: []const u8,
    warnings: *std.array_list.Managed([]u8),
) !?FoundManifest {
    const names = try buckets.listBuckets(allocator, io, p);
    defer {
        for (names) |n| allocator.free(n);
        allocator.free(names);
    }
    var first: ?FoundManifest = null;
    var first_name: ?[]u8 = null;
    errdefer {
        if (first) |*f| f.manifest.deinit();
        if (first_name) |n| allocator.free(n);
    }
    var matches: usize = 0;
    for (names) |name| {
        const mpath = try buckets.manifestPath(allocator, io, p, app, name);
        const path = mpath orelse continue;
        defer allocator.free(path);
        const m = (@import("manifest.zig").loadFromFile(allocator, io, path) catch null) orelse continue;
        matches += 1;
        if (first == null) {
            first = .{ .manifest = m, .bucket = try allocator.dupe(u8, name) };
            first_name = try allocator.dupe(u8, name);
        } else {
            var mm = m;
            mm.deinit();
        }
    }
    if (matches > 1) {
        if (first_name) |fnm| {
            const w = try std.fmt.allocPrint(allocator, "Multiple buckets contain manifest '{s}', the current selection is '{s}/{s}'.", .{ app, fnm, app });
            try warnings.append(w);
        }
    }
    if (first_name) |n| allocator.free(n);
    return first;
}

/// 读取 manifest 文件并解析，失败返回 null。
fn parseJsonFile(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !?Manifest {
    return @import("manifest.zig").loadFromFile(allocator, io, path) catch null;
}

/// 核心流程：按原生 Get-Manifest 的顺序定位 manifest。
pub fn resolve(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const utils.Environ,
    p: paths_mod.Paths,
    app_in: []const u8,
) !Resolved {
    _ = environ;
    var app_name: []u8 = try allocator.dupe(u8, std.mem.trimStart(u8, app_in, "/"));
    errdefer allocator.free(app_name);
    var manifest: ?Manifest = null;
    var bucket: ?[]u8 = null;
    var url: ?[]u8 = null;
    var warnings = std.array_list.Managed([]u8).init(allocator);
    errdefer {
        for (warnings.items) |w| allocator.free(w);
        warnings.deinit();
    }
    const no_junction = env.configGetBool(allocator, p.root, "no_junction");

    if (isUrlOrUnc(app_name)) {
        url = try allocator.dupe(u8, app_name);
        allocator.free(app_name);
        app_name = try appnameFromUrl(allocator, url.?);
        manifest = try urlManifest(allocator, io, url.?, &warnings);
    } else {
        // 带别的 bucket 前缀（至少一个 / 且不在开头）时跳过已安装信息
        const has_slash_form = blk: {
            if (std.mem.indexOfScalar(u8, app_name, '/')) |slash| break :blk slash > 0;
            break :blk false;
        };
        if (!has_slash_form and try isInstalled(allocator, io, p, app_name, null, no_junction)) {
            const global = try isInstalled(allocator, io, p, app_name, true, no_junction);
            const app_dir = try p.appDir(allocator, app_name, global);
            defer allocator.free(app_dir);
            var ver_opt = try install_info.selectCurrentVersion(allocator, io, app_dir, no_junction);
            if (ver_opt == null) {
                const parsed = buckets.parseApp(app_name);
                if (!std.mem.eql(u8, parsed.app, app_name)) {
                    allocator.free(app_name);
                    app_name = try allocator.dupe(u8, parsed.app);
                    const dir2 = try p.appDir(allocator, app_name, global);
                    defer allocator.free(dir2);
                    ver_opt = try install_info.selectCurrentVersion(allocator, io, dir2, no_junction);
                }
            }
            if (ver_opt) |ver| {
                defer allocator.free(ver);
                const version_dir = try p.versionDir(allocator, app_name, ver, global);
                defer allocator.free(version_dir);
                var info = try install_info.load(allocator, io, version_dir);
                defer info.deinit(allocator);
                if (info.raw != null) {
                    if (info.bucket) |b| {
                        bucket = try allocator.dupe(u8, b);
                        manifest = try buckets.loadManifest(allocator, io, p, app_name, b, null);
                        if (manifest == null) {
                            // loadManifest 已含 deprecated 回退
                        }
                    } else {
                        if (info.url) |u| {
                            url = try allocator.dupe(u8, u);
                            if (isUrlOrUnc(u)) {
                                manifest = try urlManifest(allocator, io, u, &warnings);
                            }
                            if (manifest == null) {
                                if (utils.pathExists(io, u)) {
                                    const abs = try convertPath(allocator, io, u);
                                    defer allocator.free(abs);
                                    allocator.free(url.?);
                                    url = try allocator.dupe(u8, abs);
                                    manifest = try parseJsonFile(allocator, io, abs);
                                } else {
                                    manifest = try install_info.loadInstalledManifest(allocator, io, version_dir);
                                }
                            }
                        } else {
                            manifest = try install_info.loadInstalledManifest(allocator, io, version_dir);
                        }
                    }
                }
            }
        } else {
            const parsed = buckets.parseApp(app_name);
            if (parsed.bucket) |b| {
                // app_name 可能带 @version，替换成 parse_app 的 app 部分
                const bucket_copy = try allocator.dupe(u8, b);
                if (parsed.app.ptr != app_name.ptr or parsed.app.len != app_name.len) {
                    const app_copy = try allocator.dupe(u8, parsed.app);
                    allocator.free(app_name);
                    app_name = app_copy;
                }
                bucket = bucket_copy;
                manifest = try buckets.loadManifest(allocator, io, p, app_name, bucket_copy, null);
            } else {
                if (try findAppBucketAll(allocator, io, p, app_name, &warnings)) |found| {
                    manifest = found.manifest;
                    bucket = found.bucket;
                } else {
                    if (utils.pathExists(io, app_name)) {
                        const abs = try convertPath(allocator, io, app_name);
                        defer allocator.free(abs);
                        url = try allocator.dupe(u8, abs);
                        allocator.free(app_name);
                        app_name = try appnameFromUrl(allocator, abs);
                        manifest = try parseJsonFile(allocator, io, abs);
                    } else {
                        if (std.mem.indexOfAny(u8, app_name, "/\\") != null or std.ascii.endsWithIgnoreCase(app_name, ".json")) {
                            url = try allocator.dupe(u8, app_name);
                        }
                        const old_name = app_name;
                        app_name = try appnameFromUrl(allocator, old_name);
                        allocator.free(old_name);
                    }
                }
            }
        }
    }
    return .{
        .app = app_name,
        .manifest = manifest,
        .bucket = bucket,
        .url = url,
        .warnings = warnings,
        .allocator = allocator,
    };
}

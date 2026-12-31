//! 下载、缓存与哈希校验，对齐 lib/download.ps1 的核心逻辑。
const std = @import("std");
const utils = @import("utils.zig");
const env = @import("env.zig");
const paths_mod = @import("paths.zig");
const manifest = @import("manifest.zig");
const manifest_ext = @import("manifest_ext.zig");
const console = @import("console.zig");

/// 运行外部命令，返回退出码与合并输出。
pub fn runCommand(allocator: std.mem.Allocator, io: std.Io, argv: []const []const u8) !struct { code: i32, out: []u8 } {
    const res = try std.process.run(allocator, io, .{
        .argv = argv,
        .cwd = .{ .path = "." },
        .stdout_limit = .limited(1 << 20),
        .stderr_limit = .limited(1 << 20),
        .create_no_window = true,
    });
    const code: i32 = switch (res.term) {
        .exited => |c| c,
        else => -1,
    };
    // 合并 stderr 到 stdout 便于报错
    var merged = std.array_list.Managed(u8).init(allocator);
    try merged.appendSlice(res.stdout);
    if (res.stderr.len > 0) try merged.appendSlice(res.stderr);
    allocator.free(res.stdout);
    allocator.free(res.stderr);
    return .{ .code = code, .out = try merged.toOwnedSlice() };
}

/// 计算 cache_path：优先旧格式（若已存在），否则新格式 app#version#sha256(url)[0..7]+ext。
pub fn cachePath(allocator: std.mem.Allocator, io: std.Io, cache_dir: []const u8, app: []const u8, version: []const u8, url: []const u8) ![]u8 {
    // 旧格式：把非 [A-Za-z0-9_.-] 的连续串替换为 _
    var under = std.array_list.Managed(u8).init(allocator);
    defer under.deinit();
    var in_run = false;
    for (url) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '_' or c == '.' or c == '-') {
            try under.append(c);
            in_run = false;
        } else if (!in_run) {
            try under.append('_');
            in_run = true;
        }
    }
    const legacy = try std.fmt.allocPrint(allocator, "{s}#{s}#{s}", .{ app, version, under.items });
    defer allocator.free(legacy);
    const legacy_full = try std.fs.path.join(allocator, &[_][]const u8{ cache_dir, legacy });
    if (utils.pathExists(io, legacy_full)) return legacy_full;
    allocator.free(legacy_full);
    // 新格式：sha256(url) 前 7 位 + 扩展名
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(url, &digest, .{});
    const hexs = std.fmt.bytesToHex(digest, .lower);
    // 取扩展名（URL path 的最后 .ext）
    var path_part = url;
    if (std.mem.indexOfScalar(u8, path_part, '#')) |h| path_part = path_part[0..h];
    if (std.mem.indexOfScalar(u8, path_part, '?')) |q| path_part = path_part[0..q];
    var ext: []const u8 = "";
    if (std.mem.lastIndexOfScalar(u8, path_part, '.')) |dot| {
        const cand = path_part[dot..];
        var ok = true;
        for (cand[1..]) |c| {
            if (c == '/' or c == '\\') {
                ok = false;
                break;
            }
        }
        if (ok) ext = cand;
    }
    const fname = try std.fmt.allocPrint(allocator, "{s}#{s}#{s}{s}", .{ app, version, hexs[0..7], ext });
    defer allocator.free(fname);
    return std.fs.path.join(allocator, &[_][]const u8{ cache_dir, fname });
}

/// 用 curl.exe 下载 url 到 dest。成功返回 true。
pub fn downloadUrl(allocator: std.mem.Allocator, io: std.Io, url: []const u8, dest: []const u8, cookie: ?[]const u8) !bool {
    // 确保目标父目录存在
    if (std.fs.path.dirname(dest)) |dir| {
        std.Io.Dir.createDirPath(.cwd(), io, dir) catch {};
    }
    var argv = std.array_list.Managed([]const u8).init(allocator);
    defer argv.deinit();
    try argv.appendSlice(&[_][]const u8{ "curl.exe", "-L", "-s", "-S", "-f", "--retry", "2", "-o", dest });
    const cookie_arg = if (cookie) |c| try std.fmt.allocPrint(allocator, "Cookie: {s}", .{c}) else null;
    defer if (cookie_arg) |c| allocator.free(c);
    if (cookie_arg) |c| {
        try argv.append("-H");
        try argv.append(c);
    }
    try argv.append(url);
    const r = try runCommand(allocator, io, argv.items);
    defer allocator.free(r.out);
    if (r.code != 0) {
        // 用 stderr/stdout 信息提示（与原生相近但简化）
        if (r.out.len > 0) {
            const trimmed = std.mem.trim(u8, r.out, "\r\n");
            if (trimmed.len > 0) {
                // 原生把异常对象打到 DarkRed 再报 URL invalid；这里留给上层
            }
        }
        return false;
    }
    return true;
}

/// 下载到 cache（必要时），然后复制/移动到目标。对齐 Invoke-CachedDownload。
pub fn cachedDownload(
    allocator: std.mem.Allocator,
    io: std.Io,
    out: *std.Io.Writer,
    cache_dir: []const u8,
    app: []const u8,
    version: []const u8,
    url: []const u8,
    to: ?[]const u8,
    cookie: ?[]const u8,
    use_cache: bool,
) !void {
    const cached = try cachePath(allocator, io, cache_dir, app, version, url);
    defer allocator.free(cached);
    if (!utils.pathExists(io, cached) or !use_cache) {
        if (!utils.pathExists(io, cache_dir)) std.Io.Dir.createDirPath(.cwd(), io, cache_dir) catch {};
        const tmp = try std.fmt.allocPrint(allocator, "{s}.download", .{cached});
        defer allocator.free(tmp);
        const ok = try downloadUrl(allocator, io, url, tmp, cookie);
        if (!ok) {
            std.Io.Dir.deleteFileAbsolute(io, tmp) catch {};
            return error.DownloadFailed;
        }
        if (utils.pathExists(io, cached)) std.Io.Dir.deleteFileAbsolute(io, cached) catch {};
        std.Io.Dir.renameAbsolute(tmp, cached, io) catch {
            // 跨盘/占用时复制
            std.Io.Dir.copyFileAbsolute(tmp, cached, io, .{}) catch return error.DownloadFailed;
            std.Io.Dir.deleteFileAbsolute(io, tmp) catch {};
        };
    } else {
        const remote_name = try manifest_ext.urlRemoteFilename(allocator, url);
        defer allocator.free(remote_name);
        try out.print("Loading {s} from cache\r\n", .{remote_name});
    }
    if (to) |dest| {
        if (utils.pathExists(io, dest)) std.Io.Dir.deleteFileAbsolute(io, dest) catch {};
        if (use_cache) {
            std.Io.Dir.copyFileAbsolute(cached, dest, io, .{}) catch return error.DownloadFailed;
        } else {
            std.Io.Dir.renameAbsolute(cached, dest, io) catch {
                std.Io.Dir.copyFileAbsolute(cached, dest, io, .{}) catch return error.DownloadFailed;
                std.Io.Dir.deleteFileAbsolute(io, cached) catch {};
            };
        }
    }
}

/// 计算文件哈希（hex 小写）。
pub fn fileHash(allocator: std.mem.Allocator, io: std.Io, path: []const u8, algo: []const u8) !?[]u8 {
    const data = utils.readFileOwned(allocator, io, path, 2 << 30) catch return null;
    defer allocator.free(data);
    if (std.ascii.eqlIgnoreCase(algo, "sha256")) {
        var d: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(data, &d, .{});
        const hex = std.fmt.bytesToHex(d, .lower);
        return try allocator.dupe(u8, &hex);
    } else if (std.ascii.eqlIgnoreCase(algo, "sha512")) {
        var d: [64]u8 = undefined;
        std.crypto.hash.sha2.Sha512.hash(data, &d, .{});
        const hex = std.fmt.bytesToHex(d, .lower);
        return try allocator.dupe(u8, &hex);
    } else if (std.ascii.eqlIgnoreCase(algo, "sha1")) {
        var d: [20]u8 = undefined;
        std.crypto.hash.Sha1.hash(data, &d, .{});
        const hex = std.fmt.bytesToHex(d, .lower);
        return try allocator.dupe(u8, &hex);
    } else if (std.ascii.eqlIgnoreCase(algo, "md5")) {
        var d: [16]u8 = undefined;
        std.crypto.hash.Md5.hash(data, &d, .{});
        const hex = std.fmt.bytesToHex(d, .lower);
        return try allocator.dupe(u8, &hex);
    }
    return null;
}

/// get_hash：拆出算法与期望值，不支持算法返回 null。
pub fn parseHash(multihash: []const u8) struct { algo: ?[]const u8, expected: []const u8 } {
    if (std.mem.indexOfScalar(u8, multihash, ':')) |colon| {
        const algo = multihash[0..colon];
        const expected = multihash[colon + 1 ..];
        if (std.ascii.eqlIgnoreCase(algo, "md5") or std.ascii.eqlIgnoreCase(algo, "sha1") or
            std.ascii.eqlIgnoreCase(algo, "sha256") or std.ascii.eqlIgnoreCase(algo, "sha512"))
        {
            return .{ .algo = algo, .expected = expected };
        }
        return .{ .algo = null, .expected = expected };
    }
    return .{ .algo = "sha256", .expected = multihash };
}

/// 取某个 url 对应的 hash（对齐 hash_for_url）。没有哈希返回 null。
pub fn hashForUrl(allocator: std.mem.Allocator, m: manifest.Manifest, url: []const u8, arch: []const u8) !?[]u8 {
    const hashes = try manifest_ext.archList(allocator, m, "hash", arch);
    defer manifest_ext.freeStrings(allocator, hashes);
    if (hashes.len == 0) return null;
    const urls = try manifest_ext.archList(allocator, m, "url", arch);
    defer manifest_ext.freeStrings(allocator, urls);
    for (urls, 0..) |u, i| {
        if (std.mem.eql(u8, u, url)) {
            if (i < hashes.len) return try allocator.dupe(u8, hashes[i]);
            return null;
        }
    }
    return null;
}

/// 校验文件哈希，输出对齐 check_hash。返回 true 表示通过。
pub fn checkHash(
    allocator: std.mem.Allocator,
    io: std.Io,
    out: *std.Io.Writer,
    file: []const u8,
    expected_hash: ?[]const u8,
    app_name: []const u8,
    url: []const u8,
) !bool {
    const fname = std.fs.path.basename(file);
    if (expected_hash == null) {
        const actual = (try fileHash(allocator, io, file, "sha256")) orelse "";
        defer allocator.free(actual);
        try console.warn(out, "Warning: No hash in manifest. SHA256 for '{s}' is:\n    {s}", .{ fname, actual });
        return true;
    }
    const remote_name = try manifest_ext.urlRemoteFilename(allocator, url);
    defer allocator.free(remote_name);
    try console.writeText(out, .none, false, try std.fmt.allocPrint(allocator, "Checking hash of \x1b[36m{s}\x1b[0m... ", .{remote_name}));
    const parsed = parseHash(expected_hash.?);
    if (parsed.algo == null) {
        try out.writeAll("\r\n");
        return false;
    }
    const actual_opt = try fileHash(allocator, io, file, parsed.algo.?);
    defer if (actual_opt) |a| allocator.free(a);
    const actual = actual_opt orelse "";
    if (!std.ascii.eqlIgnoreCase(actual, parsed.expected)) {
        try out.writeAll("\r\n");
        const msg = try std.fmt.allocPrint(allocator, "Hash check failed!\nApp:         {s}\nURL:         {s}\nExpected:    {s}\nActual:      {s}", .{ app_name, url, parsed.expected, actual });
        defer allocator.free(msg);
        try console.err(out, "{s}", .{msg});
        return false;
    }
    try console.writeLine(out, .darkgreen, console.useColor(), "OK.");
    return true;
}

/// 判断 aria2 助手是否可用且已启用（对齐 Test-Aria2Enabled）。
pub fn testAria2Enabled(allocator: std.mem.Allocator, io: std.Io, root: env.Root, p: paths_mod.Paths) bool {
    const exe = std.fs.path.join(allocator, &[_][]const u8{ p.apps, "aria2", "current", "aria2c.exe" }) catch return false;
    defer allocator.free(exe);
    if (!utils.pathExists(io, exe)) return false;
    return env.configGetBoolDefault(allocator, root, "aria2-enabled", true);
}

/// 下载/更新前打印 aria2 使用提示（三行 WARN）。
pub fn aria2Warnings(allocator: std.mem.Allocator, io: std.Io, root: env.Root, p: paths_mod.Paths, out: *std.Io.Writer) !void {
    if (!testAria2Enabled(allocator, io, root, p)) return;
    if (!env.configGetBoolDefault(allocator, root, "aria2-warning-enabled", true)) return;
    try console.warn(out, "Scoop uses 'aria2c' for multi-connection downloads.", .{});
    try console.warn(out, "Should it cause issues, run 'scoop config aria2-enabled false' to disable it.", .{});
    try console.warn(out, "To disable this warning, run 'scoop config aria2-warning-enabled false'.", .{});
}

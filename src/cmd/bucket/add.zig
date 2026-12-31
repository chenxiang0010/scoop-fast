//! scoop bucket add 子命令，对齐 lib/buckets.ps1 的 add_bucket / Convert-RepositoryUri。
const std = @import("std");
const utils = @import("../../utils.zig");
const env = @import("../../env.zig");
const paths_mod = @import("../../paths.zig");
const git = @import("../../git.zig");
const bucket_info = @import("../../bucket_info.zig");
const console = @import("../../console.zig");

/// 把 git 仓库地址规整成 provider/user/repo（对齐 Convert-RepositoryUri）。
/// 不合法时返回 null 并输出与原实现相同的 ERROR。
fn convertRepositoryUri(allocator: std.mem.Allocator, uri_in: []const u8) !?[]u8 {
    // 去掉末尾的 / 和可选 .git
    var u = uri_in;
    while (u.len > 0 and u[u.len - 1] == '/') u = u[0 .. u.len - 1];
    if (u.len >= 4 and std.ascii.eqlIgnoreCase(u[u.len - 4 ..], ".git")) u = u[0 .. u.len - 4];

    var rest: ?[]const u8 = null;
    // 形式一：scheme://... → 从 :// 之后开始
    if (std.mem.indexOf(u8, u, "://")) |idx| {
        rest = u[idx + 3 ..];
    } else if (std.mem.indexOfScalar(u8, u, '@')) |at| {
        // 形式二：git@provider:user/repo
        rest = u[at + 1 ..];
    }
    const body = rest orelse return null;
    // 跳过可选的 www.
    var b = body;
    if (b.len >= 4 and std.ascii.eqlIgnoreCase(b[0..4], "www.")) b = b[4..];

    // provider 到 : 或 / 为止
    var sep: usize = 0;
    while (sep < b.len and b[sep] != ':' and b[sep] != '/') : (sep += 1) {}
    if (sep == 0 or sep >= b.len) return null;
    const provider = b[0..sep];
    var after = b[sep..];
    if (after[0] == ':') {
        // 可选端口 :d+
        var k: usize = 1;
        while (k < after.len and std.ascii.isDigit(after[k])) : (k += 1) {}
        if (k == 1) return null;
        after = after[k..];
        if (after.len == 0 or (after[0] != '/' and after[0] != ':')) return null;
    }
    if (after.len == 0 or (after[0] != '/' and after[0] != ':')) return null;
    after = after[1..];
    // user 必须非空，repo 必须非空
    const slash = std.mem.indexOfScalar(u8, after, '/') orelse return null;
    if (slash == 0 or slash + 1 >= after.len) return null;
    const user = after[0..slash];
    const repo = after[slash + 1 ..];
    return try std.fmt.allocPrint(allocator, "{s}/{s}/{s}", .{ provider, user, repo });
}

/// 从 scoop 自带 buckets.json 查已知 bucket 的仓库地址（对齐 known_bucket_repo）。
fn knownBucketRepo(allocator: std.mem.Allocator, io: std.Io, p: paths_mod.Paths, name: []const u8) !?[]u8 {
    const json_path = try std.fs.path.join(allocator, &[_][]const u8{ p.root.home, "apps", "scoop", "current", "buckets.json" });
    defer allocator.free(json_path);
    const text = utils.readFileOwned(allocator, io, json_path, 1 << 20) catch return null;
    defer allocator.free(text);
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, text, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    var it = parsed.value.object.iterator();
    while (it.next()) |entry| {
        if (std.ascii.eqlIgnoreCase(entry.key_ptr.*, name)) {
            if (entry.value_ptr.* == .string) return try allocator.dupe(u8, entry.value_ptr.string);
        }
    }
    return null;
}

/// 列本地 bucket 名（直接读 buckets 目录，对齐 Get-LocalBucket 的集合）。
fn localBucketNames(allocator: std.mem.Allocator, io: std.Io, p: paths_mod.Paths) ![][]const u8 {
    var names = std.array_list.Managed([]const u8).init(allocator);
    var dir = std.Io.Dir.openDirAbsolute(io, p.buckets, .{ .iterate = true }) catch return names.toOwnedSlice();
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind == .directory) try names.append(try allocator.dupe(u8, entry.name));
    }
    return names.toOwnedSlice();
}

/// 判断 PATH 里有没有 git（对齐 Test-GitAvailable）。
fn gitAvailable(allocator: std.mem.Allocator, io: std.Io, environ: *const utils.Environ) bool {
    _ = allocator;
    _ = io;
    // 原生 Test-GitAvailable 就是 Get-Command git
    return utils.getEnv(environ, "PATH") != null;
}

/// 执行 bucket add，返回退出码（对齐 add_bucket）。
pub fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const utils.Environ,
    root: env.Root,
    p: paths_mod.Paths,
    name: []const u8,
    repo_in: ?[]const u8,
    out: *std.Io.Writer,
) !u8 {
    if (!gitAvailable(allocator, io, environ)) {
        try console.err(out, "Git is required for buckets. Run 'scoop install git' and try again.", .{});
        return 1;
    }
    const dir = try std.fs.path.join(allocator, &[_][]const u8{ p.buckets, name });
    defer allocator.free(dir);
    if (utils.pathExists(io, dir)) {
        try console.warn(out, "The '{s}' bucket already exists. To add this bucket again, first remove it by running 'scoop bucket rm {s}'.", .{ name, name });
        return 2;
    }
    var repo_owned: ?[]u8 = null;
    defer if (repo_owned) |r| allocator.free(r);
    if (repo_in) |r| {
        repo_owned = try allocator.dupe(u8, r);
    } else {
        repo_owned = try knownBucketRepo(allocator, io, p, name);
        if (repo_owned == null) {
            try console.err(out, "Unknown bucket '{s}'. Try specifying <repo>.", .{name});
            try out.writeAll("usage: scoop bucket add <name> [<repo>]\r\n");
            return 1;
        }
    }
    const repo = repo_owned.?;
    const uni_repo = (try convertRepositoryUri(allocator, repo)) orelse {
        try console.err(out, "{s} is not a valid Git URL!", .{repo});
        try console.err(out, "Please see https://git-scm.com/docs/git-clone#_git_urls for valid ones.", .{});
        return 1;
    };
    defer allocator.free(uni_repo);
    // 检查重复仓库
    const locals = try localBucketNames(allocator, io, p);
    defer {
        for (locals) |n| allocator.free(n);
        allocator.free(locals);
    }
    for (locals) |b| {
        const dotgit = try std.fs.path.join(allocator, &[_][]const u8{ p.buckets, b, ".git" });
        defer allocator.free(dotgit);
        if (!utils.pathExists(io, dotgit)) continue;
        const bdir = try std.fs.path.join(allocator, &[_][]const u8{ p.buckets, b });
        defer allocator.free(bdir);
        var gr = try git.run(allocator, io, bdir, &[_][]const u8{ "config", "--get", "remote.origin.url" });
        defer gr.deinit(allocator);
        const remote = std.mem.trimEnd(u8, gr.stdout, "\r\n");
        if (try convertRepositoryUri(allocator, remote)) |ur| {
            defer allocator.free(ur);
            if (std.mem.eql(u8, ur, uni_repo)) {
                try console.warn(out, "Bucket {s} already exists for {s}", .{ b, repo });
                return 2;
            }
        }
    }

    try console.writeText(out, .none, false, "Checking repo... ");
    var ls = try git.run(allocator, io, ".", &[_][]const u8{ "ls-remote", repo });
    defer ls.deinit(allocator);
    if (!ls.ok()) {
        const err_text = std.mem.trimEnd(u8, if (ls.stderr.len > 0) ls.stderr else ls.stdout, "\r\n");
        try console.err(out, "'{s}' doesn't look like a valid git repository\n\nError given:\n{s}", .{ repo, err_text });
        return 1;
    }
    if (!utils.pathExists(io, p.buckets)) std.Io.Dir.createDirPath(.cwd(), io, p.buckets) catch {};
    if (!utils.pathExists(io, dir)) std.Io.Dir.createDirPath(.cwd(), io, dir) catch {};
    var clone = try git.run(allocator, io, ".", &[_][]const u8{ "clone", repo, dir, "-q" });
    defer clone.deinit(allocator);
    if (!clone.ok()) {
        const err_text = std.mem.trimEnd(u8, if (clone.stdout.len > 0) clone.stdout else clone.stderr, "\r\n");
        try console.err(out, "Failed to clone '{s}' to '{s}'.\n\nError given:\n{s}\n\nPlease check the repository URL or network connection and try again.", .{ repo, dir, err_text });
        utils.removeTree(io, dir);
        return 1;
    }
    try out.writeAll("OK.\r\n");
    if (env.configGetBool(allocator, root, "USE_SQLITE_CACHE")) {
        try console.info(out, "Updating cache...", .{});
    }
    if (console.useColor()) {
        try console.writeLine(out, .darkgreen, true, try std.fmt.allocPrint(allocator, "The {s} bucket was added successfully.", .{name}));
    } else {
        try out.print("The {s} bucket was added successfully.\r\n", .{name});
    }
    return 0;
}

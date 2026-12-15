//! git 调用封装。status 的远程检查靠它，并行执行由调用方负责。

const std = @import("std");
const utils = @import("utils.zig");

/// 一次 git 命令的结果。
pub const GitResult = struct {
    /// 退出码，非 0 表示失败
    code: i32,
    stdout: []u8,
    stderr: []u8,

    pub fn deinit(self: *GitResult, allocator: std.mem.Allocator) void {
        allocator.free(self.stdout);
        allocator.free(self.stderr);
    }

    /// 是否成功
    pub fn ok(self: GitResult) bool {
        return self.code == 0;
    }
};

/// 在指定目录执行 git。argv 不含 "git" 前缀。
pub fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    cwd: []const u8,
    args: []const []const u8,
) !GitResult {
    var argv = std.array_list.Managed([]const u8).init(allocator);
    defer argv.deinit();
    try argv.append("git");
    for (args) |a| try argv.append(a);

    const res = try std.process.run(allocator, io, .{
        .argv = argv.items,
        .cwd = .{ .path = cwd },
        .stdout_limit = .limited(8 << 20),
        .stderr_limit = .limited(1 << 20),
        .create_no_window = true,
    });

    const code: i32 = switch (res.term) {
        .exited => |c| c,
        else => -1,
    };
    return .{ .code = code, .stdout = res.stdout, .stderr = res.stderr };
}

/// 判断目录是否是 git 仓库（存在 .git）。
pub fn isRepo(allocator: std.mem.Allocator, io: std.Io, dir: []const u8) bool {
    const p = std.fs.path.join(allocator, &[_][]const u8{ dir, ".git" }) catch return false;
    defer allocator.free(p);
    return utils.pathExists(io, p);
}

/// 从 .git/HEAD 直接读分支名（"ref: refs/heads/<name>"）。
/// 省一次 git 进程启动（~45ms）；读不到或 detached HEAD 返回 null，由调用方回退。
fn readHeadBranch(allocator: std.mem.Allocator, io: std.Io, dir: []const u8) ?[]const u8 {
    const head_path = std.fs.path.join(allocator, &[_][]const u8{ dir, ".git", "HEAD" }) catch return null;
    defer allocator.free(head_path);
    const content = utils.readFileOwned(allocator, io, head_path, 4096) catch return null;
    defer allocator.free(content);
    const trimmed = std.mem.trim(u8, content, " \r\n\t");
    const prefix = "ref: refs/heads/";
    if (!std.mem.startsWith(u8, trimmed, prefix)) return null;
    const name = trimmed[prefix.len..];
    if (name.len == 0) return null;
    return allocator.dupe(u8, name) catch null;
}

/// 取当前分支名，失败返回 null。
pub fn currentBranch(allocator: std.mem.Allocator, io: std.Io, dir: []const u8) ?[]const u8 {
    // 快路径：直接读 .git/HEAD
    if (readHeadBranch(allocator, io, dir)) |b| return b;
    var r = run(allocator, io, dir, &[_][]const u8{ "branch", "--show-current" }) catch return null;
    defer r.deinit(allocator);
    if (!r.ok()) return null;
    const trimmed = std.mem.trim(u8, r.stdout, " \r\n\t");
    if (trimmed.len == 0) return null;
    return allocator.dupe(u8, trimmed) catch null;
}

/// 直接从 `.git/config` 读 `remote "origin"` 的 url，省一次 git 进程启动（~60ms）。
/// 解析失败（没有该节、多个 url、文件读不到）返回 null，调用方回退到 `git config`。
pub fn readOriginUrl(allocator: std.mem.Allocator, io: std.Io, dir: []const u8) ?[]u8 {
    const cfg_path = std.fs.path.join(allocator, &[_][]const u8{ dir, ".git", "config" }) catch return null;
    defer allocator.free(cfg_path);
    const content = utils.readFileOwned(allocator, io, cfg_path, 1 << 20) catch return null;
    defer allocator.free(content);

    var in_origin = false;
    var result: ?[]u8 = null;
    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;
        // 节头：[remote "origin"]
        if (line[0] == '[') {
            in_origin = isOriginSection(line);
            continue;
        }
        if (!in_origin) continue;
        // 只认 url = xxx 这种键值对
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = std.mem.trim(u8, line[0..eq], " \t");
        if (!std.ascii.eqlIgnoreCase(key, "url")) continue;
        const val = std.mem.trim(u8, line[eq + 1 ..], " \t");
        if (val.len == 0) continue;
        // 多个 url 时与 git config 一致取第一个
        if (result == null) result = allocator.dupe(u8, val) catch null;
    }
    return result;
}

/// 判断一行是不是 `[remote "origin"]` 节头（节名大小写不敏感）。
fn isOriginSection(line: []const u8) bool {
    // 去掉尾部注释与空白
    const end = std.mem.indexOfScalar(u8, line, ']') orelse return false;
    var inner = std.mem.trim(u8, line[1..end], " \t");
    if (inner.len == 0) return false;
    if (!std.ascii.startsWithIgnoreCase(inner, "remote")) return false;
    inner = std.mem.trim(u8, inner["remote".len..], " \t");
    if (inner.len < 2) return false;
    if (inner[0] != '"' or inner[inner.len - 1] != '"') return false;
    const name = inner[1 .. inner.len - 1];
    return std.ascii.eqlIgnoreCase(name, "origin");
}

/// fetch 一个仓库，返回退出码。
pub fn fetch(allocator: std.mem.Allocator, io: std.Io, dir: []const u8) i32 {
    var r = run(allocator, io, dir, &[_][]const u8{ "fetch", "-q", "origin" }) catch return -1;
    defer r.deinit(allocator);
    return r.code;
}

/// 列出 HEAD..origin/<branch> 的提交，返回原始输出。
pub fn logBehind(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: []const u8,
    branch: []const u8,
) !GitResult {
    const range = try std.fmt.allocPrint(allocator, "HEAD..origin/{s}", .{branch});
    defer allocator.free(range);
    return run(allocator, io, dir, &[_][]const u8{ "log", range, "--oneline" });
}

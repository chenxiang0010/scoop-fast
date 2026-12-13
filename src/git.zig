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

/// 取当前分支名，失败返回 null。
pub fn currentBranch(allocator: std.mem.Allocator, io: std.Io, dir: []const u8) ?[]const u8 {
    var r = run(allocator, io, dir, &[_][]const u8{ "branch", "--show-current" }) catch return null;
    defer r.deinit(allocator);
    if (!r.ok()) return null;
    const trimmed = std.mem.trim(u8, r.stdout, " \r\n\t");
    if (trimmed.len == 0) return null;
    return allocator.dupe(u8, trimmed) catch null;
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

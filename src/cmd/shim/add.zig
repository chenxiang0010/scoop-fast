//! scoop shim add 子命令，对齐 libexec/scoop-shim.ps1 的 add 分支。
const std = @import("std");
const utils = @import("../../utils.zig");
const env = @import("../../env.zig");
const paths_mod = @import("../../paths.zig");
const shims = @import("../../shims.zig");
const console = @import("../../console.zig");
const parse = @import("parse.zig");

/// 执行 shim add，返回退出码。
pub fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const utils.Environ,
    root: env.Root,
    p: paths_mod.Paths,
    global: bool,
    positions: []const []const u8,
    out: *std.Io.Writer,
) !u8 {
    if (positions.len < 2 or positions[1].len == 0) {
        try console.err(out, "<command_path> must be specified for subcommand 'add'", .{});
        try out.writeAll("Usage: scoop shim <subcommand> [<shim_name>...] [options] [other_args]\r\n");
        return 1;
    }
    const shim_name = positions[0];
    const orig_cmd = positions[1];
    var cmd_path = try allocator.dupe(u8, orig_cmd);
    defer allocator.free(cmd_path);
    if (std.mem.indexOfAny(u8, orig_cmd, "\\/") == null) {
        const dir = if (global) p.shims_global else p.shims;
        const found_shim = try parse.findShimPath(allocator, io, dir, orig_cmd);
        var resolved: ?[]u8 = null;
        if (found_shim) |fs| {
            defer allocator.free(fs);
            resolved = try parse.shimTarget(allocator, io, fs);
        }
        if (resolved) |r| {
            allocator.free(cmd_path);
            cmd_path = r;
        } else if (utils.getEnv(environ, "PATH")) |path_env| {
            if (try parse.findInPath(allocator, io, path_env, orig_cmd)) |ex| {
                allocator.free(cmd_path);
                cmd_path = ex;
            }
        }
    }
    if (cmd_path.len > 0 and utils.pathExists(io, cmd_path)) {
        try out.print("Adding {s} shim \x1b[36m{s}\x1b[0m...\r\n", .{ if (global) "global" else "local", shim_name });
        // 多余参数按空格拼起来作为 shim 参数
        var args_buf = std.array_list.Managed(u8).init(allocator);
        defer args_buf.deinit();
        for (positions[2..], 0..) |a, i| {
            if (i > 0) try args_buf.append(' ');
            try args_buf.appendSlice(a);
        }
        const arg_opt: ?[]const u8 = if (args_buf.items.len > 0) args_buf.items else null;
        shims.shim(allocator, io, root, p, cmd_path, global, shim_name, arg_opt, out) catch |e| {
            if (e == error.Abort) return 1;
            return e;
        };
        return 0;
    }
    try console.err(out, "Command path does not exist: \x1b[36m{s}\x1b[31m", .{orig_cmd});
    return 3;
}

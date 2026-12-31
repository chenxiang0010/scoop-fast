//! scoop shim rm 子命令，对齐 libexec/scoop-shim.ps1 的 rm 分支。
const std = @import("std");
const utils = @import("../../utils.zig");
const env = @import("../../env.zig");
const paths_mod = @import("../../paths.zig");
const shims = @import("../../shims.zig");
const console = @import("../../console.zig");
const parse = @import("parse.zig");

/// 执行 shim rm，返回退出码。
pub fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    p: paths_mod.Paths,
    global: bool,
    positions: []const []const u8,
    out: *std.Io.Writer,
) !u8 {
    _ = env;
    const dir = if (global) p.shims_global else p.shims;
    var failed = std.array_list.Managed([]const u8).init(allocator);
    defer failed.deinit();
    for (positions) |name| {
        const found = try parse.findShimPath(allocator, io, dir, name);
        if (found) |f| {
            defer allocator.free(f);
            try shims.rmShim(allocator, io, dir, name, null, out);
        } else {
            try failed.append(name);
        }
    }
    if (failed.items.len > 0) {
        for (failed.items) |name| {
            try console.err(out, "{s} shim not found: \x1b[36m{s}\x1b[31m", .{ if (global) "Global" else "Local", name });
        }
        return 3;
    }
    return 0;
}

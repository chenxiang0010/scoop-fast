//! scoop bucket rm 子命令，对齐 lib/buckets.ps1 的 rm_bucket。
const std = @import("std");
const utils = @import("../../utils.zig");
const env = @import("../../env.zig");
const paths_mod = @import("../../paths.zig");
const console = @import("../../console.zig");

/// 执行 bucket rm，返回退出码（对齐 rm_bucket）。
pub fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    root: env.Root,
    p: paths_mod.Paths,
    name: []const u8,
    out: *std.Io.Writer,
) !u8 {
    const dir = try std.fs.path.join(allocator, &[_][]const u8{ p.buckets, name });
    defer allocator.free(dir);
    if (!utils.pathExists(io, dir)) {
        try console.err(out, "'{s}' bucket not found.", .{name});
        return 1;
    }
    std.Io.Dir.deleteTree(.cwd(), io, dir) catch {
        try console.err(out, "Failed to remove '{s}' bucket.", .{name});
        return 1;
    };
    if (env.configGetBool(allocator, root, "USE_SQLITE_CACHE")) {
        try console.info(out, "Updating cache...", .{});
    }
    if (console.useColor()) {
        try console.writeLine(out, .darkgreen, true, try std.fmt.allocPrint(allocator, "The {s} bucket was removed successfully.", .{name}));
    } else {
        try out.print("The {s} bucket was removed successfully.\r\n", .{name});
    }
    return 0;
}

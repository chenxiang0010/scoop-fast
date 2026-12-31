//! scoop shim alter 子命令，对齐 libexec/scoop-shim.ps1 的 alter 分支。
const std = @import("std");
const utils = @import("../../utils.zig");
const env = @import("../../env.zig");
const paths_mod = @import("../../paths.zig");
const console = @import("../../console.zig");
const info_mod = @import("info.zig");
const parse = @import("parse.zig");

/// 去掉最后一段扩展名。
fn stripLastExt(s: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, s, '.')) |dot| return s[0..dot];
    return s;
}

/// 执行 shim alter，返回退出码（交互式选择默认来源）。
pub fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const utils.Environ,
    p: paths_mod.Paths,
    global: bool,
    positions: []const []const u8,
    out: *std.Io.Writer,
) !u8 {
    if (positions.len == 0) return 1;
    const name = positions[0];
    const dir = if (global) p.shims_global else p.shims;
    const found = try parse.findShimPath(allocator, io, dir, name);
    if (found == null) {
        try console.err(out, "{s} shim not found: \x1b[36m{s}\x1b[31m", .{ if (global) "Global" else "Local", name });
        const other_dir = if (global) p.shims else p.shims_global;
        if (try parse.findShimPath(allocator, io, other_dir, name)) |other| {
            allocator.free(other);
            try out.print("But a {s} shim exists, run 'scoop shim alter {s}{s}' to alternate its source.\r\n", .{ if (global) "local" else "global", name, if (!global) " --global" else "" });
            return 2;
        }
        return 3;
    }
    defer allocator.free(found.?);
    var info = try info_mod.inspect(allocator, io, environ, p, found.?, p.shims_global);
    defer info.deinit(allocator);
    if (info.alternatives == null) {
        try console.err(out, "No alternatives of \x1b[36m{s}\x1b[31m found.", .{name});
        return 2;
    }
    const alts = info.alternatives.?;
    // 拆出候选应用列表（空格分隔）
    var apps = std.array_list.Managed([]const u8).init(allocator);
    defer apps.deinit();
    var it = std.mem.splitScalar(u8, alts, ' ');
    while (it.next()) |a| {
        if (a.len > 0) try apps.append(a);
    }
    // 打印与 PowerShell PromptForChoice 类似的提示
    try out.print("Alternatives of '{s}' command\r\nPlease choose one that provides '{s}' as default:\r\n", .{ name, name });
    for (apps.items, 0..) |a, i| {
        try out.print("[{d}] {s}\r\n", .{ i + 1, a });
    }
    try out.writeAll("? ");
    var rbuf: [256]u8 = undefined;
    var fr = std.Io.File.stdin().reader(io, &rbuf);
    var buf: [256]u8 = undefined;
    const n = fr.interface.readSliceShort(&buf) catch 0;
    const line = std.mem.trim(u8, buf[0..n], " \r\n\t");
    const choice = std.fmt.parseInt(usize, line, 10) catch 1;
    if (choice <= 1 or choice > apps.items.len) {
        try out.print("\x1b[36m{s}\x1b[0m is already from \x1b[33m{s}\x1b[0m, nothing changed.\r\n", .{ name, info.source });
        return 0;
    }
    const new_app = apps.items[choice - 1];
    try out.print("Use \x1b[36m{s}\x1b[0m from \x1b[33m{s}\x1b[0m as default... ", .{ name, new_app });
    const path_no_ext = stripLastExt(found.?);
    const exts = [_][]const u8{ "", ".shim", ".cmd", ".ps1" };
    for (exts) |ext| {
        const old_path = try std.fmt.allocPrint(allocator, "{s}{s}", .{ path_no_ext, ext });
        defer allocator.free(old_path);
        const new_path = try std.fmt.allocPrint(allocator, "{s}.{s}", .{ old_path, new_app });
        defer allocator.free(new_path);
        if (!utils.pathExists(io, old_path)) continue;
        const bak_path = try std.fmt.allocPrint(allocator, "{s}.{s}", .{ old_path, info.source });
        defer allocator.free(bak_path);
        std.Io.Dir.renameAbsolute(old_path, bak_path, io) catch {};
        if (utils.pathExists(io, new_path)) {
            std.Io.Dir.renameAbsolute(new_path, old_path, io) catch {};
        }
    }
    try out.writeAll("Done.\r\n");
    return 0;
}

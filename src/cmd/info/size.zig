//! scoop info 的体积统计：Installed size（仅 verbose）。
//! 对齐 libexec/scoop-info.ps1 里 Current/Old/Persisted/Cached/Total 那一段。

const std = @import("std");
const utils = @import("../../utils.zig");
const size_fmt = @import("../../size.zig");
const fmt = @import("format.zig");
const InfoOut = @import("out.zig").InfoOut;
const Ctx = @import("ctx.zig").Ctx;

/// 写入 Installed size 字段（仅 verbose 且已安装时）。
pub fn add(ctx: Ctx, out: *InfoOut) !void {
    if (!ctx.verbose or ctx.installed == null) return;
    const allocator = ctx.allocator;

    const app_root = try ctx.p.appDir(allocator, ctx.app, ctx.global);
    defer allocator.free(app_root);
    const total_size = utils.dirSize(allocator, ctx.io, app_root);
    const current_size = utils.dirSize(allocator, ctx.io, ctx.dir_current);
    const persist_size = utils.dirSize(allocator, ctx.io, ctx.dir_persist);
    const cache_size = cacheSize(allocator, ctx);

    const old_size = if (total_size > current_size) total_size - current_size else 0;
    if (old_size + persist_size + cache_size == 0) {
        try out.addOwned("Installed size", try size_fmt.format(allocator, current_size));
        return;
    }

    var lines = std.array_list.Managed(u8).init(allocator);
    defer lines.deinit();
    try fmt.appendSizeLine(allocator, &lines, "Current version:  ", current_size);
    try fmt.appendSizeLine(allocator, &lines, "Old versions:     ", old_size);
    try fmt.appendSizeLine(allocator, &lines, "Persisted data:   ", persist_size);
    try fmt.appendSizeLine(allocator, &lines, "Cached downloads: ", cache_size);
    try fmt.appendSizeLine(allocator, &lines, "Total:            ", total_size + persist_size + cache_size);
    try out.add("Installed size", lines.items);
}

/// 累加 cache 目录下属于该 app 的条目体积，命名规则是 `<app>#...`。
fn cacheSize(allocator: std.mem.Allocator, ctx: Ctx) u64 {
    var total: u64 = 0;
    const cache_dir = std.Io.Dir.openDirAbsolute(ctx.io, ctx.p.cache, .{ .iterate = true }) catch return 0;
    var cd = cache_dir;
    defer cd.close(ctx.io);
    var it = cd.iterate();
    while (it.next(ctx.io) catch null) |entry| {
        if (!std.mem.startsWith(u8, entry.name, ctx.app)) continue;
        // 必须正好是 "<app>#"，避免 "git" 匹配到 "git-lfs#..."
        if (entry.name.len <= ctx.app.len or entry.name[ctx.app.len] != '#') continue;
        const cp = std.fs.path.join(allocator, &[_][]const u8{ ctx.p.cache, entry.name }) catch continue;
        defer allocator.free(cp);
        total += utils.dirSize(allocator, ctx.io, cp);
    }
    return total;
}

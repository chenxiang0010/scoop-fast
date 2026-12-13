//! scoop info 的 Environment 与 Path Added 字段。
//! 对齐 libexec/scoop-info.ps1 里 env_set / env_add_path 两段。

const std = @import("std");
const fmt = @import("format.zig");
const InfoOut = @import("out.zig").InfoOut;
const Ctx = @import("ctx.zig").Ctx;

/// 写入 Environment 与 Path Added。
pub fn add(ctx: Ctx, out: *InfoOut) !void {
    try addEnvironment(ctx, out);
    try addPathAdded(ctx, out);
}

/// Environment：键按字母序输出（对齐 PowerShell 的 Get-Member），只替换 `$dir`。
fn addEnvironment(ctx: Ctx, out: *InfoOut) !void {
    const allocator = ctx.allocator;
    const env_obj = ctx.m.archSpecific("env_set", "64bit") orelse return;
    if (env_obj != .object) return;

    // 按键名排序，对齐 Get-Member 的输出顺序
    var keys = std.array_list.Managed([]const u8).init(allocator);
    defer keys.deinit();
    var kit = env_obj.object.iterator();
    while (kit.next()) |entry| try keys.append(entry.key_ptr.*);
    std.mem.sort([]const u8, keys.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);

    var lines = std.array_list.Managed(u8).init(allocator);
    defer lines.deinit();
    for (keys.items) |key| {
        const val = env_obj.object.get(key).?;
        if (lines.items.len > 0) try lines.append('\n');
        try lines.appendSlice(key);
        try lines.appendSlice(" = ");
        if (val == .string) {
            // 注意：原生只替换 `$dir`，`$persist_dir` 原样保留
            const subst = try fmt.replaceAll(allocator, val.string, "$dir", ctx.dir_current);
            defer allocator.free(subst);
            try lines.appendSlice(subst);
        }
    }
    if (lines.items.len > 0) try out.add("Environment", lines.items);
}

/// Path Added：`.` 展开成 current 目录，其余拼成 current\<path>。
fn addPathAdded(ctx: Ctx, out: *InfoOut) !void {
    const allocator = ctx.allocator;
    // 注意：返回的字符串指向 manifest 的 arena，不能单独 free
    const paths = try ctx.m.archSpecificStrings("env_add_path", "64bit", allocator);
    defer allocator.free(paths);
    if (paths.len == 0) return;

    var lines = std.array_list.Managed(u8).init(allocator);
    defer lines.deinit();
    var first = true;
    for (paths) |x| {
        if (x.len == 0) continue;
        if (!first) try lines.append('\n');
        first = false;
        try lines.appendSlice(ctx.dir_current);
        if (!std.mem.eql(u8, x, ".")) {
            try lines.append('\\');
            try lines.appendSlice(x);
        }
    }
    if (lines.items.len > 0) try out.add("Path Added", lines.items);
}

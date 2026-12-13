//! scoop info 的 Binaries 与 Shortcuts 字段。
//! 对齐 libexec/scoop-info.ps1 里 bin / shortcut 两段。

const std = @import("std");
const InfoOut = @import("out.zig").InfoOut;
const Ctx = @import("ctx.zig").Ctx;

/// 写入 Binaries 与 Shortcuts。
pub fn add(ctx: Ctx, out: *InfoOut) !void {
    try addBinaries(ctx, out);
    try addShortcuts(ctx, out);
}

/// Binaries：数组形式 bin = ["exe", "别名"] 时输出 "别名.exe"。
fn addBinaries(ctx: Ctx, out: *InfoOut) !void {
    const allocator = ctx.allocator;
    // 注意：BinEntry 里的字符串指向 manifest 的 arena，不能单独 free
    const bins = try ctx.m.bins("64bit", allocator);
    defer allocator.free(bins);
    if (bins.len == 0) return;

    var names = std.array_list.Managed([]const u8).init(allocator);
    defer names.deinit();
    var owned_names = std.array_list.Managed([]u8).init(allocator);
    defer {
        for (owned_names.items) |n| allocator.free(n);
        owned_names.deinit();
    }

    for (bins) |b| {
        if (b.name) |n| {
            // 别名继承目标文件的扩展名
            const ext = std.fs.path.extension(b.target);
            const display = try std.fmt.allocPrint(allocator, "{s}{s}", .{ n, ext });
            try owned_names.append(display);
            try names.append(display);
        } else {
            try names.append(b.target);
        }
    }
    const joined = try std.mem.join(allocator, " | ", names.items);
    try out.addOwned("Binaries", joined);
}

/// Shortcuts：只输出快捷方式名，多个用 " | " 连接。
fn addShortcuts(ctx: Ctx, out: *InfoOut) !void {
    const allocator = ctx.allocator;
    // 注意：ShortcutEntry 里的字符串指向 manifest 的 arena，不能单独 free
    const scs = try ctx.m.shortcuts("64bit", allocator);
    defer allocator.free(scs);
    if (scs.len == 0) return;

    var names = std.array_list.Managed([]const u8).init(allocator);
    defer names.deinit();
    for (scs) |s| try names.append(s.name);
    const joined = try std.mem.join(allocator, " | ", names.items);
    try out.addOwned("Shortcuts", joined);
}

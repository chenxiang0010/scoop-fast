//! scoop info 的基础字段：Name / Description / Version / Source / Website / License / Dependencies。
//! 对齐 libexec/scoop-info.ps1 开头那一段。

const std = @import("std");
const fmt = @import("format.zig");
const InfoOut = @import("out.zig").InfoOut;
const Ctx = @import("ctx.zig").Ctx;

/// 按原生顺序写入基础字段。
pub fn add(ctx: Ctx, out: *InfoOut) !void {
    const allocator = ctx.allocator;

    // Name（deprecated 时加后缀）
    if (ctx.deprecated) {
        const name_display = try std.fmt.allocPrint(allocator, "{s} (DEPRECATED)", .{ctx.app});
        try out.addOwned("Name", name_display);
    } else {
        try out.add("Name", ctx.app);
    }

    // Description
    if (ctx.m.str("description")) |desc| try out.add("Description", desc);

    // Version：已装且版本不同时带提示
    if (ctx.installed_version) |sv| {
        if (std.mem.eql(u8, sv, ctx.manifest_version)) {
            try out.add("Version", sv);
        } else {
            const text = try std.fmt.allocPrint(allocator, "{s} (Update to {s} available)", .{ sv, ctx.manifest_version });
            try out.addOwned("Version", text);
        }
    } else {
        try out.add("Version", ctx.manifest_version);
    }

    // Source：install.json 的 bucket 优先，其次 url，最后命令行给的 bucket
    const source = blk: {
        if (ctx.installed) |a| {
            if (a.info.bucket) |b| break :blk b;
            if (a.info.url) |u| break :blk u;
        }
        if (ctx.parsed_bucket) |b| break :blk b;
        break :blk "";
    };
    try out.add("Source", source);

    // Website：去掉结尾斜杠
    if (ctx.m.str("homepage")) |homepage| {
        try out.add("Website", std.mem.trimEnd(u8, homepage, "/"));
    }

    // License：可能是字符串或数组
    if (ctx.m.field("license")) |lic| {
        const lic_text = try fmt.formatLicense(allocator, lic, ctx.verbose);
        try out.addOwned("License", lic_text);
    }

    // Dependencies：数组用 " | " 连接
    if (ctx.m.field("depends")) |deps_field| {
        if (deps_field == .array) {
            const joined = try std.mem.join(allocator, " | ", blk: {
                var list = std.array_list.Managed([]const u8).init(allocator);
                defer list.deinit();
                for (deps_field.array.items) |item| {
                    if (item == .string) try list.append(item.string);
                }
                break :blk try list.toOwnedSlice();
            });
            try out.addOwned("Dependencies", joined);
        }
    }
}

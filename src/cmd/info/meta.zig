//! scoop info 的时间与 Manifest 字段：Updated at / Updated by / Manifest / Installed。
//! 对齐 libexec/scoop-info.ps1 中 git log 与目录输出那一段。

const std = @import("std");
const utils = @import("../../utils.zig");
const buckets = @import("../../buckets.zig");
const install_info = @import("../../install_info.zig");
const git = @import("../../git.zig");
const time_fmt = @import("time.zig");
const InfoOut = @import("out.zig").InfoOut;
const Ctx = @import("ctx.zig").Ctx;

/// 写入 Updated at / Updated by / Manifest / Installed 四个字段。
pub fn add(ctx: Ctx, out: *InfoOut) !void {
    const allocator = ctx.allocator;

    // 计算 manifest_file，对齐 scoop-info.ps1 的两处赋值：
    //   已安装 → 先 manifest_path(app, install.bucket)，install.url 非空时改用 url
    //   未安装 → manifest_path(app, bucket)（没有 bucket 时用 url）
    const manifest_file: ?[]u8 = blk: {
        if (ctx.installed) |a| {
            if (a.info.url) |u| break :blk try allocator.dupe(u8, u);
            break :blk try buckets.manifestPath(allocator, ctx.io, ctx.p, ctx.app, a.info.bucket);
        }
        break :blk try buckets.manifestPath(allocator, ctx.io, ctx.p, ctx.app, ctx.parsed_bucket);
    };
    defer if (manifest_file) |mf| allocator.free(mf);

    // Updated at / Updated by：仅当 manifest_file 是真实存在的本地路径时才有
    // （URL 形式的 manifest 原生 Test-Path 为 false，不输出这两个字段）
    if (manifest_file) |manifest_path| {
        if (utils.pathExists(ctx.io, manifest_path)) {
            const dir = std.fs.path.dirname(manifest_path) orelse ".";
            var res = git.run(allocator, ctx.io, dir, &[_][]const u8{ "log", "-1", "-s", "--format=%aI#%an", manifest_path }) catch null;
            if (res) |*r| {
                defer r.deinit(allocator);
                const line = std.mem.trim(u8, r.stdout, " \r\n");
                if (r.ok() and line.len > 0) {
                    if (std.mem.indexOfScalar(u8, line, '#')) |hash| {
                        // 原生输出的是 Get-Date 后的 DateTime，这里对齐成本地时间格式
                        const local = try time_fmt.formatIsoToLocal(allocator, line[0..hash]);
                        try out.addOwned("Updated at", local);
                        try out.add("Updated by", line[hash + 1 ..]);
                    }
                }
            }
            // git 不可用（不是仓库/没装 git）时回退到文件 mtime
            if (!out.has("Updated at")) {
                if (utils.statPath(ctx.io, manifest_path)) |s| {
                    const formatted = try time_fmt.formatLocalTime(allocator, s.mtime.nanoseconds);
                    try out.addOwned("Updated at", formatted);
                }
            }
        }
    }

    // Manifest（仅 verbose）：原生直接输出 $manifest_file，URL 形式就是 URL
    if (ctx.verbose) {
        if (manifest_file) |mf| try out.add("Manifest", mf);
    }

    // Installed：已装版本列表（verbose 时是完整路径）
    if (ctx.installed != null) {
        const app_dir = try ctx.p.appDir(allocator, ctx.app, ctx.global);
        defer allocator.free(app_dir);
        const versions = try install_info.installedVersions(allocator, ctx.io, app_dir);
        defer {
            for (versions) |v| allocator.free(v);
            allocator.free(versions);
        }

        var ver_lines = std.array_list.Managed(u8).init(allocator);
        defer ver_lines.deinit();
        for (versions, 0..) |v, i| {
            if (i > 0) try ver_lines.append('\n');
            if (ctx.verbose) {
                const vdir = try ctx.p.versionDir(allocator, ctx.app, v, ctx.global);
                defer allocator.free(vdir);
                try ver_lines.appendSlice(vdir);
            } else {
                try ver_lines.appendSlice(v);
                if (ctx.global) try ver_lines.appendSlice(" *global*");
            }
        }
        if (ver_lines.items.len > 0) try out.add("Installed", ver_lines.items);
    }
}

//! scoop info 的 Zig 实现。
//!
//! 对齐 libexec/scoop-info.ps1 的全部字段与顺序：
//!   Name / Description / Version / Source / Website / License / Dependencies
//!   Updated at / Updated by / Manifest / Installed / Installed size
//!   Download size / Binaries / Shortcuts / Environment / Path Added
//!   Suggestions / Notes
//!
//! 设计决策：不折行。原生用 wraptext 按控制台宽度折行，
//! 复刻会带来长期差异；这里输出不折行的纯文本，长字段原样保留。
//!
//! 字段构建拆在 info_basic / info_meta / info_size / info_links / info_env / info_misc 里，
//! 本文件只负责解析参数、准备上下文、按顺序拼装。

const std = @import("std");
const utils = @import("../../utils.zig");
const env = @import("../../env.zig");
const paths_mod = @import("../../paths.zig");
const buckets = @import("../../buckets.zig");
const scan = @import("../../scan.zig");
const json = @import("../../out/json.zig");
const Manifest = @import("../../manifest.zig").Manifest;
const InfoOut = @import("out.zig").InfoOut;
const Ctx = @import("ctx.zig").Ctx;
const info_basic = @import("basic.zig");
const info_meta = @import("meta.zig");
const info_size = @import("size.zig");
const info_links = @import("links.zig");
const info_env = @import("env.zig");
const info_misc = @import("misc.zig");

/// 主入口。
pub fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const utils.Environ,
    rest: []const []const u8,
    out: *std.Io.Writer,
) !u8 {
    const debug = utils.DebugLogger.init(io, false);

    var verbose = false;
    var app_name: ?[]const u8 = null;
    for (rest) |a| {
        if (std.mem.eql(u8, a, "-v") or std.mem.eql(u8, a, "--verbose")) {
            verbose = true;
        } else if (app_name == null and !std.mem.startsWith(u8, a, "-")) {
            app_name = a;
        }
    }

    const query = app_name orelse {
        try json.writeFailure(out, "usage: scoop info <app>");
        return 1;
    };

    var root = try env.resolveRoot(allocator, io, environ, debug);
    defer root.deinit();
    var p = try paths_mod.Paths.init(allocator, root);
    defer p.deinit();

    // 解析 bucket/app@version
    const parsed = buckets.parseApp(query);
    const app = parsed.app;

    // 已安装状态（先查，因为 install.json 里的 bucket 是查 manifest 的关键线索）
    var index = try scan.buildInternal(allocator, io, p, root, debug, false);
    defer index.deinit();
    const installed_app = index.find(app);

    // bucket 优先级：命令行 > install.json 的 bucket > install.json 的 url
    const lookup_bucket = parsed.bucket orelse (if (installed_app) |a| a.info.bucket else null);
    const lookup_url = if (lookup_bucket == null)
        (if (installed_app) |a| a.info.url else null)
    else
        null;

    // 已安装或显式指定 bucket 时直接定位；否则在全 bucket 里搜（对齐 Find-AppBucket）
    var found_bucket: ?[]const u8 = lookup_bucket;
    var manifest = try buckets.loadManifest(allocator, io, p, app, lookup_bucket, lookup_url);
    var found_bucket_owned: ?[]u8 = null;
    defer if (found_bucket_owned) |b| allocator.free(b);
    if (manifest == null and lookup_bucket == null and lookup_url == null) {
        if (try buckets.findAppBucket(allocator, io, p, app)) |hit| {
            found_bucket_owned = hit.bucket;
            found_bucket = hit.bucket;
            manifest = hit.manifest;
        }
    }
    defer if (manifest) |*m| m.deinit();
    const m = &(manifest orelse {
        try json.writeFailure(out, "manifest not found");
        return 1;
    });

    const global = if (installed_app) |a| a.global else false;
    const manifest_version = m.str("version") orelse "";

    // 目录：verbose 时真实路径，否则 <root>
    const dir_current = if (verbose) try p.currentDir(allocator, app, global) else try allocator.dupe(u8, "<root>");
    defer allocator.free(dir_current);
    const dir_original = if (verbose) try p.versionDir(allocator, app, manifest_version, global) else try allocator.dupe(u8, "<root>");
    defer allocator.free(dir_original);
    const dir_persist = if (verbose) try p.persistDir(allocator, app) else try allocator.dupe(u8, "<root>");
    defer allocator.free(dir_persist);

    const ctx = Ctx{
        .allocator = allocator,
        .io = io,
        .p = p,
        .debug = debug,
        .app = app,
        .parsed_bucket = found_bucket,
        .m = m,
        .installed = installed_app,
        .manifest_version = manifest_version,
        .global = global,
        .installed_version = if (installed_app) |a| a.version else null,
        .deprecated = if (installed_app) |a| a.deprecated else false,
        .verbose = verbose,
        .dir_current = dir_current,
        .dir_original = dir_original,
        .dir_persist = dir_persist,
    };

    var io_out = InfoOut.init(allocator);
    defer io_out.deinit();

    // 字段顺序与原生完全一致
    try info_basic.add(ctx, &io_out);
    try info_meta.add(ctx, &io_out);
    try info_size.add(ctx, &io_out);
    try info_links.add(ctx, &io_out);
    try info_env.add(ctx, &io_out);
    try info_misc.add(ctx, &io_out);

    // 输出：ScoopInfo 信封（hook 侧不再套 ps1xml，直接按键渲染）
    var items = std.Io.Writer.Allocating.init(allocator);
    defer items.deinit();
    try io_out.render(&items.writer);

    try json.writeSuccess(out, null, &[_]json.PreambleLine{}, items.written());
    return 0;
}

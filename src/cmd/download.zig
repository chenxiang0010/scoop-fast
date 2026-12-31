//! scoop download 子命令，对齐 libexec/scoop-download.ps1。
const std = @import("std");
const utils = @import("../utils.zig");
const env = @import("../env.zig");
const paths_mod = @import("../paths.zig");
const arch_mod = @import("../arch.zig");
const getopt = @import("../getopt.zig");
const console = @import("../console.zig");
const manifest_lookup = @import("../manifest_lookup.zig");
const manifest_ext = @import("../manifest_ext.zig");
const download = @import("../download.zig");
const buckets = @import("../buckets.zig");

/// 生成找不到 manifest 时的错误文案。
fn manifestErr(allocator: std.mem.Allocator, app: []const u8, bucket: ?[]const u8, url: ?[]const u8) ![]u8 {
    if (bucket) |b| return std.fmt.allocPrint(allocator, "Couldn't find manifest for '{s}' from '{s}' bucket.", .{ app, b });
    if (url) |u| return std.fmt.allocPrint(allocator, "Couldn't find manifest for '{s}' at '{s}'.", .{ app, u });
    return std.fmt.allocPrint(allocator, "Couldn't find manifest for '{s}'.", .{app});
}

/// 主入口。
pub fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const utils.Environ,
    rest: []const []const u8,
    out: *std.Io.Writer,
) !u8 {
    var g = try getopt.parse(allocator, rest, .{ .short = "fsua:", .long = &.{ "force", "skip-hash-check", "no-update-scoop", "arch=" } });
    defer g.deinit(allocator);
    if (g.err) |e| {
        try console.err(out, "scoop download: {s}", .{e});
        return 1;
    }
    const check_hash = !(g.has("s") or g.has("skip-hash-check"));
    const use_cache = !(g.has("f") or g.has("force"));
    const debug = utils.DebugLogger.init(io, false);
    var root = try env.resolveRoot(allocator, io, environ, debug);
    defer root.deinit();
    var p = try paths_mod.Paths.init(allocator, root);
    defer p.deinit();
    var arch: arch_mod.Arch = arch_mod.defaultArchitecture(allocator, root, environ);
    const arch_in = g.get("a") orelse g.get("arch");
    if (arch_in) |a| {
        arch = arch_mod.formatArchitecture(a) orelse {
            try console.abort(out, "ERROR: Invalid architecture string: '{s}'", .{a});
            return 1;
        };
    }
    // 去重
    var apps = std.array_list.Managed([]const u8).init(allocator);
    defer apps.deinit();
    for (g.rem) |a| {
        var seen = false;
        for (apps.items) |b| {
            if (std.mem.eql(u8, a, b)) seen = true;
        }
        if (!seen) try apps.append(a);
    }
    if (apps.items.len == 0) {
        try console.err(out, "<app> missing", .{});
        try out.writeAll("Usage: scoop download <app> [options]\r\n");
        return 1;
    }
    if (!use_cache) try console.warn(out, "Cache is being ignored.", .{});

    const cache_dir = try manifest_ext.cacheDir(allocator, root, environ);
    defer allocator.free(cache_dir);
    var failed = false;
    for (apps.items) |curr_app| {
        const parsed = buckets.parseApp(curr_app);
        const app = parsed.app;
        var res = try manifest_lookup.resolve(allocator, io, environ, p, curr_app);
        defer res.deinit();
        if (res.warnings.items.len > 0) {
            for (res.warnings.items) |w| try console.warn(out, "{s}", .{w});
        }
        const m_opt = res.manifest;
        // 第一行信息用 parse_app 得到的版本号
        var msg = std.Io.Writer.Allocating.init(allocator);
        defer msg.deinit();
        try msg.writer.print("Downloading '{s}'", .{app});
        if (parsed.version) |v| try msg.writer.print(" ({s})", .{v});
        try msg.writer.print(" [{s}]", .{arch.name()});
        if (res.bucket) |b| try msg.writer.print(" from {s} bucket", .{b});
        try console.info(out, "{s}", .{msg.written()});
        if (m_opt == null) {
            const err_msg = try manifestErr(allocator, app, res.bucket, res.url);
            defer allocator.free(err_msg);
            try console.err(out, "{s}", .{err_msg});
            failed = true;
            continue;
        }
        const m = m_opt.?;
        const ver_str = m.str("version");
        if (ver_str == null) {
            try console.err(out, "Manifest doesn't specify a version.", .{});
            failed = true;
            continue;
        }
        var version: []u8 = try allocator.dupe(u8, ver_str.?);
        defer allocator.free(version);
        if (!manifest_ext.testVersionChars(version)) {
            try console.err(out, "Manifest version '{s}' is invalid.", .{version});
            failed = true;
            continue;
        }
        var curr_check = check_hash;
        if (std.mem.eql(u8, version, "nightly")) {
            allocator.free(version);
            version = try manifest_ext.nightlyVersion(allocator, out, false);
            curr_check = false;
        }
        const arch_str = (try manifest_ext.supportedArchitecture(allocator, m, arch.name())) orelse {
            try console.err(out, "'{s}' doesn't support current architecture!", .{app});
            failed = true;
            continue;
        };
        const urls = try manifest_ext.archList(allocator, m, "url", arch_str);
        defer manifest_ext.freeStrings(allocator, urls);
        const cookie_val = m.field("cookie");
        const cookie: ?[]const u8 = if (cookie_val) |cv| (if (cv == .string) cv.string else null) else null;
        var dl_failure = false;
        for (urls) |url| {
            download.cachedDownload(allocator, io, out, cache_dir, app, version, url, null, cookie, use_cache) catch {
                try console.err(out, "URL {s} is not valid", .{url});
                dl_failure = true;
                continue;
            };
            if (curr_check) {
                const h = try download.hashForUrl(allocator, m, url, arch_str);
                defer if (h) |hh| allocator.free(hh);
                const cached = try download.cachePath(allocator, io, cache_dir, app, version, url);
                defer allocator.free(cached);
                var app_label = std.Io.Writer.Allocating.init(allocator);
                defer app_label.deinit();
                try app_label.writer.print("{s}", .{app});
                if (res.bucket) |b| try app_label.writer.print(" ({s})", .{b});
                const ok = try download.checkHash(allocator, io, out, cached, h, app_label.written(), url);
                if (!ok) {
                    std.Io.Dir.deleteFileAbsolute(io, cached) catch {};
                    dl_failure = true;
                    continue;
                }
            } else {
                try console.info(out, "Skipping hash verification.", .{});
            }
        }
        if (!dl_failure) {
            try console.success(out, "'{s}' ({s}) was downloaded successfully!", .{ app, version });
        } else {
            failed = true;
        }
    }
    return if (failed) 1 else 0;
}

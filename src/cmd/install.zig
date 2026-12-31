//! scoop install，对齐 libexec/scoop-install.ps1。
const std = @import("std");
const utils = @import("../utils.zig");
const env = @import("../env.zig");
const paths_mod = @import("../paths.zig");
const arch_mod = @import("../arch.zig");
const getopt = @import("../getopt.zig");
const console = @import("../console.zig");
const buckets = @import("../buckets.zig");
const engine = @import("../install_engine.zig");
const fsops = @import("../fsops.zig");
const install_info = @import("../install_info.zig");
const win32 = @import("../win32.zig");
const resolver_mod = @import("depends/resolver.zig");
const console2 = console;

/// 判断 app 是否已安装（存在 current 或版本目录）。
pub fn isInstalled(allocator: std.mem.Allocator, io: std.Io, p: paths_mod.Paths, app: []const u8, global: bool) bool {
    const app_dir = p.appDir(allocator, app, global) catch return false;
    defer allocator.free(app_dir);
    if (!utils.pathExists(io, app_dir)) return false;
    const cur = std.fs.path.join(allocator, &[_][]const u8{ app_dir, "current" }) catch return false;
    defer allocator.free(cur);
    return utils.pathExists(io, cur);
}

/// 取已安装的当前版本。
pub fn currentVersion(allocator: std.mem.Allocator, io: std.Io, p: paths_mod.Paths, app: []const u8, global: bool) ?[]const u8 {
    const app_dir = p.appDir(allocator, app, global) catch return null;
    defer allocator.free(app_dir);
    const no_junction = false;
    const v = install_info.selectCurrentVersion(allocator, io, app_dir, no_junction) catch return null;
    return v;
}

/// 主入口。
pub fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const utils.Environ,
    rest: []const []const u8,
    out: *std.Io.Writer,
) !u8 {
    var g = try getopt.parse(allocator, rest, .{ .short = "giksua:", .long = &.{ "global", "independent", "no-cache", "skip-hash-check", "no-update-scoop", "arch=" } });
    defer g.deinit(allocator);
    if (g.err) |e| {
        try console.err(out, "scoop install: {s}", .{e});
        return 1;
    }
    const global = g.has("g") or g.has("global");
    const check_hash = !(g.has("s") or g.has("skip-hash-check"));
    const use_cache = !(g.has("k") or g.has("no-cache"));
    const debug = utils.DebugLogger.init(io, false);
    var root = try env.resolveRoot(allocator, io, environ, debug);
    defer root.deinit();
    var p = try paths_mod.Paths.init(allocator, root);
    defer p.deinit();
    var arch: arch_mod.Arch = arch_mod.defaultArchitecture(allocator, root, environ);
    if (g.get("a") orelse g.get("arch")) |a| {
        arch = arch_mod.formatArchitecture(a) orelse {
            try console.abort(out, "ERROR: Invalid architecture string: '{s}'", .{a});
            return 1;
        };
    }
    if (g.rem.len == 0) {
        try console.err(out, "<app> missing", .{});
        try out.writeAll("Usage: scoop install <app> [options]\r\n");
        return 1;
    }
    if (global and !win32.isAdmin()) {
        try console.abort(out, "ERROR: you need admin rights to install global apps", .{});
        return 1;
    }
    // 单 app 且未指定版本时，已安装则提示退出
    if (g.rem.len == 1) {
        const parsed = buckets.parseApp(g.rem[0]);
        if (parsed.version == null) {
            if (currentVersion(allocator, io, p, parsed.app, global)) |v| {
                defer allocator.free(v);
                if (global) {
                    try console.warn(out, "'{s}' ({s}) is already installed.\nUse 'scoop update {s} --global' to install a new version.", .{ parsed.app, v, parsed.app });
                } else {
                    try console.warn(out, "'{s}' ({s}) is already installed.\nUse 'scoop update {s}' to install a new version.", .{ parsed.app, v, parsed.app });
                }
                return 0;
            }
        }
    }
    const independent = g.has("i") or g.has("independent");
    var explicit = std.array_list.Managed([]u8).init(allocator);
    defer {
        for (explicit.items) |e| allocator.free(e);
        explicit.deinit();
    }
    var ordered = std.array_list.Managed([]u8).init(allocator);
    defer {
        for (ordered.items) |e| allocator.free(e);
        ordered.deinit();
    }
    for (g.rem) |app_spec| {
        try explicit.append(try allocator.dupe(u8, app_spec));
    }
    if (!independent) {
        var resolver = resolver_mod.Resolver{
            .allocator = allocator,
            .io = io,
            .p = p,
            .arch = arch.name(),
            .root = root,
            .resolved = std.array_list.Managed([]const u8).init(allocator),
            .unresolved = std.array_list.Managed([]const u8).init(allocator),
            .owned = std.array_list.Managed([]u8).init(allocator),
            .debug = debug,
        };
        defer resolver.deinit();
        for (g.rem) |app_spec| {
            const ok = resolver.resolve(app_spec) catch false;
            if (!ok) {
                // 解析失败时退回原始条目，让安装阶段报准确的找不到 manifest
                var present = false;
                for (ordered.items) |o| if (std.mem.eql(u8, o, app_spec)) {
                    present = true;
                };
                if (!present) try ordered.append(try allocator.dupe(u8, app_spec));
                continue;
            }
            for (resolver.resolved.items) |r| {
                var present = false;
                for (ordered.items) |o| if (std.mem.eql(u8, o, r)) {
                    present = true;
                };
                if (!present) try ordered.append(try allocator.dupe(u8, r));
            }
        }
    } else {
        for (g.rem) |app_spec| try ordered.append(try allocator.dupe(u8, app_spec));
    }
    var all_ok = true;
    for (ordered.items) |app_spec| {
        const parsed = buckets.parseApp(app_spec);
        if (parsed.version != null) {
            try console.warn(out, "Could not find manifest for '{s}'", .{app_spec});
            all_ok = false;
            continue;
        }
        const is_explicit = blk: {
            for (explicit.items) |e| if (std.mem.eql(u8, e, app_spec)) break :blk true;
            break :blk false;
        };
        if (isInstalled(allocator, io, p, parsed.app, global)) {
            if (is_explicit) {
                if (currentVersion(allocator, io, p, parsed.app, global)) |v| {
                    defer allocator.free(v);
                    try console.warn(out, "'{s}' ({s}) is already installed. Skipping.", .{ parsed.app, v });
                }
            }
            continue;
        }
        const ok = engine.installApp(allocator, io, environ, root, p, app_spec, arch.name(), global, use_cache, check_hash, out) catch |err| {
            if (err == error.Abort) {
                all_ok = false;
                continue;
            }
            return err;
        };
        if (!ok) all_ok = false;
    }
    return if (all_ok) 0 else 1;
}

//! 生成 @version 用户 manifest，对齐 lib/manifest.ps1 的 generate_user_manifest 与 git 历史查找。
const std = @import("std");
const utils = @import("utils.zig");
const env = @import("env.zig");
const paths_mod = @import("paths.zig");
const buckets = @import("buckets.zig");
const manifest_lookup = @import("manifest_lookup.zig");
const manifest_mod = @import("manifest.zig");
const config_store = @import("config_store.zig");
const console = @import("console.zig");

/// 跑 git 命令，成功返回 stdout（调用方释放），失败返回 null。
fn runGit(allocator: std.mem.Allocator, io: std.Io, repo: []const u8, args: []const []const u8) !?[]u8 {
    var argv = std.array_list.Managed([]const u8).init(allocator);
    defer argv.deinit();
    try argv.appendSlice(&[_][]const u8{ "git", "-C", repo });
    try argv.appendSlice(args);
    const res = std.process.run(allocator, io, .{
        .argv = argv.items,
        .cwd = .{ .path = "." },
        .stdout_limit = .limited(8 << 20),
        .stderr_limit = .limited(1 << 20),
        .create_no_window = true,
    }) catch return null;
    defer allocator.free(res.stderr);
    if (res.term != .exited or res.term.exited != 0) {
        allocator.free(res.stdout);
        return null;
    }
    return res.stdout;
}

/// 取 JSON 文本里的 version 字段。
fn jsonVersion(allocator: std.mem.Allocator, text: []const u8) ?[]const u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, text, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const v = parsed.value.object.get("version") orelse return null;
    if (v != .string) return null;
    return v.string;
}

/// 按 PowerShell [regex]::Escape 的字符集转义。
fn regexEscape(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    var out = std.array_list.Managed(u8).init(allocator);
    for (s) |c| {
        switch (c) {
            '\\', '*', '+', '?', '|', '{', '[', '(', ')', '^', '$', '.', '#', ' ', '\t' => try out.append('\\'),
            else => {},
        }
        try out.append(c);
    }
    return out.toOwnedSlice();
}

/// 把 manifest 文本写入用户 manifest 缓存目录并返回路径。
fn writeUserManifest(allocator: std.mem.Allocator, io: std.Io, p: paths_mod.Paths, app: []const u8, text: []const u8) ![]u8 {
    const fname = try std.fmt.allocPrint(allocator, "{s}.json", .{app});
    defer allocator.free(fname);
    const path = try std.fs.path.join(allocator, &[_][]const u8{ p.root.home, "workspace", fname });
    errdefer allocator.free(path);
    config_store.writeFileAbsolute(io, path, text) catch {};
    return path;
}

/// 在 bucket 的 git 历史里找指定版本的 manifest 文本。
fn findInGit(
    allocator: std.mem.Allocator,
    io: std.Io,
    p: paths_mod.Paths,
    app: []const u8,
    bucket: []const u8,
    version: []const u8,
    out: *std.Io.Writer,
) !?[]u8 {
    const outer = try std.fs.path.join(allocator, &[_][]const u8{ p.buckets, bucket });
    defer allocator.free(outer);
    const git_dir = try std.fs.path.join(allocator, &[_][]const u8{ outer, ".git" });
    defer allocator.free(git_dir);
    if (!utils.pathExists(io, git_dir)) {
        try console.warn(out, "Bucket '{s}' is not a git repository. Cannot search historical versions.", .{bucket});
        return null;
    }
    const inner = try buckets.bucketDir(allocator, io, p, bucket);
    defer allocator.free(inner);
    if (!utils.pathExists(io, inner)) {
        try console.warn(out, "Could not find inner bucket directory for '{s}' at '{s}'.", .{ bucket, inner });
        return null;
    }

    // 计算相对 outer 的 manifest 路径（git pathspec 用正斜杠）
    var rel: []u8 = undefined;
    if (try buckets.manifestPath(allocator, io, p, app, bucket)) |actual| {
        defer allocator.free(actual);
        var slice = actual;
        if (actual.len > outer.len) slice = actual[outer.len..];
        while (slice.len > 0 and (slice[0] == '\\' or slice[0] == '/')) slice = slice[1..];
        rel = try allocator.dupe(u8, slice);
        for (rel) |*c| {
            if (c.* == '\\') c.* = '/';
        }
    } else {
        const has_bucket_sub = !std.mem.eql(u8, inner, outer);
        rel = if (has_bucket_sub)
            try std.fmt.allocPrint(allocator, "bucket/{s}.json", .{app})
        else
            try std.fmt.allocPrint(allocator, "{s}.json", .{app});
    }
    defer allocator.free(rel);

    // HEAD 快速路径
    const head_spec = try std.fmt.allocPrint(allocator, "HEAD:{s}", .{rel});
    defer allocator.free(head_spec);
    if (try runGit(allocator, io, outer, &[_][]const u8{ "show", head_spec })) |head_text| {
        defer allocator.free(head_text);
        if (jsonVersion(allocator, head_text)) |v| {
            if (std.ascii.eqlIgnoreCase(v, version)) return try allocator.dupe(u8, head_text);
        }
    }

    // pickaxe -G
    const esc = try regexEscape(allocator, version);
    defer allocator.free(esc);
    const pattern = try std.fmt.allocPrint(allocator, "version.: .{s}", .{esc});
    defer allocator.free(pattern);
    var commit_owned: ?[]u8 = null;
    defer if (commit_owned) |c| allocator.free(c);
    if (try runGit(allocator, io, outer, &[_][]const u8{ "log", "--follow", "-n", "1", "--format=%H", "-G", pattern, "--", rel })) |log_out| {
        defer allocator.free(log_out);
        const trimmed = std.mem.trim(u8, log_out, " \r\n");
        if (trimmed.len > 0) {
            const end = std.mem.indexOfAny(u8, trimmed, "\r\n") orelse trimmed.len;
            commit_owned = try allocator.dupe(u8, trimmed[0..end]);
        }
    }
    if (commit_owned == null) {
        const lit = try std.fmt.allocPrint(allocator, "version: {s}", .{version});
        defer allocator.free(lit);
        if (try runGit(allocator, io, outer, &[_][]const u8{ "log", "--follow", "-n", "1", "--format=%H", "-S", lit, "--", rel })) |log_out| {
            defer allocator.free(log_out);
            const trimmed = std.mem.trim(u8, log_out, " \r\n");
            if (trimmed.len > 0) {
                const end = std.mem.indexOfAny(u8, trimmed, "\r\n") orelse trimmed.len;
                commit_owned = try allocator.dupe(u8, trimmed[0..end]);
            }
        }
    }
    if (commit_owned) |h| {
        const caret = try std.fmt.allocPrint(allocator, "{s}^", .{h});
        defer allocator.free(caret);
        const specs = [_][]const u8{ caret, h };
        for (specs) |base| {
            const spec = try std.fmt.allocPrint(allocator, "{s}:{s}", .{ base, rel });
            defer allocator.free(spec);
            if (try runGit(allocator, io, outer, &[_][]const u8{ "show", spec })) |content| {
                defer allocator.free(content);
                if (jsonVersion(allocator, content)) |v| {
                    if (std.ascii.eqlIgnoreCase(v, version)) return try allocator.dupe(u8, content);
                }
            }
        }
    }
    return null;
}

/// generate_user_manifest：返回可用于安装的 manifest 路径；失败返回 null。
/// 遇到无 autoupdate 时打印 abort 信息并返回 error.Abort。
pub fn generate(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const utils.Environ,
    root: env.Root,
    p: paths_mod.Paths,
    app: []const u8,
    bucket_in: ?[]const u8,
    version: []const u8,
    out: *std.Io.Writer,
) !?[]u8 {
    var spec_buf = std.Io.Writer.Allocating.init(allocator);
    defer spec_buf.deinit();
    if (bucket_in) |b| {
        try spec_buf.writer.print("{s}/{s}", .{ b, app });
    } else {
        try spec_buf.writer.writeAll(app);
    }
    var res = try manifest_lookup.resolve(allocator, io, environ, p, spec_buf.written());
    defer res.deinit();
    for (res.warnings.items) |w| try console.warn(out, "{s}", .{w});
    const bucket_name: ?[]const u8 = res.bucket orelse bucket_in;

    // 当前 manifest 就是目标版本：直接返回 bucket 文件路径
    if (res.manifest) |m| {
        if (m.str("version")) |v| {
            if (std.ascii.eqlIgnoreCase(v, version)) {
                if (res.bucket) |b| {
                    if (try buckets.manifestPath(allocator, io, p, app, b)) |path| return path;
                }
                if (res.url) |u| return try allocator.dupe(u8, u);
                if (bucket_in) |b| {
                    if (try buckets.manifestPath(allocator, io, p, app, b)) |path| return path;
                }
            }
        }
    }

    try console.info(out, "Resolving historical manifest for '{s}' ({s})", .{ app, version });

    if (env.configGetBoolDefault(allocator, root, "use_git_history", true)) {
        if (bucket_name) |b| {
            if (try findInGit(allocator, io, p, app, b, version, out)) |text| {
                defer allocator.free(text);
                return try writeUserManifest(allocator, io, p, app, text);
            }
        }
    }

    // 没找到历史 manifest，尝试 autoupdate
    const has_autoupdate = blk: {
        const m = res.manifest orelse break :blk false;
        const au = m.field("autoupdate") orelse break :blk false;
        break :blk au == .object;
    };
    if (!has_autoupdate) {
        const msg = try std.fmt.allocPrint(allocator, "Could not find manifest for '{s}@{s}' and no autoupdate is available", .{ app, version });
        defer allocator.free(msg);
        try console.abort(out, "{s}", .{msg});
        return error.Abort;
    }
    try console.warn(out, "No historical manifest found for '{s}@{s}'; attempting autoupdate", .{ app, version });
    // 简化：当前未实现完整 autoupdate 引擎
    try console.warn(out, "Autoupdate failed for '{s}@{s}'", .{ app, version });
    return null;
}

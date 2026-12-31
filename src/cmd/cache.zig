//! scoop cache 的 Zig 实现。
//!
//! 对齐 libexec/scoop-cache.ps1：
//!   cache show [app...]   列出缓存文件并输出 Total 行
//!   cache rm <app...>     删除匹配的缓存文件（* / -a / --all 表示全部）
//!   cache [app...]        等价于 show
const std = @import("std");
const utils = @import("../utils.zig");
const env = @import("../env.zig");
const paths_mod = @import("../paths.zig");
const json = @import("../out/json.zig");
const size_mod = @import("../size.zig");
const regex = @import("../regex.zig");

/// 缓存目录里的一个文件。
const Entry = struct {
    name: []u8,
    length: u64,
};

/// 取缓存目录，对齐 lib/core.ps1 的 $cachedir 推导。
fn resolveCacheDir(allocator: std.mem.Allocator, environ: *const utils.Environ, root: env.Root, p: paths_mod.Paths) ![]const u8 {
    if (utils.getEnv(environ, "SCOOP_CACHE")) |e| {
        if (e.len > 0) return allocator.dupe(u8, e);
    }
    if (env.configGetString(allocator, root, "cache_path")) |cp| return cp;
    return allocator.dupe(u8, p.cache);
}

/// 文件名排序比较，忽略大小写（对齐 PowerShell/资源管理器按名称排序）。
fn nameLess(_: void, a: Entry, b: Entry) bool {
    const min = @min(a.name.len, b.name.len);
    var i: usize = 0;
    while (i < min) : (i += 1) {
        const ca = std.ascii.toLower(a.name[i]);
        const cb = std.ascii.toLower(b.name[i]);
        if (ca != cb) return ca < cb;
    }
    return a.name.len < b.name.len;
}

/// 列出缓存目录里的文件并排序。对齐 Get-ChildItem $cachedir。
fn listEntries(allocator: std.mem.Allocator, io: std.Io, dir_path: []const u8) ![]Entry {
    var items = std.array_list.Managed(Entry).init(allocator);
    var dir = std.Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true }) catch return items.toOwnedSlice();
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .file) continue;
        const full = try std.fs.path.join(allocator, &[_][]const u8{ dir_path, entry.name });
        defer allocator.free(full);
        const st = utils.statPath(io, full);
        const len: u64 = if (st) |s| @intCast(@max(s.size, 0)) else 0;
        try items.append(.{ .name = try allocator.dupe(u8, entry.name), .length = len });
    }
    std.mem.sort(Entry, items.items, {}, nameLess);
    return items.toOwnedSlice();
}

/// 释放条目列表。
fn freeEntries(allocator: std.mem.Allocator, entries: []Entry) void {
    for (entries) |e| allocator.free(e.name);
    allocator.free(entries);
}

/// 按 app 参数拼出匹配文件名正则。返回 null 表示「全部」。
/// 对齐 cacheshow / cacheremove 里的 "^$app#" 构造。
fn buildPattern(allocator: std.mem.Allocator, args: []const []const u8, wildcard_words: bool, all_ok: bool) !?[]u8 {
    var has_star = false;
    if (all_ok) {
        for (args) |a| {
            if (std.mem.eql(u8, a, "*")) has_star = true;
            if (wildcard_words and (std.ascii.eqlIgnoreCase(a, "-a") or std.ascii.eqlIgnoreCase(a, "--all"))) has_star = true;
        }
    }
    if (args.len == 0 or has_star) return null;
    var buf = std.ArrayList(u8).empty;
    try buf.append(allocator, '^');
    try buf.append(allocator, '(');
    for (args, 0..) |a, i| {
        if (i > 0) try buf.append(allocator, '|');
        try buf.appendSlice(allocator, a);
    }
    try buf.append(allocator, ')');
    try buf.append(allocator, '#');
    return try buf.toOwnedSlice(allocator);
}

/// 判断条目是否命中正则；pattern 为 null 时全部命中。
fn matchEntry(allocator: std.mem.Allocator, pattern: ?[]const u8, name: []const u8, require_hash: bool) bool {
    if (pattern) |pat_text| {
        var pat = regex.compile(allocator, pat_text) catch return false;
        defer pat.deinit();
        return pat.match(name);
    }
    if (require_hash) return std.mem.indexOfScalar(u8, name, '#') != null;
    return true;
}

/// 取缓存文件名的前两段：对齐 cacheinfo 的 "$file.Name -split '#'"。
fn splitName(name: []const u8) struct { app: []const u8, version: []const u8 } {
    var it = std.mem.splitScalar(u8, name, '#');
    const app = it.next() orelse name;
    const version = it.next() orelse "";
    return .{ .app = app, .version = version };
}

/// cache show 实现。
fn cacheshow(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir_path: []const u8,
    args: []const []const u8,
    out: *std.Io.Writer,
) !u8 {
    const entries = try listEntries(allocator, io, dir_path);
    defer freeEntries(allocator, entries);
    const pattern = try buildPattern(allocator, args, false, true);
    defer if (pattern) |p| allocator.free(p);
    if (pattern) |pat_text| {
        _ = regex.compile(allocator, pat_text) catch {
            try json.writeFailure(out, "invalid regex");
            return 0;
        };
    }
    var total: u64 = 0;
    var count: usize = 0;
    var buf = std.Io.Writer.Allocating.init(allocator);
    defer buf.deinit();
    const w = &buf.writer;
    try w.writeByte('[');
    for (entries) |e| {
        if (!matchEntry(allocator, pattern, e.name, true)) continue;
        const parts = splitName(e.name);
        if (count > 0) try w.writeByte(',');
        try w.writeAll("{\"Name\":");
        try json.writeJsonString(w, parts.app);
        try w.writeAll(",\"Version\":");
        try json.writeJsonString(w, parts.version);
        try w.print(",\"Length\":{d}}}", .{e.length});
        total += e.length;
        count += 1;
    }
    try w.writeByte(']');
    const total_text = try size_mod.format(allocator, total);
    defer allocator.free(total_text);
    const plural = if (count == 1) "file" else "files";
    const line = try std.fmt.allocPrint(allocator, "Total: {d} {s}, {s}", .{ count, plural, total_text });
    defer allocator.free(line);
    try json.writeSuccess(out, null, &[_]json.PreambleLine{.{ .text = line, .color = .yellow }}, buf.written());
    return 0;
}

/// cache rm 实现。
fn cacheremove(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir_path: []const u8,
    args: []const []const u8,
    out: *std.Io.Writer,
) !u8 {
    if (args.len == 0) {
        try json.writeFailure(out, "<app(s)> missing");
        return 1;
    }
    const entries = try listEntries(allocator, io, dir_path);
    defer freeEntries(allocator, entries);
    const pattern = try buildPattern(allocator, args, true, true);
    defer if (pattern) |p| allocator.free(p);
    if (pattern) |pat_text| {
        _ = regex.compile(allocator, pat_text) catch {
            try json.writeFailure(out, "invalid regex");
            return 0;
        };
    }
    var lines = std.array_list.Managed(json.PreambleLine).init(allocator);
    defer lines.deinit();
    var total: u64 = 0;
    var count: usize = 0;
    for (entries) |e| {
        if (!matchEntry(allocator, pattern, e.name, false)) continue;
        const rm_line = try std.fmt.allocPrint(allocator, "Removing {s}...", .{e.name});
        try lines.append(.{ .text = rm_line, .color = .none });
        const full = try std.fs.path.join(allocator, &[_][]const u8{ dir_path, e.name });
        defer allocator.free(full);
        std.Io.Dir.deleteFileAbsolute(io, full) catch {};
        const parts = splitName(e.name);
        const txt = try std.fmt.allocPrint(allocator, "{s}.txt", .{parts.app});
        defer allocator.free(txt);
        const txt_path = try std.fs.path.join(allocator, &[_][]const u8{ dir_path, txt });
        defer allocator.free(txt_path);
        if (utils.pathExists(io, txt_path)) {
            std.Io.Dir.deleteFileAbsolute(io, txt_path) catch {};
        }
        total += e.length;
        count += 1;
    }
    const total_text = try size_mod.format(allocator, total);
    defer allocator.free(total_text);
    const plural = if (count == 1) "file" else "files";
    const deleted_line = try std.fmt.allocPrint(allocator, "Deleted: {d} {s}, {s}", .{ count, plural, total_text });
    try lines.append(.{ .text = deleted_line, .color = .yellow });
    try json.writeSuccess(out, null, lines.items, "[]");
    return 0;
}

/// 主入口。
pub fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const utils.Environ,
    rest: []const []const u8,
    out: *std.Io.Writer,
) !u8 {
    const debug = utils.DebugLogger.init(io, false);
    var root = try env.resolveRoot(allocator, io, environ, debug);
    defer root.deinit();
    var p = try paths_mod.Paths.init(allocator, root);
    defer p.deinit();
    const cache_dir = try resolveCacheDir(allocator, environ, root, p);
    defer allocator.free(cache_dir);
    if (rest.len > 0 and std.ascii.eqlIgnoreCase(rest[0], "rm")) {
        return cacheremove(allocator, io, cache_dir, rest[1..], out);
    }
    if (rest.len > 0 and std.ascii.eqlIgnoreCase(rest[0], "show")) {
        return cacheshow(allocator, io, cache_dir, rest[1..], out);
    }
    return cacheshow(allocator, io, cache_dir, rest, out);
}

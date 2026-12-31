//! 持久化数据目录，对齐 lib/install.ps1 的 persist_def / persist_data / unlink_persist_data。
const std = @import("std");
const utils = @import("utils.zig");
const win32 = @import("win32.zig");
const manifest = @import("manifest.zig");
const fsops = @import("fsops.zig");

/// 单个 persist 条目：source 与 target（target 缺省等于 source）。
fn persistDef(entry: std.json.Value) struct { source: []const u8, target: []const u8 } {
    if (entry == .array and entry.array.items.len >= 1) {
        const src = if (entry.array.items[0] == .string) entry.array.items[0].string else "";
        var tgt = if (entry.array.items.len >= 2 and entry.array.items[1] == .string) entry.array.items[1].string else "";
        if (tgt.len == 0) tgt = src;
        return .{ .source = src, .target = tgt };
    }
    if (entry == .string) {
        if (entry.string.len == 0) return .{ .source = "", .target = "" };
        return .{ .source = entry.string, .target = entry.string };
    }
    return .{ .source = "", .target = "" };
}

/// 遍历 manifest.persist 的每个条目（统一成数组访问）。
fn persistItems(m: manifest.Manifest) []const std.json.Value {
    const v = m.field("persist") orelse return &[_]std.json.Value{};
    if (v == .string) {
        // 单字符串：返回长度 1 的临时切片不方便，调用方直接处理；这里仅返回空让调用方判断
        return &[_]std.json.Value{};
    }
    if (v == .array) return v.array.items;
    return &[_]std.json.Value{};
}

/// persist_data：建立持久化目录/文件链接。
pub fn persistData(
    allocator: std.mem.Allocator,
    io: std.Io,
    m: manifest.Manifest,
    dir: []const u8,
    persist_dir: []const u8,
    out: *std.Io.Writer,
) !void {
    const pv = m.field("persist") orelse return;
    if (pv == .string and pv.string.len == 0) return;
    fsops.ensureDir(io, persist_dir);
    var single: [1]std.json.Value = .{pv};
    const items: []const std.json.Value = if (pv == .array) pv.array.items else &single;
    for (items) |entry| {
        const def = persistDef(entry);
        if (def.source.len == 0) continue;
        try out.print("Persisting {s}\r\n", .{def.source});
        const src_rel = std.mem.trimEnd(u8, std.mem.trimEnd(u8, def.source, "/"), "\\");
        const source = try std.fs.path.join(allocator, &[_][]const u8{ dir, src_rel });
        defer allocator.free(source);
        const target = try std.fs.path.join(allocator, &[_][]const u8{ persist_dir, def.target });
        defer allocator.free(target);
        if (utils.pathExists(io, target)) {
            if (utils.pathExists(io, source)) {
                const orig = try std.fmt.allocPrint(allocator, "{s}.original", .{source});
                defer allocator.free(orig);
                try fsops.moveItem(allocator, io, source, orig);
            }
        } else if (utils.pathExists(io, source)) {
            if (std.fs.path.dirname(target)) |tp| fsops.ensureDir(io, tp);
            try fsops.moveItem(allocator, io, source, target);
        } else {
            fsops.ensureDir(io, target);
        }
        if (win32.isDirectory(target)) {
            if (utils.pathExists(io, source)) {
                if (win32.isReparsePoint(source)) fsops.removeJunction(io, source) else fsops.removePath(io, source);
            }
            if (std.fs.path.dirname(source)) |sp| fsops.ensureDir(io, sp);
            _ = fsops.createJunction(allocator, io, source, target);
            win32.setReadonly(source, true);
        } else {
            if (utils.pathExists(io, source)) {
                if (win32.isHardLink(source)) std.Io.Dir.deleteFileAbsolute(io, source) catch {};
            }
            if (std.fs.path.dirname(source)) |sp| fsops.ensureDir(io, sp);
            _ = win32.createHardLink(source, target);
        }
    }
}

/// unlink_persist_data：移除 persist 链接（junction/hardlink），保留真实数据。
pub fn unlinkPersistData(io: std.Io, m: manifest.Manifest, dir: []const u8) void {
    const pv = m.field("persist") orelse return;
    if (pv == .string and pv.string.len == 0) return;
    var single: [1]std.json.Value = .{pv};
    const items: []const std.json.Value = if (pv == .array) pv.array.items else &single;
    for (items) |entry| {
        const def = persistDef(entry);
        if (def.source.len == 0) continue;
        const source = std.fs.path.join(std.heap.page_allocator, &[_][]const u8{ dir, def.source }) catch continue;
        defer std.heap.page_allocator.free(source);
        if (!utils.pathExists(io, source)) continue;
        if (win32.isReparsePoint(source) and win32.isDirectory(source)) {
            win32.setReadonly(source, false);
            fsops.removeJunction(io, source);
        } else if (win32.isHardLink(source)) {
            std.Io.Dir.deleteFileAbsolute(io, source) catch {};
        }
    }
}

/// persist_permission：全局安装且是管理员时给 persist 目录授权 BuiltinUsers 写权限。
pub fn persistPermission(allocator: std.mem.Allocator, io: std.Io, root: @import("env.zig").Root, m: manifest.Manifest, global: bool) void {
    if (!global or !win32.isAdmin()) return;
    if (m.field("persist") == null) return;
    const path = root.join(allocator, true, &[_][]const u8{"persist"}) catch return;
    defer allocator.free(path);
    if (!utils.pathExists(io, path)) return;
    // 用 icacls 授权内置 Users 组（S-1-5-32-545）继承写权限
    const res = std.process.run(allocator, io, .{
        .argv = &[_][]const u8{ "icacls.exe", path, "/grant", "*S-1-5-32-545:(OI)(CI)W" },
        .cwd = .{ .path = "." },
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
        .create_no_window = true,
    }) catch return;
    allocator.free(res.stdout);
    allocator.free(res.stderr);
}

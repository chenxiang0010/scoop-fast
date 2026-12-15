//! 已安装信息读取。对齐 lib/manifest.ps1 的 install_info / installed_manifest
//! 与 lib/versions.ps1 的 Select-CurrentVersion / Get-InstalledVersion。

const std = @import("std");
const utils = @import("utils.zig");

/// <versiondir>/scoop-install.json 或 install.json 的内容。
pub const InstallInfo = struct {
    bucket: ?[]const u8 = null,
    url: ?[]const u8 = null,
    architecture: ?[]const u8 = null,
    hold: bool = false,
    /// 原始 JSON，便于排错
    raw: ?std.json.Value = null,
    arena: ?*std.heap.ArenaAllocator = null,

    pub fn deinit(self: *InstallInfo, allocator: std.mem.Allocator) void {
        if (self.arena) |a| {
            a.deinit();
            allocator.destroy(a);
        }
    }
};

/// 取 install.json 家族文件的路径（scoop-install.json 优先）。返回的切片由调用方释放。
pub fn infoFilePath(allocator: std.mem.Allocator, io: std.Io, version_dir: []const u8) !?[]u8 {
    const primary = try std.fs.path.join(allocator, &[_][]const u8{ version_dir, "scoop-install.json" });
    if (utils.pathExists(io, primary)) return primary;
    allocator.free(primary);

    const fallback = try std.fs.path.join(allocator, &[_][]const u8{ version_dir, "install.json" });
    if (utils.pathExists(io, fallback)) return fallback;
    allocator.free(fallback);
    return null;
}

/// 读取 install.json 家族文件。优先 scoop-install.json，回退 install.json。
/// 文件不存在时返回一个全空的 InstallInfo（不报错），对齐 PS 的 parse_json 返回 null 后各处判空。
pub fn load(allocator: std.mem.Allocator, io: std.Io, version_dir: []const u8) !InstallInfo {
    const primary = try std.fs.path.join(allocator, &[_][]const u8{ version_dir, "scoop-install.json" });
    defer allocator.free(primary);

    var text: ?[]u8 = null;
    if (utils.readFileOwned(allocator, io, primary, 1 << 20)) |t| {
        text = t;
    } else |_| {
        const fallback = try std.fs.path.join(allocator, &[_][]const u8{ version_dir, "install.json" });
        defer allocator.free(fallback);
        if (utils.readFileOwned(allocator, io, fallback, 1 << 20)) |t| {
            text = t;
        } else |_| {}
    }

    const owned = text orelse return .{};
    errdefer allocator.free(owned);

    const arena = try allocator.create(std.heap.ArenaAllocator);
    arena.* = std.heap.ArenaAllocator.init(allocator);
    errdefer {
        arena.deinit();
        allocator.destroy(arena);
    }

    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), owned, .{}) catch {
        allocator.free(owned);
        arena.deinit();
        allocator.destroy(arena);
        return .{};
    };

    var info = InstallInfo{ .raw = parsed, .arena = arena };
    if (parsed == .object) {
        const obj = parsed.object;
        if (obj.get("bucket")) |v| {
            if (v == .string and v.string.len > 0) info.bucket = v.string;
        }
        if (obj.get("url")) |v| {
            if (v == .string and v.string.len > 0) info.url = v.string;
        }
        if (obj.get("architecture")) |v| {
            if (v == .string and v.string.len > 0) info.architecture = v.string;
        }
        if (obj.get("hold")) |v| {
            if (v == .bool) info.hold = v.bool;
        }
    }
    // 原始文本不单独持有：字符串切片都指向 arena，text 已由 arena 外的 owned 持有
    // 这里把 owned 交给 arena 不合适，改为直接释放，因为 JSON 解析已复制字符串到 arena
    allocator.free(owned);
    return info;
}

/// 读取已安装时的 manifest（scoop-manifest.json，回退 manifest.json）。
pub fn loadInstalledManifest(allocator: std.mem.Allocator, io: std.Io, version_dir: []const u8) !?@import("manifest.zig").Manifest {
    const Manifest = @import("manifest.zig").Manifest;
    _ = Manifest;

    const primary = try std.fs.path.join(allocator, &[_][]const u8{ version_dir, "scoop-manifest.json" });
    defer allocator.free(primary);
    if (try @import("manifest.zig").loadFromFile(allocator, io, primary)) |m| return m;

    const fallback = try std.fs.path.join(allocator, &[_][]const u8{ version_dir, "manifest.json" });
    defer allocator.free(fallback);
    return try @import("manifest.zig").loadFromFile(allocator, io, fallback);
}

/// 列出 app 下所有已安装版本目录名，按 install.json 的 LastWriteTimeUtc 升序。
/// 对齐 Get-InstalledVersion：排除 current 与 _*.old*。
pub fn installedVersions(allocator: std.mem.Allocator, io: std.Io, app_dir: []const u8) ![][]const u8 {
    var out = std.array_list.Managed([]const u8).init(allocator);

    var dir = std.Io.Dir.openDirAbsolute(io, app_dir, .{ .iterate = true }) catch return out.toOwnedSlice();
    defer dir.close(io);

    const VersionEntry = struct { name: []const u8, mtime: i96 };
    var entries = std.array_list.Managed(VersionEntry).init(allocator);
    defer entries.deinit();

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        const name = entry.name;
        if (std.mem.eql(u8, name, "current")) continue;
        // 排除 _*.old*
        if (std.mem.startsWith(u8, name, "_") and std.mem.indexOf(u8, name, ".old") != null) continue;

        // 必须有 install.json 或 scoop-install.json 才算一个已安装版本
        const a = std.fs.path.join(allocator, &[_][]const u8{ app_dir, name, "scoop-install.json" }) catch continue;
        const b = std.fs.path.join(allocator, &[_][]const u8{ app_dir, name, "install.json" }) catch {
            allocator.free(a);
            continue;
        };
        const sa = utils.statPath(io, a);
        const sb = utils.statPath(io, b);
        allocator.free(a);
        allocator.free(b);
        const st = sa orelse sb orelse continue;
        try entries.append(.{ .name = try allocator.dupe(u8, name), .mtime = st.mtime.nanoseconds });
    }

    // 按 mtime 升序（PS 的 Sort-Object LastWriteTimeUtc 是升序）
    std.mem.sort(VersionEntry, entries.items, {}, struct {
        fn lt(_: void, x: VersionEntry, y: VersionEntry) bool {
            return x.mtime < y.mtime;
        }
    }.lt);

    // 去重（保留首次出现的顺序）
    for (entries.items) |e| {
        var dup = false;
        for (out.items) |existing| {
            if (std.mem.eql(u8, existing, e.name)) {
                dup = true;
                break;
            }
        }
        if (!dup) try out.append(e.name);
    }
    // 释放未采用的重复名
    for (entries.items) |e| {
        var used = false;
        for (out.items) |existing| {
            if (existing.ptr == e.name.ptr) {
                used = true;
                break;
            }
        }
        if (!used) allocator.free(e.name);
    }
    return out.toOwnedSlice();
}

/// 只从 manifest 文件里取顶层 "version"，不建完整 AST。
/// list / status -l / depends 每次要读 80 多个 scoop-manifest.json，
/// 只为拿一个 version 字段，全量 parse 太浪费。
fn readVersionOnly(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ?[]u8 {
    const content = utils.readFileOwned(allocator, io, path, 32 << 20) catch return null;
    defer allocator.free(content);

    var scanner = std.json.Scanner.initCompleteInput(allocator, content);
    defer scanner.deinit();

    const first = scanner.next() catch return null;
    if (first != .object_begin) return null;

    while (true) {
        switch (scanner.peekNextTokenType() catch return null) {
            .object_end => return null,
            .string => {},
            else => return null,
        }
        const key_tok = scanner.nextAllocMax(allocator, .alloc_if_needed, 4 * 1024 * 1024) catch return null;
        const key = switch (key_tok) {
            .string => |s| allocator.dupe(u8, s) catch return null,
            .allocated_string => |s| s,
            else => return null,
        };
        defer allocator.free(key);

        if (std.mem.eql(u8, key, "version")) {
            const vt = scanner.peekNextTokenType() catch return null;
            if (vt != .string) {
                scanner.skipValue() catch return null;
                continue;
            }
            const vtok = scanner.nextAllocMax(allocator, .alloc_if_needed, 4 * 1024 * 1024) catch return null;
            return switch (vtok) {
                .string => |s| allocator.dupe(u8, s) catch null,
                .allocated_string => |s| s,
                else => null,
            };
        }
        scanner.skipValue() catch return null;
    }
}

/// 选择当前版本。对齐 Select-CurrentVersion：
///   1. 读 current/scoop-manifest.json（回退 manifest.json）的 version
///   2. nightly 时取 current 链接目标目录名
///   3. 否则取已安装版本列表的最后一个
pub fn selectCurrentVersion(
    allocator: std.mem.Allocator,
    io: std.Io,
    app_dir: []const u8,
    no_junction: bool,
) !?[]const u8 {
    const current_dir = try std.fs.path.join(allocator, &[_][]const u8{ app_dir, "current" });
    defer allocator.free(current_dir);

    if (!no_junction) {
        const mp = try std.fs.path.join(allocator, &[_][]const u8{ current_dir, "scoop-manifest.json" });
        defer allocator.free(mp);

        var version: ?[]const u8 = readVersionOnly(allocator, io, mp);
        if (version == null) {
            const mp2 = try std.fs.path.join(allocator, &[_][]const u8{ current_dir, "manifest.json" });
            defer allocator.free(mp2);
            version = readVersionOnly(allocator, io, mp2);
        }

        if (version) |v| {
            if (std.mem.eql(u8, v, "nightly")) {
                allocator.free(v);
                // 取 current 的链接目标名
                var buf: [std.fs.max_path_bytes]u8 = undefined;
                if (std.Io.Dir.readLinkAbsolute(io, current_dir, &buf)) |n| {
                    const target = buf[0..n];
                    const leaf = std.fs.path.basename(target);
                    return try allocator.dupe(u8, leaf);
                } else |_| {}
            } else {
                return v;
            }
        }
    }

    // 回退：已安装版本列表的最后一个
    const versions = try installedVersions(allocator, io, app_dir);
    defer {
        for (versions) |v| allocator.free(v);
        allocator.free(versions);
    }
    if (versions.len == 0) return null;
    return try allocator.dupe(u8, versions[versions.len - 1]);
}

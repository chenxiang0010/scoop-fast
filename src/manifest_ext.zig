//! Manifest 字段的通用访问辅助（url/hash/extract 等一对多字段）。
const std = @import("std");
const manifest = @import("manifest.zig");
const utils = @import("utils.zig");
const env = @import("env.zig");

/// 把 JSON 值转成字符串数组（单字符串也包成单元素数组）。值非法返回空。
pub fn valueToStrings(allocator: std.mem.Allocator, v: ?std.json.Value) ![][]const u8 {
    var out = std.array_list.Managed([]const u8).init(allocator);
    const val = v orelse return out.toOwnedSlice();
    switch (val) {
        .string => |s| try out.append(try allocator.dupe(u8, s)),
        .array => |arr| {
            for (arr.items) |item| {
                if (item == .string) try out.append(try allocator.dupe(u8, item.string));
            }
        },
        else => {},
    }
    return out.toOwnedSlice();
}

/// 取 arch_specific 的字符串列表字段（url/hash/extract_dir/extract_to）。
pub fn archList(allocator: std.mem.Allocator, m: manifest.Manifest, key: []const u8, arch: []const u8) ![][]const u8 {
    return valueToStrings(allocator, m.archSpecific(key, arch));
}

/// 取 arch_specific 的顶层/架构值转成字符串数组。
pub fn freeStrings(allocator: std.mem.Allocator, list: [][]const u8) void {
    for (list) |s| allocator.free(s);
    allocator.free(list);
}

/// 取 scoop 实际的 cache 目录（SCOOP_CACHE > config.cache_path > <root>/cache）。
pub fn cacheDir(allocator: std.mem.Allocator, root: env.Root, environ: *const utils.Environ) ![]u8 {
    if (utils.getEnv(environ, "SCOOP_CACHE")) |v| {
        if (v.len > 0) return allocator.dupe(u8, v);
    }
    if (env.configGetString(allocator, root, "cache_path")) |v| {
        defer allocator.free(v);
        if (v.len > 0) return allocator.dupe(u8, v);
    }
    return std.fs.path.join(allocator, &[_][]const u8{ root.home, "cache" });
}

/// url_remote_filename：从 URI 的 PathAndQuery 取远程文件名。
pub fn urlRemoteFilename(allocator: std.mem.Allocator, url: []const u8) ![]u8 {
    // 解析 path 部分（去掉 scheme://host 和 fragment）
    var rest = url;
    if (std.mem.indexOf(u8, rest, "://")) |idx| {
        rest = rest[idx + 3 ..];
        if (std.mem.indexOfScalar(u8, rest, '/')) |slash| {
            rest = rest[slash..];
        } else {
            rest = "";
        }
    }
    if (std.mem.indexOfScalar(u8, rest, '#')) |hash| rest = rest[0..hash];
    // 取最后一段
    var last_slash: ?usize = null;
    for (rest, 0..) |c, idx| {
        if (c == '/') last_slash = idx;
    }
    var base = if (last_slash) |idx| rest[idx + 1 ..] else rest;
    // 如果匹配 .*[?=]+([\w._-]+) 取捕获组
    if (std.mem.indexOfAny(u8, base, "?=")) |q| {
        var end = q;
        while (end < base.len and (std.ascii.isAlphanumeric(base[end]) or base[end] == '_' or base[end] == '.' or base[end] == '-')) : (end += 1) {}
        if (end > q + 1) base = base[q + 1 .. end];
    }
    // 如果不像文件名（没有点 或 全是版本号），回退 AbsolutePath 的最后一段
    const no_dot = std.mem.indexOfScalar(u8, base, '.') == null;
    var version_like = base.len > 0;
    for (base) |c| {
        if (!(c == 'v' or c == 'V' or c == '.' or std.ascii.isDigit(c))) {
            version_like = false;
            break;
        }
    }
    if (no_dot or version_like) {
        var path_part = rest;
        if (std.mem.indexOfScalar(u8, path_part, '?')) |q| path_part = path_part[0..q];
        var ls: ?usize = null;
        for (path_part, 0..) |c, idx| {
            if (c == '/') ls = idx;
        }
        const ab = if (ls) |idx| path_part[idx + 1 ..] else path_part;
        if (ab.len > 0) base = ab;
    }
    if (std.mem.indexOfScalar(u8, base, '.') == null) {
        if (std.mem.indexOfScalar(u8, url, '#')) |hash| {
            const frag = std.mem.trim(u8, url[hash + 1 ..], "/#");
            if (frag.len > 0) base = frag;
        }
    }
    return allocator.dupe(u8, base);
}

/// 判断 manifest 是否支持指定架构（对齐 Get-SupportedArchitecture）。
/// 返回最终采用的架构名；manifest 没有 url 返回 null。
pub fn supportedArchitecture(allocator: std.mem.Allocator, m: manifest.Manifest, requested: []const u8) !?[]const u8 {
    var arch = requested;
    if (std.mem.eql(u8, arch, "arm64")) {
        // 检查整份 JSON 是否出现 arm64
        var buf = std.Io.Writer.Allocating.init(allocator);
        defer buf.deinit();
        try std.json.Stringify.value(m.value, .{}, &buf.writer);
        const text = buf.written();
        if (std.mem.indexOf(u8, text, "\"arm64\"") == null and std.mem.indexOf(u8, text, "'arm64'") == null) {
            // Windows 11 (build >= 22000) 回退 64bit，Windows 10 回退 32bit
            // 读取注册表/os version 太麻烦，用 ProgramFiles(Arm) 判定不了；用 os build 全局环境
            const build = osBuildNumber();
            arch = if (build >= 22000) "64bit" else "32bit";
        }
    }
    const url_val = m.archSpecific("url", arch);
    if (url_val) |v| {
        switch (v) {
            .string => |s| if (s.len > 0) return arch,
            .array => |a| if (a.items.len > 0) return arch,
            else => {},
        }
    }
    return null;
}

/// 读系统 build 号（失败回退 0）。
fn osBuildNumber() u32 {
    const win32 = @import("win32.zig");
    return win32.osBuildNumber();
}

/// 校验版本号字符集（对齐 test_version_chars）。
pub fn testVersionChars(v: []const u8) bool {
    if (v.len == 0) return false;
    for (v) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '_' or c == '.' or c == '+' or c == '-') continue;
        return false;
    }
    return true;
}

/// 生成 nightly 版本号并提示。返回新字符串。
pub fn nightlyVersion(allocator: std.mem.Allocator, out: *std.Io.Writer, quiet: bool) ![]u8 {
    const console = @import("console.zig");
    if (!quiet) try console.warn(out, "This is a nightly version. Downloaded files won't be verified.", .{});
    const dt = @import("win32.zig").localDate();
    var buf: [32]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "nightly-{d:0>4}{d:0>2}{d:0>2}", .{ dt.y, dt.m, dt.d }) catch "nightly";
    return allocator.dupe(u8, s);
}
/// url_filename：按 Split-Path -Leaf 取最后一段，再按 ? 截断。
pub fn urlFilename(allocator: std.mem.Allocator, url: []const u8) ![]u8 {
    var start: usize = 0;
    for (url, 0..) |c, i| {
        if (c == '/' or c == '\\') start = i + 1;
    }
    var leaf = url[start..];
    if (std.mem.indexOfScalar(u8, leaf, '?')) |q| leaf = leaf[0..q];
    return allocator.dupe(u8, leaf);
}

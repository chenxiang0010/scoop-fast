//! depends 的安装辅助包判定。
//! 对齐 lib/depends.ps1 的 Get-InstallationHelper / Test-7zipRequirement / Test-LessmsiRequirement。

const std = @import("std");
const utils = @import("../../utils.zig");
const env = @import("../../env.zig");
const paths_mod = @import("../../paths.zig");
const Manifest = @import("../../manifest.zig").Manifest;

/// 判断 manifest 是否需要某个安装辅助包（对齐 Get-InstallationHelper）。
pub fn installationHelpers(
    allocator: std.mem.Allocator,
    io: std.Io,
    p: paths_mod.Paths,
    root: env.Root,
    m: *Manifest,
    arch: []const u8,
) ![]const []const u8 {
    var out = std.array_list.Managed([]const u8).init(allocator);
    errdefer out.deinit();

    // url 里出现压缩格式就需要 7zip，出现 .msi 就需要 lessmsi
    const urls = try m.archSpecificStrings("url", arch, allocator);
    defer allocator.free(urls);
    var need_7zip = false;
    var need_lessmsi = false;
    for (urls) |u| {
        if (looksLike7zipArchive(u)) need_7zip = true;
        if (std.ascii.endsWithIgnoreCase(u, ".msi")) need_lessmsi = true;
    }

    // 脚本里出现 Expand-7zipArchive / Expand-MsiArchive / Expand-InnoArchive / Expand-DarkArchive
    const script = try collectScript(allocator, m, arch);
    defer allocator.free(script);

    // 配置门控与 PS 一致：USE_EXTERNAL_7ZIP 为真时不列 7zip，USE_LESSMSI 为假时不列 lessmsi
    const use_external_7zip = env.configGetBool(allocator, root, "USE_EXTERNAL_7ZIP");
    const use_lessmsi = env.configGetBool(allocator, root, "USE_LESSMSI");
    if (!use_external_7zip and (need_7zip or utils.indexOfIgnoreCase(script, "Expand-7zipArchive") != null)) {
        if (!isHelperInstalled(allocator, io, p, "7zip")) try out.append("7zip");
    }
    if (use_lessmsi and (need_lessmsi or utils.indexOfIgnoreCase(script, "Expand-MsiArchive") != null)) {
        if (!isHelperInstalled(allocator, io, p, "lessmsi")) try out.append("lessmsi");
    }
    if (m.field("innosetup") != null or utils.indexOfIgnoreCase(script, "Expand-InnoArchive") != null) {
        if (!isHelperInstalled(allocator, io, p, "innounp")) try out.append("innounp");
    }
    if (utils.indexOfIgnoreCase(script, "Expand-DarkArchive") != null) {
        if (!isHelperInstalled(allocator, io, p, "dark")) try out.append("dark");
    }
    return out.toOwnedSlice();
}

/// 把 pre_install / installer.script / post_install 拼成一段脚本文本。
fn collectScript(allocator: std.mem.Allocator, m: *Manifest, arch: []const u8) ![]u8 {
    var script_buf = std.array_list.Managed(u8).init(allocator);
    errdefer script_buf.deinit();
    for ([_][]const u8{ "pre_install", "post_install" }) |key| {
        const parts = try m.archSpecificStrings(key, arch, allocator);
        defer allocator.free(parts);
        for (parts) |part| {
            try script_buf.appendSlice(part);
            try script_buf.append('\n');
        }
    }
    if (m.field("installer")) |inst| {
        if (inst == .object) {
            if (inst.object.get("script")) |s| {
                if (s == .string) try script_buf.appendSlice(s.string);
                if (s == .array) for (s.array.items) |item| {
                    if (item == .string) {
                        try script_buf.appendSlice(item.string);
                        try script_buf.append('\n');
                    }
                };
            }
        }
    }
    return script_buf.toOwnedSlice();
}

/// 辅助包是否已安装，对齐 Test-HelperInstalled。
/// 已安装的 helper 不再出现在依赖列表里。
pub fn isHelperInstalled(allocator: std.mem.Allocator, io: std.Io, p: paths_mod.Paths, helper: []const u8) bool {
    for ([_]bool{ false, true }) |global| {
        const dir = p.appDir(allocator, helper, global) catch continue;
        defer allocator.free(dir);
        if (utils.pathExists(io, dir)) {
            // 有 current 才算真正可用
            const cur = p.currentDir(allocator, helper, global) catch continue;
            defer allocator.free(cur);
            if (utils.pathExists(io, cur)) return true;
        }
    }
    return false;
}

/// URL 是否指向需要 7zip 的压缩包，对齐 Test-7zipRequirement 的正则：
///   .(001|7z|bz(ip)?2?|gz|img|iso|lzma|lzh|nupkg|rar|tar|t[abgpx]z2?|t?zst|xz)(.[^\d.]+)?$
///
/// 注意 .zip 不在其中：PowerShell 自带 Expand-Archive，不需要 7zip。
pub fn looksLike7zipArchive(url: []const u8) bool {
    const extensions = [_][]const u8{
        ".001",  ".7z",   ".bz",    ".bz2",  ".bzip", ".bzip2", ".gz",   ".img",  ".iso",
        ".lzma", ".lzh",  ".nupkg", ".rar",  ".tar",  ".taz",   ".taz2", ".tbz",  ".tbz2",
        ".tgz",  ".tgz2", ".tpz",   ".tpz2", ".txz",  ".txz2",  ".zst",  ".tzst", ".xz",
    };
    for (extensions) |ext| {
        if (std.ascii.endsWithIgnoreCase(url, ext)) return true;
    }
    return false;
}

// ===== 单元测试 =====
const testing = std.testing;

test "looksLike7zipArchive 常见格式" {
    try testing.expect(looksLike7zipArchive("https://x/a.7z"));
    try testing.expect(looksLike7zipArchive("https://x/a.tar.gz"));
    try testing.expect(looksLike7zipArchive("https://x/a.tzst"));
    try testing.expect(!looksLike7zipArchive("https://x/a.zip")); // zip 用 Expand-Archive
    try testing.expect(!looksLike7zipArchive("https://x/a.exe"));
    try testing.expect(!looksLike7zipArchive("https://x/a.msi"));
}

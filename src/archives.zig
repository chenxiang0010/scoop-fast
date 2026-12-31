//! 压缩包解压，对齐 lib/decompress.ps1 的 Invoke-Extraction 常用分支。
const std = @import("std");
const utils = @import("utils.zig");
const env = @import("env.zig");
const paths_mod = @import("paths.zig");
const manifest = @import("manifest.zig");
const manifest_ext = @import("manifest_ext.zig");
const download = @import("download.zig");
const fsops = @import("fsops.zig");
const console = @import("console.zig");

/// 找 7z 助手路径：scoop 安装的 7zip 或系统 7z。
pub fn find7z(allocator: std.mem.Allocator, io: std.Io, p: paths_mod.Paths) !?[]u8 {
    const helper = try std.fs.path.join(allocator, &[_][]const u8{ p.apps, "7zip", "current", "7z.exe" });
    if (utils.pathExists(io, helper)) return helper;
    allocator.free(helper);
    // 查找 PATH 里的 7z.exe
    const win32 = @import("win32.zig");
    const path_owned = win32.getProcessEnv(allocator, "PATH") orelse return null;
    defer allocator.free(path_owned);
    const path = path_owned;
    var it = std.mem.splitScalar(u8, path, ';');
    while (it.next()) |seg| {
        if (seg.len == 0) continue;
        const cand = try std.fs.path.join(allocator, &[_][]const u8{ seg, "7z.exe" });
        if (utils.pathExists(io, cand)) return cand;
        allocator.free(cand);
    }
    return null;
}

/// 低层 7z 调用：执行 args，返回是否成功。
fn run7z(allocator: std.mem.Allocator, io: std.Io, exe: []const u8, args: []const []const u8) !bool {
    var argv = std.array_list.Managed([]const u8).init(allocator);
    defer argv.deinit();
    try argv.append(exe);
    for (args) |a| try argv.append(a);
    const r = try download.runCommand(allocator, io, argv.items);
    defer allocator.free(r.out);
    return r.code == 0;
}

/// 删除空目录（递归清理空父目录）。对齐 ExtractDir 后清理空顶层目录。
fn cleanupEmptyTop(io: std.Io, dir: []const u8) void {
    if (!win32IsDir(dir)) return;
    var d = std.Io.Dir.openDirAbsolute(io, dir, .{ .iterate = true }) catch return;
    defer d.close(io);
    var it = d.iterate();
    const first = it.next(io) catch return;
    if (first == null) fsops.removeJunction(io, dir);
}

/// 判断目录（用 Win32，遇重解析点不 panic）。
fn win32IsDir(path: []const u8) bool {
    return @import("win32.zig").isDirectory(path);
}

/// 把 dest/src 下的内容整体移到 dest，并尽量删掉空的 src 顶层目录。
pub fn moveExtractDir(allocator: std.mem.Allocator, io: std.Io, dest: []const u8, extract_dir: []const u8) !void {
    if (extract_dir.len == 0) return;
    const src = try std.fs.path.join(allocator, &[_][]const u8{ dest, extract_dir });
    defer allocator.free(src);
    if (!utils.pathExists(io, src)) return;
    // 列出 src 条目并逐个移动到 dest
    var dir = std.Io.Dir.openDirAbsolute(io, src, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var names = std.array_list.Managed([]u8).init(allocator);
    defer {
        for (names.items) |n| allocator.free(n);
        names.deinit();
    }
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        try names.append(try allocator.dupe(u8, entry.name));
    }
    for (names.items) |n| {
        const from = try std.fs.path.join(allocator, &[_][]const u8{ src, n });
        defer allocator.free(from);
        const to = try std.fs.path.join(allocator, &[_][]const u8{ dest, n });
        defer allocator.free(to);
        try fsops.moveItem(allocator, io, from, to);
    }
    fsops.removePath(io, src);
    // 清理空的顶层目录
    if (std.mem.indexOfAny(u8, extract_dir, "/\\")) |idx| {
        const top = try std.fs.path.join(allocator, &[_][]const u8{ dest, extract_dir[0..idx] });
        defer allocator.free(top);
        cleanupEmptyTop(io, top);
    }
}

/// 用 7z 解压一个文件到目标目录。成功返回 true。
pub fn extractWith7z(
    allocator: std.mem.Allocator,
    io: std.Io,
    exe: []const u8,
    archive: []const u8,
    dest: []const u8,
    extract_dir: []const u8,
) !bool {
    fsops.ensureDir(io, dest);
    const out_arg = try std.fmt.allocPrint(allocator, "-o{s}", .{dest});
    defer allocator.free(out_arg);
    const ok = try run7z(allocator, io, exe, &[_][]const u8{ "x", archive, out_arg, "-xr!*.nsis", "-y" });
    if (!ok) return false;
    try moveExtractDir(allocator, io, dest, extract_dir);
    return true;
}

/// 判断扩展名是否需要 7z 解压。
fn is7zExt(name: []const u8) bool {
    const exts = [_][]const u8{ ".7z", ".zip", ".tar", ".gz", ".tgz", ".bz2", ".xz", ".rar", ".lzma", ".cab", ".iso", ".img", ".dmg", ".arj", ".lzh", ".zst", ".001" };
    var lower_buf: [64]u8 = undefined;
    const n = @min(name.len, lower_buf.len);
    for (name[0..n], 0..) |c, i| lower_buf[i] = std.ascii.toLower(c);
    const lower = lower_buf[0..n];
    for (exts) |e| if (std.mem.endsWith(u8, lower, e)) return true;
    return false;
}

/// Invoke-Extraction：按 URL 对应的文件名逐个解压，并删除原压缩包。
pub fn invokeExtraction(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const utils.Environ,
    root: env.Root,
    p: paths_mod.Paths,
    dir: []const u8,
    m: manifest.Manifest,
    arch: []const u8,
    out: *std.Io.Writer,
) !void {
    _ = root;
    _ = environ;
    const urls = try manifest_ext.archList(allocator, m, "url", arch);
    defer manifest_ext.freeStrings(allocator, urls);
    if (urls.len == 0) return;
    const extracts_dir = try manifest_ext.archList(allocator, m, "extract_dir", arch);
    defer manifest_ext.freeStrings(allocator, extracts_dir);
    const extracts_to = try manifest_ext.archList(allocator, m, "extract_to", arch);
    defer manifest_ext.freeStrings(allocator, extracts_to);
    const exe7z = try find7z(allocator, io, p);
    defer if (exe7z) |e| allocator.free(e);

    var extracted: usize = 0;
    for (urls) |url| {
        const fname = try manifest_ext.urlFilename(allocator, url);
        defer allocator.free(fname);
        const file_path = try std.fs.path.join(allocator, &[_][]const u8{ dir, fname });
        defer allocator.free(file_path);
        var do_extract = false;
        var lower_buf: [256]u8 = undefined;
        const ln = @min(fname.len, lower_buf.len);
        for (fname[0..ln], 0..) |c, k| lower_buf[k] = std.ascii.toLower(c);
        const lower = lower_buf[0..ln];
        if (std.mem.endsWith(u8, lower, ".msi")) {
            do_extract = true;
        } else if (is7zExt(lower)) {
            do_extract = true;
        } else if (std.mem.endsWith(u8, lower, ".exe")) {
            // innosetup 的用 innounp，其他跳过（安装器）
            const is_inno = m.field("innosetup");
            if (is_inno != null) {
                do_extract = try extractInno(allocator, io, p, file_path, dir, extracts_dir, extracts_to, extracted, out);
            }
        }
        if (!do_extract) continue;
        if (std.mem.endsWith(u8, lower, ".msi")) {
            // msi 也用 7z 解包
            if (exe7z) |e| {
                _ = try extractWith7z(allocator, io, e, file_path, dir, "");
            }
        } else if (is7zExt(lower)) {
            const ed = if (extracted < extracts_dir.len) extracts_dir[extracted] else "";
            const et = if (extracted < extracts_to.len) extracts_to[extracted] else "";
            const dest = if (et.len > 0) try std.fs.path.join(allocator, &[_][]const u8{ dir, et }) else try allocator.dupe(u8, dir);
            defer allocator.free(dest);
            const remote = try manifest_ext.urlRemoteFilename(allocator, url);
            defer allocator.free(remote);
            try out.print("Extracting \x1b[36m{s}\x1b[0m... ", .{remote});
            if (exe7z) |e| {
                _ = try extractWith7z(allocator, io, e, file_path, dest, ed);
            }
            try console.writeLine(out, .darkgreen, console.useColor(), "Done.");
        }
        extracted += 1;
        std.Io.Dir.deleteFileAbsolute(io, file_path) catch {};
    }
}

/// 用 innounp 解压 Inno Setup 安装包。成功返回 true。
fn extractInno(
    allocator: std.mem.Allocator,
    io: std.Io,
    p: paths_mod.Paths,
    file_path: []const u8,
    dir: []const u8,
    extracts_dir: [][]const u8,
    extracts_to: [][]const u8,
    extracted: usize,
    out: *std.Io.Writer,
) !bool {
    const helper = try std.fs.path.join(allocator, &[_][]const u8{ p.apps, "innounp", "current", "innounp.exe" });
    defer allocator.free(helper);
    if (!utils.pathExists(io, helper)) return false;
    const ed = if (extracted < extracts_dir.len) extracts_dir[extracted] else "";
    const et = if (extracted < extracts_to.len) extracts_to[extracted] else "";
    const dest = if (et.len > 0) try std.fs.path.join(allocator, &[_][]const u8{ dir, et }) else try allocator.dupe(u8, dir);
    defer allocator.free(dest);
    fsops.ensureDir(io, dest);
    var argv = std.array_list.Managed([]const u8).init(allocator);
    defer argv.deinit();
    try argv.appendSlice(&[_][]const u8{ helper, "-x", "-y" });
    const darg = try std.fmt.allocPrint(allocator, "-d{s}", .{dest});
    defer allocator.free(darg);
    try argv.append(darg);
    if (ed.len > 0) {
        const carg = if (ed[0] == '{') try std.fmt.allocPrint(allocator, "-c{s}", .{ed}) else try std.fmt.allocPrint(allocator, "-c{{app}}\\{s}", .{ed});
        defer allocator.free(carg);
        try argv.append(carg);
    } else {
        try argv.append("-c{app}");
    }
    try argv.append(file_path);
    const r = try download.runCommand(allocator, io, argv.items);
    defer allocator.free(r.out);
    try out.print("Extracting {s}... ", .{std.fs.path.basename(file_path)});
    if (r.code != 0) return false;
    try console.writeLine(out, .darkgreen, console.useColor(), "Done.");
    return true;
}

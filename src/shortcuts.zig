//! 开始菜单快捷方式，对齐 lib/shortcuts.ps1。
const std = @import("std");
const utils = @import("utils.zig");
const win32 = @import("win32.zig");
const manifest = @import("manifest.zig");
const manifest_ext = @import("manifest_ext.zig");
const fsops = @import("fsops.zig");
const console = @import("console.zig");

/// 把普通字符串转成 PowerShell 单引号字符串内容。
fn psQuote(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    var out = std.array_list.Managed(u8).init(allocator);
    try out.append('\'');
    for (s) |c| {
        if (c == '\'') try out.append('\'');
        try out.append(c);
    }
    try out.append('\'');
    return out.toOwnedSlice();
}

/// 用 PowerShell WScript.Shell 创建 .lnk。
fn createLnk(
    allocator: std.mem.Allocator,
    io: std.Io,
    lnk_path: []const u8,
    target: []const u8,
    workdir: []const u8,
    arguments: ?[]const u8,
    icon: ?[]const u8,
) !void {
    const q_lnk = try psQuote(allocator, lnk_path);
    defer allocator.free(q_lnk);
    const q_target = try psQuote(allocator, target);
    defer allocator.free(q_target);
    const q_wd = try psQuote(allocator, workdir);
    defer allocator.free(q_wd);
    var script_buf = std.Io.Writer.Allocating.init(allocator);
    defer script_buf.deinit();
    try script_buf.writer.print("$s = New-Object -ComObject WScript.Shell; $l = $s.CreateShortcut({s}); $l.TargetPath = {s}; $l.WorkingDirectory = {s}; ", .{ q_lnk, q_target, q_wd });
    if (arguments) |a| {
        if (a.len > 0) {
            const qa = try psQuote(allocator, a);
            defer allocator.free(qa);
            try script_buf.writer.print("$l.Arguments = {s}; ", .{qa});
        }
    }
    if (icon) |ic| {
        const qi = try psQuote(allocator, ic);
        defer allocator.free(qi);
        try script_buf.writer.print("$l.IconLocation = {s}; ", .{qi});
    }
    try script_buf.writer.writeAll("$l.Save()");
    const script = script_buf.written();
    // 转成 UTF-16LE base64 给 -EncodedCommand
    var utf16 = std.array_list.Managed(u16).init(allocator);
    defer utf16.deinit();
    try std.unicode.utf8ToUtf16LeArrayList(&utf16, script);
    const bytes = std.mem.sliceAsBytes(utf16.items);
    const enc_len = std.base64.standard.Encoder.calcSize(bytes.len);
    const enc = try allocator.alloc(u8, enc_len);
    defer allocator.free(enc);
    _ = std.base64.standard.Encoder.encode(enc, bytes);
    const argv = [_][]const u8{ "powershell.exe", "-NoProfile", "-NonInteractive", "-EncodedCommand", enc };
    const res = std.process.run(allocator, io, .{
        .argv = &argv,
        .cwd = .{ .path = "." },
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
        .create_no_window = true,
    }) catch return;
    allocator.free(res.stdout);
    allocator.free(res.stderr);
}

/// 开始菜单 Scoop Apps 目录（对齐 shortcut_folder）。
pub fn shortcutFolder(allocator: std.mem.Allocator, io: std.Io, global: bool) ![]u8 {
    // CSIDL_STARTMENU=0x0b, CSIDL_COMMON_STARTMENU=0x17
    const base = win32.getFolderPath(allocator, if (global) 0x17 else 0x0b) orelse
        try allocator.dupe(u8, "");
    defer allocator.free(base);
    const folder = try std.fs.path.join(allocator, &[_][]const u8{ base, "Programs", "Scoop Apps" });
    fsops.ensureDir(io, folder);
    return folder;
}

/// 替换变量（$dir/$original_dir/$persist_dir），对齐 substitute。
pub fn substitute(
    allocator: std.mem.Allocator,
    s: []const u8,
    dir: []const u8,
    original_dir: []const u8,
    persist_dir: []const u8,
) ![]u8 {
    var cur = try allocator.dupe(u8, s);
    const subs = [_]struct { key: []const u8, val: []const u8 }{
        .{ .key = "$original_dir", .val = original_dir },
        .{ .key = "$persist_dir", .val = persist_dir },
        .{ .key = "$dir", .val = dir },
    };
    for (subs) |sb| {
        const next = try std.mem.replaceOwned(u8, allocator, cur, sb.key, sb.val);
        allocator.free(cur);
        cur = next;
    }
    return cur;
}

/// 创建开始菜单快捷方式，对齐 create_startmenu_shortcuts。
pub fn createStartMenuShortcuts(
    allocator: std.mem.Allocator,
    io: std.Io,
    m: manifest.Manifest,
    dir: []const u8,
    global: bool,
    arch: []const u8,
    original_dir: []const u8,
    persist_dir: []const u8,
    out: *std.Io.Writer,
) !void {
    const val = m.archSpecific("shortcuts", arch) orelse return;
    if (val != .array) return;
    for (val.array.items) |entry| {
        if (entry != .array or entry.array.items.len < 2) continue;
        const items = entry.array.items;
        if (items[0] != .string or items[1] != .string) continue;
        const target_rel = items[0].string;
        const name = items[1].string;
        const target = try std.fs.path.join(allocator, &[_][]const u8{ dir, target_rel });
        defer allocator.free(target);
        var args_str: []u8 = undefined;
        if (items.len >= 3 and items[2] == .string) {
            args_str = try substitute(allocator, items[2].string, dir, original_dir, persist_dir);
        } else {
            args_str = try allocator.dupe(u8, "");
        }
        defer allocator.free(args_str);
        var icon_path: ?[]u8 = null;
        defer if (icon_path) |ip| allocator.free(ip);
        if (items.len >= 4 and items[3] == .string) {
            icon_path = try std.fs.path.join(allocator, &[_][]const u8{ dir, items[3].string });
        }
        const target_fname = std.fs.path.basename(target);
        if (!utils.pathExists(io, target)) {
            const msg = try std.fmt.allocPrint(allocator, "Creating shortcut for {s} ({s}) failed: Couldn't find {s}", .{ name, target_fname, target });
            defer allocator.free(msg);
            try console.writeLine(out, .darkred, console.useColor(), msg);
            continue;
        }
        if (icon_path) |ip| {
            if (!utils.pathExists(io, ip)) {
                const msg = try std.fmt.allocPrint(allocator, "Creating shortcut for {s} ({s}) failed: Couldn't find icon {s}", .{ name, target_fname, ip });
                defer allocator.free(msg);
                try console.writeLine(out, .darkred, console.useColor(), msg);
                continue;
            }
        }
        const folder = try shortcutFolder(allocator, io, global);
        defer allocator.free(folder);
        if (std.fs.path.dirname(name)) |sub| {
            if (sub.len > 0) {
                const sub_full = try std.fs.path.join(allocator, &[_][]const u8{ folder, sub });
                defer allocator.free(sub_full);
                fsops.ensureDir(io, sub_full);
            }
        }
        const lnk = try std.fmt.allocPrint(allocator, "{s}\\{s}.lnk", .{ folder, name });
        defer allocator.free(lnk);
        if (std.fs.path.dirname(lnk)) |ld| fsops.ensureDir(io, ld);
        const workdir = std.fs.path.dirname(target) orelse "";
        try createLnk(allocator, io, lnk, target, workdir, args_str, icon_path);
        try out.print("Creating shortcut for {s} ({s})\r\n", .{ name, target_fname });
    }
}

/// 删除开始菜单快捷方式，对齐 rm_startmenu_shortcuts。
pub fn rmStartMenuShortcuts(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const utils.Environ,
    m: manifest.Manifest,
    global: bool,
    arch: []const u8,
    out: *std.Io.Writer,
) !void {
    const val = m.archSpecific("shortcuts", arch) orelse return;
    if (val != .array) return;
    const folder = try shortcutFolder(allocator, io, global);
    defer allocator.free(folder);
    for (val.array.items) |entry| {
        if (entry != .array or entry.array.items.len < 2) continue;
        if (entry.array.items[1] != .string) continue;
        const name = entry.array.items[1].string;
        const lnk = try std.fmt.allocPrint(allocator, "{s}\\{s}.lnk", .{ folder, name });
        defer allocator.free(lnk);
        const fp = try fsops.friendlyPath(allocator, environ, lnk);
        defer allocator.free(fp);
        try out.print("Removing shortcut {s}\r\n", .{fp});
        if (utils.pathExists(io, lnk)) std.Io.Dir.deleteFileAbsolute(io, lnk) catch {};
    }
}

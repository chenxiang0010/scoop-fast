//! shim 生成与删除，对齐 lib/core.ps1 的 shim / warn_on_overwrite / get_shim_path
//! 与 lib/install.ps1 的 create_shims / rm_shim / rm_shims。
const std = @import("std");
const utils = @import("utils.zig");
const env = @import("env.zig");
const paths_mod = @import("paths.zig");
const win32 = @import("win32.zig");
const envvars = @import("envvars.zig");
const config_store = @import("config_store.zig");
const console = @import("console.zig");

/// 判断是否以忽略大小写的后缀结尾。
fn endsWithIgnoreCase(s: []const u8, suffix: []const u8) bool {
    if (s.len < suffix.len) return false;
    return std.ascii.eqlIgnoreCase(s[s.len - suffix.len ..], suffix);
}

/// 取文件名（最后一个分隔符之后）。
fn fname(path: []const u8) []const u8 {
    if (std.mem.lastIndexOfAny(u8, path, "/\\")) |idx| return path[idx + 1 ..];
    return path;
}

/// 去掉最后一个扩展名，对齐 strip_ext。
fn stripExt(name: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, name, '.')) |idx| return name[0..idx];
    return name;
}

/// 把字符串转成小写（新分配）。
fn toLowerDup(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    const out = try allocator.alloc(u8, s.len);
    for (s, 0..) |c, i| out[i] = std.ascii.toLower(c);
    return out;
}

/// 写 UTF-8 无 BOM 文件（覆写），创建父目录。对齐 Out-UTF8File / WriteAllLines。
fn writeFile(io: std.Io, path: []const u8, content: []const u8) !void {
    try config_store.writeFileAbsolute(io, path, content);
}

/// 读 shim 文件内容并把行用空格拼起来（对齐 Get-Content -Encoding UTF8 | -join ' '）。
fn readShimJoined(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ?[]u8 {
    const content = utils.readFileOwned(allocator, io, path, 1 << 20) catch return null;
    defer allocator.free(content);
    var out = std.array_list.Managed(u8).init(allocator);
    for (content) |c| {
        if (c == '\r') continue;
        if (c == '\n') {
            out.append(' ') catch return null;
        } else {
            out.append(c) catch return null;
        }
    }
    return out.toOwnedSlice() catch null;
}

/// 从文本里找 <apps_dir>[/\]<app> 捕获 app 名（小写），对齐 get_app_name。
pub fn appNameFromText(allocator: std.mem.Allocator, text: []const u8, apps_dir: []const u8) ?[]u8 {
    if (apps_dir.len == 0) return null;
    const idx = utils.indexOfIgnoreCase(text, apps_dir) orelse return null;
    const after = idx + apps_dir.len;
    if (after >= text.len) return null;
    if (text[after] != '\\' and text[after] != '/') return null;
    const start = after + 1;
    var end = start;
    while (end < text.len and text[end] != '\\' and text[end] != '/') : (end += 1) {}
    if (end == start) return null;
    return toLowerDup(allocator, text[start..end]) catch null;
}

/// 从 shim 文件推导 app 名，对齐 get_app_name_from_shim。找不到返回空串。
pub fn appNameFromShim(allocator: std.mem.Allocator, io: std.Io, p: paths_mod.Paths, shim_path: []const u8) []u8 {
    const joined = readShimJoined(allocator, io, shim_path) orelse return allocator.dupe(u8, "") catch return &[_]u8{};
    defer allocator.free(joined);
    if (utils.pathExists(io, p.apps)) {
        if (appNameFromText(allocator, joined, p.apps)) |n| return n;
    }
    if (utils.pathExists(io, p.apps_global)) {
        if (appNameFromText(allocator, joined, p.apps_global)) |n| return n;
    }
    return allocator.dupe(u8, "") catch &[_]u8{};
}

/// 从普通文件路径推导 app 名（对齐 get_app_name）。
fn appNameFromPath(allocator: std.mem.Allocator, io: std.Io, p: paths_mod.Paths, path: []const u8) []u8 {
    if (utils.pathExists(io, p.apps)) {
        if (appNameFromText(allocator, path, p.apps)) |n| return n;
    }
    if (utils.pathExists(io, p.apps_global)) {
        if (appNameFromText(allocator, path, p.apps_global)) |n| return n;
    }
    return allocator.dupe(u8, "") catch &[_]u8{};
}

/// 读 PE 的 Machine 字段（失败返回 0）。
fn peMachine(io: std.Io, path: []const u8) u16 {
    const data = utils.readFileOwned(std.heap.page_allocator, io, path, 16 << 20) catch return 0;
    defer std.heap.page_allocator.free(data);
    if (data.len < 0x40) return 0;
    const pe_off = std.mem.readInt(u32, data[0x3C..0x40], .little);
    if (pe_off + 6 > data.len) return 0;
    return std.mem.readInt(u16, data[pe_off + 4 ..][0..2], .little);
}

/// 读 PE 的 Subsystem 字段（失败返回 -1）。
fn peSubsystem(io: std.Io, path: []const u8) i16 {
    const data = utils.readFileOwned(std.heap.page_allocator, io, path, 16 << 20) catch return -1;
    defer std.heap.page_allocator.free(data);
    if (data.len < 0x40) return -1;
    const pe_off = std.mem.readInt(u32, data[0x3C..0x40], .little);
    if (pe_off + 0x5E > data.len) return -1;
    return std.mem.readInt(i16, data[pe_off + 0x5C ..][0..2], .little);
}

/// 改 PE 的 Subsystem 字段，成功返回 true。
fn setPeSubsystem(io: std.Io, path: []const u8, subsystem: i16) bool {
    const allocator = std.heap.page_allocator;
    const data = utils.readFileOwned(allocator, io, path, 16 << 20) catch return false;
    defer allocator.free(data);
    if (data.len < 0x40) return false;
    const pe_off = std.mem.readInt(u32, data[0x3C..0x40], .little);
    if (pe_off + 0x5E > data.len) return false;
    std.mem.writeInt(i16, data[pe_off + 0x5C ..][0..2], subsystem, .little);
    writeFile(io, path, data) catch return false;
    return true;
}

/// 取 shim.exe 模板路径（对齐 get_shim_path）。配置未知版本时打印 warn 并返回 null。
fn getShimTemplatePath(allocator: std.mem.Allocator, io: std.Io, root: env.Root, out: *std.Io.Writer) !?[]u8 {
    _ = io;
    const cfg = env.configGetString(allocator, root, "shim") orelse try allocator.dupe(u8, "kiennq");
    defer allocator.free(cfg);
    const sub = if (std.mem.eql(u8, cfg, "scoopcs"))
        "scoopcs"
    else if (std.mem.eql(u8, cfg, "71"))
        "71"
    else if (std.mem.eql(u8, cfg, "kiennq"))
        "kiennq"
    else if (std.mem.eql(u8, cfg, "default"))
        "scoopcs"
    else {
        try console.warn(out, "Unknown shim version: '{s}'", .{cfg});
        return null;
    };
    const p = try std.fs.path.join(allocator, &[_][]const u8{ root.home, "apps", "scoop", "current", "supporting", "shims", sub, "shim.exe" });
    return p;
}

/// 覆盖 shim 前的处理与警告（对齐 warn_on_overwrite）。
fn warnOnOverwrite(allocator: std.mem.Allocator, io: std.Io, p: paths_mod.Paths, shim_rel: []const u8, path: []const u8, out: *std.Io.Writer) !void {
    if (!utils.pathExists(io, shim_rel)) return;
    const shim_app = appNameFromShim(allocator, io, p, shim_rel);
    defer allocator.free(shim_app);
    const path_app = appNameFromPath(allocator, io, p, path);
    defer allocator.free(path_app);
    if (std.ascii.eqlIgnoreCase(shim_app, path_app)) return;
    const real_alt = try std.fmt.allocPrint(allocator, "{s}.{s}", .{ shim_rel, path_app });
    defer allocator.free(real_alt);
    if (utils.pathExists(io, real_alt)) std.Io.Dir.deleteFileAbsolute(io, real_alt) catch {};
    if (shim_app.len > 0) {
        const alt_path = try std.fmt.allocPrint(allocator, "{s}.{s}", .{ shim_rel, shim_app });
        defer allocator.free(alt_path);
        std.Io.Dir.renameAbsolute(shim_rel, alt_path, io) catch {};
    }
    const shimname_in = fname(shim_rel);
    const shimname = if (endsWithIgnoreCase(shimname_in, ".shim"))
        try std.fmt.allocPrint(allocator, "{s}exe", .{shimname_in[0 .. shimname_in.len - 5]})
    else
        try allocator.dupe(u8, shimname_in);
    defer allocator.free(shimname);
    const fname_in = fname(path);
    const filename = if (endsWithIgnoreCase(fname_in, ".shim"))
        try std.fmt.allocPrint(allocator, "{s}exe", .{fname_in[0 .. fname_in.len - 5]})
    else
        try allocator.dupe(u8, fname_in);
    defer allocator.free(filename);
    if (shim_app.len > 0) {
        try console.warn(out, "Overwriting shim ('{s}' -> '{s}') installed from {s}", .{ shimname, filename, shim_app });
    } else {
        try console.warn(out, "Overwriting shim ('{s}' -> '{s}')", .{ shimname, filename });
    }
}

/// 计算从 from_dir 到 to_file 的相对路径（同盘），不同盘返回 null。
fn relativePath(allocator: std.mem.Allocator, from_dir: []const u8, to_file: []const u8) !?[]u8 {
    if (from_dir.len < 2 or to_file.len < 2) return null;
    if (std.ascii.toLower(from_dir[0]) != std.ascii.toLower(to_file[0]) or from_dir[1] != ':' or to_file[1] != ':') return null;
    var from_parts = std.array_list.Managed([]const u8).init(allocator);
    defer from_parts.deinit();
    var to_parts = std.array_list.Managed([]const u8).init(allocator);
    defer to_parts.deinit();
    var it1 = std.mem.tokenizeAny(u8, from_dir[2..], "\\/");
    while (it1.next()) |seg| try from_parts.append(seg);
    var it2 = std.mem.tokenizeAny(u8, to_file[2..], "\\/");
    while (it2.next()) |seg| try to_parts.append(seg);
    var common: usize = 0;
    while (common < from_parts.items.len and common < to_parts.items.len and
        std.ascii.eqlIgnoreCase(from_parts.items[common], to_parts.items[common])) : (common += 1)
    {}
    var out = std.array_list.Managed(u8).init(allocator);
    var i = common;
    while (i < from_parts.items.len) : (i += 1) {
        try out.appendSlice("..\\");
    }
    i = common;
    while (i < to_parts.items.len) : (i += 1) {
        try out.appendSlice(to_parts.items[i]);
        if (i + 1 < to_parts.items.len) try out.append('\\');
    }
    return try out.toOwnedSlice();
}

/// 生成一个 shim（对齐 core.ps1 的 shim）。
pub fn shim(
    allocator: std.mem.Allocator,
    io: std.Io,
    root: env.Root,
    p: paths_mod.Paths,
    path: []const u8,
    global: bool,
    name_in: ?[]const u8,
    arg: ?[]const u8,
    out: *std.Io.Writer,
) !void {
    if (!utils.pathExists(io, path)) {
        try console.abort(out, "Can't shim '{s}': couldn't find '{s}'.", .{ fname(path), path });
        return error.Abort;
    }
    const shimdir = if (global) p.shims_global else p.shims;
    if (!utils.pathExists(io, shimdir)) {
        std.Io.Dir.createDirPath(.cwd(), io, shimdir) catch {};
    }
    try envvars.addPath(allocator, io, out, &[_][]const u8{shimdir}, "PATH", global, false, false);
    const name = if (name_in) |n| (if (n.len > 0) n else stripExt(fname(path))) else stripExt(fname(path));
    const lname = try toLowerDup(allocator, name);
    defer allocator.free(lname);
    const shim_base = try std.fs.path.join(allocator, &[_][]const u8{ shimdir, lname });
    defer allocator.free(shim_base);
    // 绝对路径
    const resolved_owned = std.Io.Dir.realPathFileAlloc(.cwd(), io, path, allocator) catch try allocator.dupe(u8, path);
    defer allocator.free(resolved_owned);
    const resolved = try allocator.dupe(u8, resolved_owned);
    defer allocator.free(resolved);
    const arg_s = arg orelse "";
    const arg_part = try allocator.dupe(u8, arg_s);
    defer allocator.free(arg_part);
    const ext_lower = try toLowerDup(allocator, std.fs.path.extension(path));
    defer allocator.free(ext_lower);
    const is_exe = std.mem.eql(u8, ext_lower, ".exe") or std.mem.eql(u8, ext_lower, ".com");
    const is_cmd = std.mem.eql(u8, ext_lower, ".bat") or std.mem.eql(u8, ext_lower, ".cmd");
    const is_ps1 = std.mem.eql(u8, ext_lower, ".ps1");
    const is_jar = std.mem.eql(u8, ext_lower, ".jar");
    const is_py = std.mem.eql(u8, ext_lower, ".py");

    if (is_exe) {
        const shim_shim = try std.fmt.allocPrint(allocator, "{s}.shim", .{shim_base});
        defer allocator.free(shim_shim);
        try warnOnOverwrite(allocator, io, p, shim_shim, path, out);
        const tmpl = (try getShimTemplatePath(allocator, io, root, out)) orelse return error.Abort;
        defer allocator.free(tmpl);
        const shim_exe = try std.fmt.allocPrint(allocator, "{s}.exe", .{shim_base});
        defer allocator.free(shim_exe);
        try std.Io.Dir.copyFileAbsolute(tmpl, shim_exe, io, .{});
        var rewrote: []u8 = try allocator.dupe(u8, resolved);
        defer allocator.free(rewrote);
        const machine = peMachine(io, shim_exe);
        if (machine == 0x014c) {
            // 64 位系统上 x86 shim 需要改写 System32/SysWOW64 路径
            const sysroot = win32.getProcessEnv(allocator, "SystemRoot");
            defer if (sysroot) |s| allocator.free(s);
            if (sysroot) |sr| {
                const sysdir = try std.fmt.allocPrint(allocator, "{s}\\System32", .{sr});
                defer allocator.free(sysdir);
                const sysnative = try std.fmt.allocPrint(allocator, "{s}\\Sysnative", .{sr});
                defer allocator.free(sysnative);
                const syswow = try std.fmt.allocPrint(allocator, "{s}\\SysWOW64", .{sr});
                defer allocator.free(syswow);
                // 对齐 -like "$sysdir\\*"：只在本路径位于 System32 / SysWOW64 下时改写
                const sysdir_prefix = try std.fmt.allocPrint(allocator, "{s}\\", .{sysdir});
                defer allocator.free(sysdir_prefix);
                const syswow_prefix = try std.fmt.allocPrint(allocator, "{s}\\", .{syswow});
                defer allocator.free(syswow_prefix);
                if (std.ascii.startsWithIgnoreCase(rewrote, sysdir_prefix)) {
                    const replaced = try std.mem.concat(allocator, u8, &[_][]const u8{ sysnative, rewrote[sysdir_prefix.len - 1 ..] });
                    allocator.free(rewrote);
                    rewrote = replaced;
                } else if (std.ascii.startsWithIgnoreCase(rewrote, syswow_prefix)) {
                    const replaced = try std.mem.concat(allocator, u8, &[_][]const u8{ sysdir, rewrote[syswow_prefix.len - 1 ..] });
                    allocator.free(rewrote);
                    rewrote = replaced;
                }
            }
        }
        const content = if (arg_s.len > 0)
            try std.fmt.allocPrint(allocator, "path = \"{s}\"\r\nargs = {s}", .{ rewrote, arg_s })
        else
            try std.fmt.allocPrint(allocator, "path = \"{s}\"\r\n", .{rewrote});
        defer allocator.free(content);
        try writeFile(io, shim_shim, content);
        if (peSubsystem(io, resolved) == 2) {
            try out.print("Making {s}.exe a GUI binary.\r\n", .{shim_base});
            _ = setPeSubsystem(io, shim_exe, 2);
        }
        return;
    }

    if (is_cmd) {
        const shim_cmd = try std.fmt.allocPrint(allocator, "{s}.cmd", .{shim_base});
        defer allocator.free(shim_cmd);
        try warnOnOverwrite(allocator, io, p, shim_cmd, path, out);
        const cmd_content = try std.fmt.allocPrint(allocator, "@rem {s}\r\n@\"{s}\" {s} %*\r\n", .{ resolved, resolved, arg_part });
        defer allocator.free(cmd_content);
        try writeFile(io, shim_cmd, cmd_content);
        try warnOnOverwrite(allocator, io, p, shim_base, path, out);
        const sh_content = try std.fmt.allocPrint(allocator, "#!/bin/sh\n# {s}\nMSYS2_ARG_CONV_EXCL=/C cmd.exe /C \"{s}\" {s} \"$@\"", .{ resolved, resolved, arg_part });
        defer allocator.free(sh_content);
        try writeFile(io, shim_base, sh_content);
        return;
    }

    if (is_ps1) {
        const shim_ps1 = try std.fmt.allocPrint(allocator, "{s}.ps1", .{shim_base});
        defer allocator.free(shim_ps1);
        try warnOnOverwrite(allocator, io, p, shim_ps1, path, out);
        const rel_owned = try relativePath(allocator, shimdir, resolved);
        defer if (rel_owned) |r| allocator.free(r);
        const node_abs = (rel_owned == null);
        var ps1_content: []u8 = undefined;
        if (node_abs) {
            ps1_content = try std.fmt.allocPrint(allocator, "# {s}\r\n$path = \"{s}\"\r\nif ($MyInvocation.ExpectingInput) {{ $input | & $path {s} @args }} else {{ & $path {s} @args }}\r\nexit $LASTEXITCODE\r\n", .{ resolved, path, arg_part, arg_part });
        } else {
            ps1_content = try std.fmt.allocPrint(allocator, "# {s}\r\n$path = Join-Path $PSScriptRoot \"{s}\"\r\nif ($MyInvocation.ExpectingInput) {{ $input | & $path {s} @args }} else {{ & $path {s} @args }}\r\nexit $LASTEXITCODE\r\n", .{ resolved, rel_owned.?, arg_part, arg_part });
        }
        defer allocator.free(ps1_content);
        try writeFile(io, shim_ps1, ps1_content);
        const shim_cmd2 = try std.fmt.allocPrint(allocator, "{s}.cmd", .{shim_base});
        defer allocator.free(shim_cmd2);
        try warnOnOverwrite(allocator, io, p, shim_cmd2, path, out);
        const cmd_content = try std.fmt.allocPrint(allocator, "@rem {s}\r\n@echo off\r\nwhere /q pwsh.exe\r\nif %errorlevel% equ 0 (\r\n    pwsh -noprofile -ex unrestricted -file \"{s}\" {s} %*\r\n) else (\r\n    powershell -noprofile -ex unrestricted -file \"{s}\" {s} %*\r\n)\r\n", .{ resolved, resolved, arg_part, resolved, arg_part });
        defer allocator.free(cmd_content);
        try writeFile(io, shim_cmd2, cmd_content);
        try warnOnOverwrite(allocator, io, p, shim_base, path, out);
        const sh_content = try std.fmt.allocPrint(allocator, "#!/bin/sh\n# {s}\nif command -v pwsh.exe > /dev/null 2>&1; then\n    pwsh.exe -noprofile -ex unrestricted -file \"{s}\" {s} \"$@\"\nelse\n    powershell.exe -noprofile -ex unrestricted -file \"{s}\" {s} \"$@\"\nfi", .{ resolved, resolved, arg_part, resolved, arg_part });
        defer allocator.free(sh_content);
        try writeFile(io, shim_base, sh_content);
        return;
    }

    if (is_jar) {
        const shim_cmd = try std.fmt.allocPrint(allocator, "{s}.cmd", .{shim_base});
        defer allocator.free(shim_cmd);
        try warnOnOverwrite(allocator, io, p, shim_cmd, path, out);
        const parent = std.fs.path.dirname(resolved) orelse "";
        const cmd_content = try std.fmt.allocPrint(allocator, "@rem {s}\r\n@pushd {s}\r\n@java -jar \"{s}\" {s} %*\r\n@popd\r\n", .{ resolved, parent, resolved, arg_part });
        defer allocator.free(cmd_content);
        try writeFile(io, shim_cmd, cmd_content);
        try warnOnOverwrite(allocator, io, p, shim_base, path, out);
        const sh_content = try std.fmt.allocPrint(allocator, "#!/bin/sh\n# {s}\nif [ $WSL_INTEROP ]\nthen\n  cd $(wslpath -u '{s}')\nelse\n  cd $(cygpath -u '{s}')\nfi\njava.exe -jar \"{s}\" {s} \"$@\"", .{ resolved, parent, parent, resolved, arg_part });
        defer allocator.free(sh_content);
        try writeFile(io, shim_base, sh_content);
        return;
    }

    if (is_py) {
        const shim_cmd = try std.fmt.allocPrint(allocator, "{s}.cmd", .{shim_base});
        defer allocator.free(shim_cmd);
        try warnOnOverwrite(allocator, io, p, shim_cmd, path, out);
        const cmd_content = try std.fmt.allocPrint(allocator, "@rem {s}\r\n@python \"{s}\" {s} %*\r\n", .{ resolved, resolved, arg_part });
        defer allocator.free(cmd_content);
        try writeFile(io, shim_cmd, cmd_content);
        try warnOnOverwrite(allocator, io, p, shim_base, path, out);
        const sh_content = try std.fmt.allocPrint(allocator, "#!/bin/sh\n# {s}\npython.exe \"{s}\" {s} \"$@\"", .{ resolved, resolved, arg_part });
        defer allocator.free(sh_content);
        try writeFile(io, shim_base, sh_content);
        return;
    }

    // 其它类型：交给 bash 执行
    const quoted_arg = try allocator.dupe(u8, arg_s);
    defer allocator.free(quoted_arg);
    const shim_cmd = try std.fmt.allocPrint(allocator, "{s}.cmd", .{shim_base});
    defer allocator.free(shim_cmd);
    try warnOnOverwrite(allocator, io, p, shim_cmd, path, out);
    const qa = if (quoted_arg.len > 0) try std.fmt.allocPrint(allocator, "\"{s}\"", .{quoted_arg}) else try allocator.dupe(u8, "");
    defer allocator.free(qa);
    const cmd_content = try std.fmt.allocPrint(allocator, "@rem {s}\r\n@echo off\r\nbash -c \"command -v wslpath >/dev/null\"\r\nif %errorlevel% equ 0 (\r\n  bash \"$(wslpath -u '{s}')\" {s} %*\r\n) else (\r\n  set args={s} %*\r\n  setlocal enabledelayedexpansion\r\n  if not \"!args!\"==\"\" set args=!args:\"=\"\"!\r\n  bash -c \"$(cygpath -u '{s}') !args!\"\r\n)\r\n", .{ resolved, resolved, qa, qa, resolved });
    defer allocator.free(cmd_content);
    try writeFile(io, shim_cmd, cmd_content);
    try warnOnOverwrite(allocator, io, p, shim_base, path, out);
    const sh_content = try std.fmt.allocPrint(allocator, "#!/bin/sh\n# {s}\nif [ $WSL_INTEROP ]\nthen\n  \"$(wslpath -u '{s}')\" {s} \"$@\"\nelse\n  \"$(cygpath -u '{s}')\" {s} \"$@\"\nfi", .{ resolved, resolved, arg_part, resolved, arg_part });
    defer allocator.free(sh_content);
    try writeFile(io, shim_base, sh_content);
}

/// 删除一个 shim（对齐 install.ps1 的 rm_shim）。app 非空时只删该 app 的备用 shim。
pub fn rmShim(
    allocator: std.mem.Allocator,
    io: std.Io,
    shimdir: []const u8,
    name: []const u8,
    app: ?[]const u8,
    out: *std.Io.Writer,
) !void {
    const exts = [_][]const u8{ "", ".shim", ".cmd", ".ps1" };
    for (exts) |ext| {
        const shim_path = try std.fmt.allocPrint(allocator, "{s}\\{s}{s}", .{ shimdir, name, ext });
        defer allocator.free(shim_path);
        if (app) |app_name| {
            const alt_path = try std.fmt.allocPrint(allocator, "{s}.{s}", .{ shim_path, app_name });
            defer allocator.free(alt_path);
            if (utils.pathExists(io, alt_path)) {
                try out.print("Removing shim '{s}{s}.{s}'.\r\n", .{ name, ext, app_name });
                std.Io.Dir.deleteFileAbsolute(io, alt_path) catch {};
                continue;
            }
        }
        if (!utils.pathExists(io, shim_path)) continue;
        try out.print("Removing shim '{s}{s}'.\r\n", .{ name, ext });
        std.Io.Dir.deleteFileAbsolute(io, shim_path) catch {};
        // 找出同名前缀的备用 shim（排除 .shim/.cmd/.ps1）
        const base_leaf = try std.fmt.allocPrint(allocator, "{s}{s}.", .{ name, ext });
        defer allocator.free(base_leaf);
        var best_name: ?[]u8 = null;
        var best_time: i96 = std.math.minInt(i96);
        defer if (best_name) |b| allocator.free(b);
        if (std.Io.Dir.openDirAbsolute(io, shimdir, .{ .iterate = true })) |dir_const| {
            var dir = dir_const;
            defer dir.close(io);
            var it = dir.iterate();
            while (it.next(io) catch null) |entry| {
                if (entry.kind != .file) continue;
                if (entry.name.len <= base_leaf.len) continue;
                if (!std.ascii.startsWithIgnoreCase(entry.name, base_leaf)) continue;
                if (endsWithIgnoreCase(entry.name, ".shim") or endsWithIgnoreCase(entry.name, ".cmd") or endsWithIgnoreCase(entry.name, ".ps1")) continue;
                const full = try std.fs.path.join(allocator, &[_][]const u8{ shimdir, entry.name });
                defer allocator.free(full);
                const st = std.Io.Dir.statFile(.cwd(), io, full, .{}) catch continue;
                if (st.mtime.nanoseconds > best_time) {
                    best_time = st.mtime.nanoseconds;
                    if (best_name) |b| allocator.free(b);
                    best_name = try allocator.dupe(u8, entry.name);
                }
            }
        } else |_| {}
        if (best_name) |bn| {
            // 去掉最后一个扩展名后重命名回原名
            const new_leaf = if (std.mem.lastIndexOfScalar(u8, bn, '.')) |dot| bn[0..dot] else bn;
            const old_full = try std.fs.path.join(allocator, &[_][]const u8{ shimdir, bn });
            defer allocator.free(old_full);
            const new_full = try std.fs.path.join(allocator, &[_][]const u8{ shimdir, new_leaf });
            defer allocator.free(new_full);
            std.Io.Dir.renameAbsolute(old_full, new_full, io) catch {};
        } else if (std.mem.eql(u8, ext, ".shim")) {
            const exe_path = try std.fmt.allocPrint(allocator, "{s}\\{s}.exe", .{ shimdir, name });
            defer allocator.free(exe_path);
            try out.print("Removing shim '{s}.exe'.\r\n", .{name});
            std.Io.Dir.deleteFileAbsolute(io, exe_path) catch {};
        }
    }
}

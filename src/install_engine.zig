//! 安装引擎核心，对齐 lib/install.ps1 的 install_app 及相关函数。
const std = @import("std");
const utils = @import("utils.zig");
const env = @import("env.zig");
const paths_mod = @import("paths.zig");
const manifest = @import("manifest.zig");
const manifest_lookup = @import("manifest_lookup.zig");
const manifest_ext = @import("manifest_ext.zig");
const download = @import("download.zig");
const archives = @import("archives.zig");
const shims = @import("shims.zig");
const shortcuts = @import("shortcuts.zig");
const env_ops = @import("env_ops.zig");
const persist = @import("persist.zig");
const psmodules = @import("psmodules.zig");
const fsops = @import("fsops.zig");
const console = @import("console.zig");
const win32 = @import("win32.zig");

/// 读 arch-specific 对象里的字符串字段。
fn objectString(allocator: std.mem.Allocator, v: std.json.Value, key: []const u8) !?[]u8 {
    if (v != .object) return null;
    const f = v.object.get(key) orelse return null;
    if (f != .string) return null;
    const d = try allocator.dupe(u8, f.string);
    return d;
}

/// 读 arch-specific 对象里的布尔字段。
fn objectBool(v: std.json.Value, key: []const u8) bool {
    if (v != .object) return false;
    const f = v.object.get(key) orelse return false;
    return switch (f) {
        .bool => |b| b,
        .string => |s| std.mem.eql(u8, s, "true"),
        else => false,
    };
}

/// 运行 hook 脚本（pre_install/post_install/installer/uninstaller 等）。
pub fn runHookScript(
    allocator: std.mem.Allocator,
    io: std.Io,
    m: manifest.Manifest,
    hook_type: []const u8,
    arch: []const u8,
    dir: []const u8,
    original_dir: []const u8,
    persist_dir: []const u8,
    app: []const u8,
    global: bool,
    out: *std.Io.Writer,
) !void {
    var script_val = m.archSpecific(hook_type, arch) orelse return;
    if (std.mem.eql(u8, hook_type, "installer") or std.mem.eql(u8, hook_type, "uninstaller")) {
        if (script_val == .object) {
            script_val = script_val.object.get("script") orelse return;
        } else return;
    }
    var script_buf = std.Io.Writer.Allocating.init(allocator);
    defer script_buf.deinit();
    switch (script_val) {
        .string => |s| try script_buf.writer.writeAll(s),
        .array => |arr| {
            var first = true;
            for (arr.items) |item| {
                if (item == .string) {
                    if (!first) try script_buf.writer.writeAll("\r\n");
                    try script_buf.writer.writeAll(item.string);
                    first = false;
                }
            }
        },
        else => return,
    }
    const script = script_buf.written();
    if (script.len == 0) return;
    try out.print("Running {s} script... ", .{hook_type});
    const q_dir = try psQuote(allocator, dir);
    defer allocator.free(q_dir);
    const q_orig = try psQuote(allocator, original_dir);
    defer allocator.free(q_orig);
    const q_pers = try psQuote(allocator, persist_dir);
    defer allocator.free(q_pers);
    const q_ver = try psQuote(allocator, m.str("version") orelse "");
    defer allocator.free(q_ver);
    const q_arch = try psQuote(allocator, arch);
    defer allocator.free(q_arch);
    const q_app = try psQuote(allocator, app);
    defer allocator.free(q_app);
    var ps = std.Io.Writer.Allocating.init(allocator);
    defer ps.deinit();
    try ps.writer.writeAll("$ErrorActionPreference='Stop'; ");
    try ps.writer.print("$dir={s}; $original_dir={s}; $persist_dir={s}; $version={s}; $architecture={s}; $app={s}; ", .{ q_dir, q_orig, q_pers, q_ver, q_arch, q_app });
    try ps.writer.print("$global={s};\r\n", .{if (global) "$true" else "$false"});
    try ps.writer.writeAll(script);
    const ok = try runPs(allocator, io, ps.written());
    if (!ok) {
        try out.writeAll("\r\n");
        return error.HookFailed;
    }
    try console.writeLine(out, .darkgreen, console.useColor(), "Done.");
}

/// PowerShell 单引号转义字符串。
fn psQuote(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    var b = std.array_list.Managed(u8).init(allocator);
    try b.append('\'');
    for (s) |c| {
        if (c == '\'') try b.append('\'');
        try b.append(c);
    }
    try b.append('\'');
    return b.toOwnedSlice();
}

/// 通过 powershell -EncodedCommand 执行脚本片段，返回是否成功。
fn runPs(allocator: std.mem.Allocator, io: std.Io, script: []const u8) !bool {
    var utf16 = std.array_list.Managed(u16).init(allocator);
    defer utf16.deinit();
    try std.unicode.utf8ToUtf16LeArrayList(&utf16, script);
    const bytes = std.mem.sliceAsBytes(utf16.items);
    const enc_len = std.base64.standard.Encoder.calcSize(bytes.len);
    const enc = try allocator.alloc(u8, enc_len);
    defer allocator.free(enc);
    _ = std.base64.standard.Encoder.encode(enc, bytes);
    const argv = [_][]const u8{ "powershell.exe", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-EncodedCommand", enc };
    const res = std.process.run(allocator, io, .{
        .argv = &argv,
        .cwd = .{ .path = "." },
        .stdout_limit = .limited(1 << 20),
        .stderr_limit = .limited(1 << 20),
        .create_no_window = true,
    }) catch return false;
    allocator.free(res.stdout);
    allocator.free(res.stderr);
    return switch (res.term) {
        .exited => |c| c == 0,
        else => false,
    };
}

/// 运行安装器/卸载器，对齐 Invoke-Installer。
pub fn invokeInstaller(
    allocator: std.mem.Allocator,
    io: std.Io,
    m: manifest.Manifest,
    kind: []const u8,
    dir: []const u8,
    arch: []const u8,
    app: []const u8,
    global: bool,
    out: *std.Io.Writer,
) !void {
    const obj = m.archSpecific(kind, arch) orelse return;
    if (obj != .object) return;
    const file_opt = try objectString(allocator, obj, "file");
    defer if (file_opt) |f| allocator.free(f);
    const args_opt = try objectString(allocator, obj, "args");
    defer if (args_opt) |a| allocator.free(a);
    const file = file_opt orelse "";
    const args_str = args_opt orelse "";
    if (file.len > 0 or args_str.len > 0) {
        var fallback_name: []u8 = undefined;
        if (file.len > 0) {
            fallback_name = try allocator.dupe(u8, file);
        } else {
            const urls = try manifest_ext.archList(allocator, m, "url", arch);
            defer manifest_ext.freeStrings(allocator, urls);
            if (urls.len > 0) fallback_name = try manifest_ext.urlFilename(allocator, urls[0]) else fallback_name = try allocator.dupe(u8, "");
        }
        defer allocator.free(fallback_name);
        const prog = try std.fs.path.join(allocator, &[_][]const u8{ dir, fallback_name });
        defer allocator.free(prog);
        if (!utils.pathExists(io, prog)) {
            try console.abort(out, "{s} {s} is missing.", .{ if (std.mem.eql(u8, kind, "uninstaller")) "Uninstaller" else "Installer", prog });
            return error.Abort;
        }
        var subst = try std.mem.replaceOwned(u8, allocator, args_str, "$dir", dir);
        {
            const t2 = try std.mem.replaceOwned(u8, allocator, subst, "$global", if (global) "true" else "false");
            allocator.free(subst);
            subst = t2;
            const t3 = try std.mem.replaceOwned(u8, allocator, subst, "$version", m.str("version") orelse "");
            allocator.free(subst);
            subst = t3;
        }
        defer allocator.free(subst);
        const activity = if (std.mem.eql(u8, kind, "uninstaller")) "Running uninstaller ..." else "Running installer ...";
        try out.print("{s}\r\n", .{activity});
        var ok = false;
        var lower_buf: [16]u8 = undefined;
        const pl = @min(prog.len, lower_buf.len);
        for (prog[prog.len - pl ..], 0..) |c, i| lower_buf[i] = std.ascii.toLower(c);
        if (std.mem.endsWith(u8, lower_buf[0..pl], ".ps1")) {
            const q_prog = try psQuote(allocator, prog);
            defer allocator.free(q_prog);
            const cmd = try std.fmt.allocPrint(allocator, "& {s} {s}", .{ q_prog, subst });
            defer allocator.free(cmd);
            ok = try runPs(allocator, io, cmd);
        } else {
            var argv = std.array_list.Managed([]const u8).init(allocator);
            defer argv.deinit();
            try argv.append(prog);
            var it = std.mem.tokenizeAny(u8, subst, " \t\r\n");
            while (it.next()) |tok| try argv.append(tok);
            const r = try download.runCommand(allocator, io, argv.items);
            defer allocator.free(r.out);
            ok = r.code == 0;
            if (!ok and r.out.len > 0) try out.print("{s}\r\n", .{r.out});
        }
        if (!ok) {
            if (std.mem.eql(u8, kind, "uninstaller")) {
                try console.abort(out, "Uninstallation aborted.", .{});
            } else {
                try console.abort(out, "Installation aborted. You might need to run 'scoop uninstall {s}' before trying again.", .{app});
            }
            return error.Abort;
        }
        if (!objectBool(obj, "keep")) {
            std.Io.Dir.deleteFileAbsolute(io, prog) catch {};
        }
    }
    try runHookScript(allocator, io, m, kind, arch, dir, dir, dir, app, global, out);
}

/// 从 bin 字段拆出条目列表。
fn binItems(allocator: std.mem.Allocator, val: std.json.Value) !std.array_list.Managed(std.json.Value) {
    var items = std.array_list.Managed(std.json.Value).init(allocator);
    switch (val) {
        .string => |s| if (s.len > 0) try items.append(val),
        .array => |arr| {
            for (arr.items) |it| {
                if (it == .string or it == .array) try items.append(it);
            }
        },
        else => {},
    }
    return items;
}

/// 从 bin 条目里取 target/name/arg。
fn parseBinDef(item: std.json.Value) struct { target: []const u8, name: []const u8, arg: []const u8 } {
    var target: []const u8 = "";
    var name: []const u8 = "";
    var arg: []const u8 = "";
    if (item == .array) {
        if (item.array.items.len == 0 or item.array.items[0] != .string) return .{ .target = "", .name = "", .arg = "" };
        target = item.array.items[0].string;
        if (item.array.items.len >= 2 and item.array.items[1] == .string) name = item.array.items[1].string;
        if (item.array.items.len >= 3 and item.array.items[2] == .string) arg = item.array.items[2].string;
    } else if (item == .string) {
        target = item.string;
    }
    if (name.len == 0 and target.len > 0) {
        const base = std.fs.path.basename(target);
        const dot = std.mem.lastIndexOfScalar(u8, base, '.');
        name = if (dot) |d| base[0..d] else base;
    }
    return .{ .target = target, .name = name, .arg = arg };
}

/// 创建 manifest 里的 shims，对齐 create_shims。
pub fn createShims(
    allocator: std.mem.Allocator,
    io: std.Io,
    root: env.Root,
    p: paths_mod.Paths,
    m: manifest.Manifest,
    dir: []const u8,
    global: bool,
    arch: []const u8,
    original_dir: []const u8,
    persist_dir: []const u8,
    out: *std.Io.Writer,
) !void {
    const val = m.archSpecific("bin", arch) orelse return;
    var items = try binItems(allocator, val);
    defer items.deinit();
    for (items.items) |item| {
        const def = parseBinDef(item);
        if (def.target.len == 0) continue;
        const joined = try std.fs.path.join(allocator, &[_][]const u8{ dir, def.target });
        defer allocator.free(joined);
        var bin_owned: ?[]u8 = null;
        defer if (bin_owned) |b| allocator.free(b);
        if (win32.pathExists(joined) and !win32.isDirectory(joined)) {
            bin_owned = try allocator.dupe(u8, joined);
        } else if (win32.pathExists(def.target) and !win32.isDirectory(def.target)) {
            bin_owned = try allocator.dupe(u8, def.target);
        } else {
            if (win32.getProcessEnv(allocator, "PATH")) |po| {
                defer allocator.free(po);
                var pit = std.mem.splitScalar(u8, po, ';');
                while (pit.next()) |seg| {
                    if (seg.len == 0) continue;
                    const cand = try std.fs.path.join(allocator, &[_][]const u8{ seg, def.target });
                    if (win32.pathExists(cand)) {
                        bin_owned = cand;
                        break;
                    }
                    allocator.free(cand);
                }
            }
        }
        if (bin_owned == null) {
            try console.abort(out, "Can't shim '{s}': File doesn't exist.", .{def.target});
            return error.Abort;
        }
        try out.print("Creating shim for '{s}'.\r\n", .{def.name});
        const sub_arg = try shortcuts.substitute(allocator, def.arg, dir, original_dir, persist_dir);
        defer allocator.free(sub_arg);
        try shims.shim(allocator, io, root, p, bin_owned.?, global, def.name, sub_arg, out);
    }
}

/// 删除 manifest 里的 shims，对齐 rm_shims。
pub fn rmShims(
    allocator: std.mem.Allocator,
    io: std.Io,
    p: paths_mod.Paths,
    app: []const u8,
    m: manifest.Manifest,
    global: bool,
    arch: []const u8,
    out: *std.Io.Writer,
) !void {
    const val = m.archSpecific("bin", arch) orelse return;
    var items = try binItems(allocator, val);
    defer items.deinit();
    const shimdir = if (global) p.shims_global else p.shims;
    for (items.items) |item| {
        const def = parseBinDef(item);
        if (def.name.len == 0) continue;
        try shims.rmShim(allocator, io, shimdir, def.name, app, out);
    }
}

/// 序列化 manifest 为 JSON 文本。
fn serializeJson(allocator: std.mem.Allocator, value: std.json.Value) ![]u8 {
    var buf = std.Io.Writer.Allocating.init(allocator);
    defer buf.deinit();
    try std.json.Stringify.value(value, .{}, &buf.writer);
    return allocator.dupe(u8, buf.written());
}

/// 写文本文件（覆盖）。
pub fn writeFileText(io: std.Io, path: []const u8, text: []const u8) !void {
    if (std.fs.path.dirname(path)) |d| fsops.ensureDir(io, d);
    const file = try std.Io.Dir.createFileAbsolute(io, path, .{ .truncate = true });
    defer file.close(io);
    try file.writeStreamingAll(io, text);
}

/// 保存 scoop-manifest.json 与 scoop-install.json。
pub fn saveInstallFiles(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: []const u8,
    m: manifest.Manifest,
    arch: []const u8,
    bucket: ?[]const u8,
    url: ?[]const u8,
) !void {
    const manifest_json = try serializeJson(allocator, m.value);
    defer allocator.free(manifest_json);
    const mpath = try std.fs.path.join(allocator, &[_][]const u8{ dir, "scoop-manifest.json" });
    defer allocator.free(mpath);
    try writeFileText(io, mpath, manifest_json);

    var info = std.Io.Writer.Allocating.init(allocator);
    defer info.deinit();
    try info.writer.writeAll("{\r\n");
    var first = true;
    const json_writer = @import("out/json.zig");
    if (arch.len > 0) {
        try info.writer.writeAll("    \"architecture\": ");
        try json_writer.writeJsonString(&info.writer, arch);
        first = false;
    }
    if (url) |u| {
        if (!first) try info.writer.writeAll(",\r\n");
        try info.writer.writeAll("    \"url\": ");
        try json_writer.writeJsonString(&info.writer, u);
        first = false;
    }
    if (bucket) |b| {
        if (!first) try info.writer.writeAll(",\r\n");
        try info.writer.writeAll("    \"bucket\": ");
        try json_writer.writeJsonString(&info.writer, b);
        first = false;
    }
    try info.writer.writeAll("\r\n}\r\n");
    const ipath = try std.fs.path.join(allocator, &[_][]const u8{ dir, "scoop-install.json" });
    defer allocator.free(ipath);
    try writeFileText(io, ipath, info.written());
}

/// 判断 app 是否装在本地或全局。
fn installedAny(allocator: std.mem.Allocator, io: std.Io, p: paths_mod.Paths, app: []const u8) bool {
    const local_dir = p.appDir(allocator, app, false) catch return false;
    defer allocator.free(local_dir);
    const lc = std.fs.path.join(allocator, &[_][]const u8{ local_dir, "current" }) catch return false;
    defer allocator.free(lc);
    if (utils.pathExists(io, lc)) return true;
    const global_dir = p.appDir(allocator, app, true) catch return false;
    defer allocator.free(global_dir);
    const gc = std.fs.path.join(allocator, &[_][]const u8{ global_dir, "current" }) catch return false;
    defer allocator.free(gc);
    return utils.pathExists(io, gc);
}

/// 打印 suggest 字段里未满足的建议。
fn showSuggestions(
    allocator: std.mem.Allocator,
    io: std.Io,
    p: paths_mod.Paths,
    app: []const u8,
    m: manifest.Manifest,
    out: *std.Io.Writer,
) !void {
    const sug = m.field("suggest") orelse return;
    if (sug != .object) return;
    var it = sug.object.iterator();
    while (it.next()) |entry| {
        const val = entry.value_ptr.*;
        var suggestions = std.array_list.Managed([]const u8).init(allocator);
        defer suggestions.deinit();
        switch (val) {
            .string => |s| try suggestions.append(s),
            .array => |arr| {
                for (arr.items) |x| if (x == .string) try suggestions.append(x.string);
            },
            else => continue,
        }
        var fulfilled = false;
        for (suggestions.items) |s| {
            const parsed_s = @import("buckets.zig").parseApp(s);
            if (installedAny(allocator, io, p, parsed_s.app)) {
                fulfilled = true;
                break;
            }
        }
        if (fulfilled) continue;
        var line = std.Io.Writer.Allocating.init(allocator);
        defer line.deinit();
        try line.writer.print("'{s}' suggests installing '", .{app});
        for (suggestions.items, 0..) |s, i| {
            if (i > 0) try line.writer.writeAll("' or '");
            try line.writer.writeAll(s);
        }
        try line.writer.writeAll("'.");
        try console.writeLine(out, .darkyellow, console.useColor(), line.written());
    }
}

/// 打印安装说明（notes）。
fn showNotes(
    allocator: std.mem.Allocator,
    m: manifest.Manifest,
    dir: []const u8,
    original_dir: []const u8,
    persist_dir: []const u8,
    out: *std.Io.Writer,
) !void {
    const notes = m.str("notes") orelse return;
    const sub = try shortcuts.substitute(allocator, notes, dir, original_dir, persist_dir);
    defer allocator.free(sub);
    try out.writeAll("Notes\r\n-----\r\n");
    try out.writeAll(sub);
    try out.writeAll("\r\n-----\r\n");
}

/// 安装单个 app，对齐 install_app。成功返回 true。
/// test_running_process：检查 app 目录下是否还有进程在运行，对齐 lib/install.ps1。
pub fn testRunningProcess(
    allocator: std.mem.Allocator,
    io: std.Io,
    root: env.Root,
    app_dir: []const u8,
    app: []const u8,
    out: *std.Io.Writer,
) !bool {
    const script =
        "$ErrorActionPreference='SilentlyContinue';" ++
        "$dir=$args[0];" ++
        "$rp=Get-Process | Where-Object { $_.Path -like ($dir + '\\*') } | Out-String;" ++
        "if($rp){ [Console]::Out.Write($rp); exit 3 } else { exit 0 }";
    const res = std.process.run(allocator, io, .{
        .argv = &[_][]const u8{ "powershell.exe", "-NoProfile", "-NonInteractive", "-Command", script, app_dir },
        .cwd = .{ .path = "." },
        .stdout_limit = .limited(1 << 20),
        .stderr_limit = .limited(1 << 16),
        .create_no_window = true,
    }) catch return false;
    defer {
        allocator.free(res.stdout);
        allocator.free(res.stderr);
    }
    if (res.term != .exited or res.term.exited != 3) return false;
    if (env.configGetBool(allocator, root, "ignore_running_processes")) {
        try console.warn(out, "The following instances of \"{s}\" are still running. Scoop is configured to ignore this condition.", .{app});
        try out.writeAll(res.stdout);
        return false;
    }
    try console.err(out, "The following instances of \"{s}\" are still running. Close them and try again.", .{app});
    try out.writeAll(res.stdout);
    return true;
}

pub fn installApp(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const utils.Environ,
    root: env.Root,
    p: paths_mod.Paths,
    app_in: []const u8,
    arch_req: []const u8,
    global: bool,
    use_cache: bool,
    check_hash: bool,
    out: *std.Io.Writer,
) !bool {
    var res = try manifest_lookup.resolve(allocator, io, environ, p, app_in);
    defer res.deinit();
    for (res.warnings.items) |w| try console.warn(out, "{s}", .{w});
    const m_opt = res.manifest;
    if (m_opt == null) {
        if (res.bucket) |b| {
            try console.abort(out, "Couldn't find manifest for '{s}' from '{s}' bucket.", .{ app_in, b });
        } else if (res.url) |u| {
            try console.abort(out, "Couldn't find manifest for '{s}' at '{s}'.", .{ app_in, u });
        } else {
            try console.abort(out, "Couldn't find manifest for '{s}'.", .{app_in});
        }
        return false;
    }
    const m = m_opt.?;
    const app = res.app;
    const version_raw = m.str("version") orelse {
        try console.abort(out, "Manifest doesn't specify a version.", .{});
        return false;
    };
    if (!manifest_ext.testVersionChars(version_raw)) {
        try console.abort(out, "Manifest version '{s}' is invalid.", .{version_raw});
        return false;
    }
    var check_hash_eff = check_hash;
    var version_owned: []u8 = undefined;
    if (std.mem.eql(u8, version_raw, "nightly")) {
        version_owned = try manifest_ext.nightlyVersion(allocator, out, false);
        check_hash_eff = false;
    } else {
        version_owned = try allocator.dupe(u8, version_raw);
    }
    defer allocator.free(version_owned);
    const version = version_owned;

    const arch_opt = try manifest_ext.supportedArchitecture(allocator, m, arch_req);
    if (arch_opt == null) {
        try console.err(out, "'{s}' doesn't support current architecture!", .{app});
        return false;
    }
    const arch = arch_opt.?;

    {
        var line = std.Io.Writer.Allocating.init(allocator);
        defer line.deinit();
        try line.writer.print("Installing '{s}' ({s}) [{s}]", .{ app, version, arch });
        if (res.bucket) |b| {
            try line.writer.print(" from '{s}' bucket", .{b});
        } else if (res.url) |u| {
            try line.writer.print(" from '{s}'", .{u});
        }
        try line.writer.writeAll("\r\n");
        try out.writeAll(line.written());
    }

    const original_dir = try p.versionDir(allocator, app, version, global);
    defer allocator.free(original_dir);
    fsops.ensureDir(io, original_dir);
    const persist_dir = try p.persistDir(allocator, app);
    defer allocator.free(persist_dir);

    if (!use_cache) try console.warn(out, "Cache is being ignored.", .{});
    const cache_dir = try manifest_ext.cacheDir(allocator, root, environ);
    defer allocator.free(cache_dir);
    const urls = try manifest_ext.archList(allocator, m, "url", arch);
    defer manifest_ext.freeStrings(allocator, urls);
    const cookie_val = m.field("cookie");
    const cookie: ?[]const u8 = if (cookie_val) |cv| (if (cv == .string) cv.string else null) else null;
    for (urls) |url| {
        const fname = try manifest_ext.urlFilename(allocator, url);
        defer allocator.free(fname);
        const dest = try std.fs.path.join(allocator, &[_][]const u8{ original_dir, fname });
        defer allocator.free(dest);
        download.cachedDownload(allocator, io, out, cache_dir, app, version, url, dest, cookie, use_cache) catch {
            try console.err(out, "URL {s} is not valid", .{url});
            return false;
        };
        if (check_hash_eff) {
            const h = try download.hashForUrl(allocator, m, url, arch);
            defer if (h) |hh| allocator.free(hh);
            var app_label = std.Io.Writer.Allocating.init(allocator);
            defer app_label.deinit();
            try app_label.writer.print("{s}", .{app});
            if (res.bucket) |b| try app_label.writer.print(" ({s})", .{b});
            const ok = try download.checkHash(allocator, io, out, dest, h, app_label.written(), url);
            if (!ok) {
                const cached = try download.cachePath(allocator, io, cache_dir, app, version, url);
                defer allocator.free(cached);
                std.Io.Dir.deleteFileAbsolute(io, cached) catch {};
                return false;
            }
        }
    }

    try archives.invokeExtraction(allocator, io, environ, root, p, original_dir, m, arch, out);

    runHookScript(allocator, io, m, "pre_install", arch, original_dir, original_dir, persist_dir, app, global, out) catch |err| {
        if (err == error.HookFailed) return false;
        return err;
    };

    invokeInstaller(allocator, io, m, "installer", original_dir, arch, app, global, out) catch |err| {
        if (err == error.Abort) return false;
        return err;
    };

    try env_ops.ensureInstallDirNotInPath(allocator, environ, original_dir, global, out);

    const currentdir = try fsops.linkCurrent(allocator, io, environ, root, original_dir, out);
    defer allocator.free(currentdir);

    try createShims(allocator, io, root, p, m, currentdir, global, arch, original_dir, persist_dir, out);
    try shortcuts.createStartMenuShortcuts(allocator, io, m, currentdir, global, arch, original_dir, persist_dir, out);
    try psmodules.installPsmodule(allocator, io, environ, root, m, currentdir, global, out);
    try env_ops.envAddPath(allocator, io, environ, root, m, currentdir, global, arch, out);
    try env_ops.envSet(allocator, environ, m, global, arch, out);
    try persist.persistData(allocator, io, m, original_dir, persist_dir, out);
    persist.persistPermission(allocator, io, root, m, global);

    runHookScript(allocator, io, m, "post_install", arch, currentdir, original_dir, persist_dir, app, global, out) catch |err| {
        if (err == error.HookFailed) return false;
        return err;
    };

    try saveInstallFiles(allocator, io, original_dir, m, arch, res.bucket, res.url);

    try console.success(out, "'{s}' ({s}) was installed successfully!", .{ app, version });
    try showNotes(allocator, m, currentdir, original_dir, persist_dir, out);
    try showSuggestions(allocator, io, p, app, m, out);
    return true;
}

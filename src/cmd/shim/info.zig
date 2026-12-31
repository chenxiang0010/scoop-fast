//! shim 信息收集，对齐 libexec/scoop-shim.ps1 的 Get-ShimInfo / Get-ShimPath
//! 与 lib/core.ps1 的 get_app_name_from_shim。
const std = @import("std");
const utils = @import("../../utils.zig");
const paths_mod = @import("../../paths.zig");
const json = @import("../../out/json.zig");
const which = @import("../../cmd/which.zig");

/// 一个 shim 的展示信息。
pub const ShimInfo = struct {
    name: []u8,
    path: []u8,
    source: []u8,
    shim_type: []const u8,
    alternatives: ?[]u8,
    is_global: bool,
    is_hidden: bool,

    /// 释放持有的字符串。
    pub fn deinit(self: *ShimInfo, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.path);
        allocator.free(self.source);
        if (self.alternatives) |a| allocator.free(a);
    }
};

/// 去掉最后一个扩展名，对齐 strip_ext。
pub fn stripExt(name: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, name, '.')) |idx| return name[0..idx];
    return name;
}

/// 判断字符串是否以某个字符结束（不区分大小写）。
fn endsWithIgnoreCase(s: []const u8, suffix: []const u8) bool {
    if (s.len < suffix.len) return false;
    return std.ascii.eqlIgnoreCase(s[s.len - suffix.len ..], suffix);
}

/// 读 shim 文件并把行用空格拼起来，对齐 (Get-Content -Encoding UTF8) -join ' '。
fn readShimJoined(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !?[]u8 {
    const content = utils.readFileOwned(allocator, io, path, 1 << 20) catch return null;
    defer allocator.free(content);
    var out = std.array_list.Managed(u8).init(allocator);
    errdefer out.deinit();
    var i: usize = 0;
    while (i < content.len) : (i += 1) {
        const c = content[i];
        if (c == '\r') continue;
        if (c == '\n') {
            try out.append(' ');
        } else {
            try out.append(c);
        }
    }
    return try out.toOwnedSlice();
}

/// 在文件内容里找 <apps_dir>\<app> 或 <apps_dir>/<app>，对齐 get_app_name。
fn captureAppName(allocator: std.mem.Allocator, content: []const u8, apps_dir: []const u8) !?[]u8 {
    if (apps_dir.len == 0) return null;
    if (utils.indexOfIgnoreCase(content, apps_dir)) |idx| {
        const after = idx + apps_dir.len;
        if (after < content.len and (content[after] == '\\' or content[after] == '/')) {
            const start = after + 1;
            var end = start;
            while (end < content.len and content[end] != '\\' and content[end] != '/') : (end += 1) {}
            if (end > start) {
                const name = try allocator.alloc(u8, end - start);
                for (content[start..end], 0..) |c, k| name[k] = std.ascii.toLower(c);
                return name;
            }
        }
    }
    return null;
}

/// 从 shim 文件内容推导来源 app 名，对齐 get_app_name_from_shim。
fn appNameFromShim(allocator: std.mem.Allocator, io: std.Io, p: paths_mod.Paths, shim_path: []const u8) ![]u8 {
    const joined = (try readShimJoined(allocator, io, shim_path)) orelse return try allocator.dupe(u8, "External");
    defer allocator.free(joined);
    if (utils.pathExists(io, p.apps)) {
        if (try captureAppName(allocator, joined, p.apps)) |n| return n;
    }
    if (utils.pathExists(io, p.apps_global)) {
        if (try captureAppName(allocator, joined, p.apps_global)) |n| return n;
    }
    return try allocator.dupe(u8, "External");
}

/// 取 Alternatives 字段：<shim>.* 里除去 .shim/.cmd/.ps1 的扩展名，和 Source 拼起来。
fn findAlternatives(allocator: std.mem.Allocator, io: std.Io, shim_path: []const u8, source: []const u8) !?[]u8 {
    const dir_path = std.fs.path.dirname(shim_path) orelse return null;
    const base = std.fs.path.basename(shim_path);
    const prefix = try std.fmt.allocPrint(allocator, "{s}.", .{base});
    defer allocator.free(prefix);
    var dir = std.Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true }) catch return null;
    defer dir.close(io);
    var names = std.array_list.Managed([]u8).init(allocator);
    defer {
        for (names.items) |n| allocator.free(n);
        names.deinit();
    }
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .file) continue;
        if (!std.ascii.startsWithIgnoreCase(entry.name, prefix)) continue;
        if (endsWithIgnoreCase(entry.name, ".shim") or endsWithIgnoreCase(entry.name, ".cmd") or endsWithIgnoreCase(entry.name, ".ps1")) continue;
        try names.append(try allocator.dupe(u8, entry.name));
    }
    if (names.items.len == 0) return null;
    std.mem.sort([]u8, names.items, {}, struct {
        fn less(_: void, a: []u8, b: []u8) bool {
            return std.ascii.lessThanIgnoreCase(a, b);
        }
    }.less);
    var exts = std.array_list.Managed([]const u8).init(allocator);
    defer exts.deinit();
    for (names.items) |n| {
        const dot = std.mem.lastIndexOfScalar(u8, n, '.') orelse continue;
        const ext = n[dot + 1 ..];
        var dup = false;
        for (exts.items) |e| {
            if (std.ascii.eqlIgnoreCase(e, ext)) {
                dup = true;
                break;
            }
        }
        if (!dup) try exts.append(ext);
    }
    var buf = std.array_list.Managed(u8).init(allocator);
    errdefer buf.deinit();
    try buf.appendSlice(source);
    for (exts.items) |e| {
        try buf.append(' ');
        try buf.appendSlice(e);
    }
    return try buf.toOwnedSlice();
}

/// 收集一个 shim 文件的完整信息，对齐 Get-ShimInfo。
pub fn inspect(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const utils.Environ,
    p: paths_mod.Paths,
    shim_path: []const u8,
    global_dir: []const u8,
) !ShimInfo {
    const base = std.fs.path.basename(shim_path);
    const name = try allocator.dupe(u8, stripExt(base));
    errdefer allocator.free(name);
    // Path：把结尾的 shim 换成 exe（-replace 'shim$','exe'，大小写不敏感）
    const path_prop = if (endsWithIgnoreCase(shim_path, "shim"))
        try std.fmt.allocPrint(allocator, "{s}exe", .{shim_path[0 .. shim_path.len - 4]})
    else
        try allocator.dupe(u8, shim_path);
    errdefer allocator.free(path_prop);
    const source = try appNameFromShim(allocator, io, p, shim_path);
    errdefer allocator.free(source);
    const alternatives = try findAlternatives(allocator, io, shim_path, source);
    // PowerShell 内建别名会抢在 PATH 可执行文件之前被 Get-Command 命中，
    // 这类别名没有 Path，于是 (Get-Command X).Path -eq X.exe 永远为假，IsHidden 为真。
    const is_hidden = blk: {
        if (isPowerShellAlias(name)) break :blk true;
        const resolved = try which.resolveCommand(allocator, io, environ, name);
        defer if (resolved) |r| allocator.free(r);
        if (resolved) |r| break :blk !std.ascii.eqlIgnoreCase(r, path_prop);
        break :blk true;
    };
    return .{
        .name = name,
        .path = path_prop,
        .source = source,
        .shim_type = if (endsWithIgnoreCase(base, ".ps1")) "ExternalScript" else "Application",
        .alternatives = alternatives,
        .is_global = std.ascii.startsWithIgnoreCase(shim_path, global_dir),
        .is_hidden = is_hidden,
    };
}

/// 把 ShimInfo 写成 JSON 对象（字段顺序与原生 Ordered 哈希表一致）。
pub fn writeJson(w: *std.Io.Writer, info: ShimInfo) !void {
    try w.writeAll("{\"Name\":");
    try json.writeJsonString(w, info.name);
    try w.writeAll(",\"Path\":");
    try json.writeJsonString(w, info.path);
    try w.writeAll(",\"Source\":");
    try json.writeJsonString(w, info.source);
    try w.writeAll(",\"Type\":");
    try json.writeJsonString(w, info.shim_type);
    if (info.alternatives) |a| {
        try w.writeAll(",\"Alternatives\":");
        try json.writeJsonString(w, a);
    }
    try w.writeAll(",\"IsGlobal\":");
    try w.writeAll(if (info.is_global) "true" else "false");
    try w.writeAll(",\"IsHidden\":");
    try w.writeAll(if (info.is_hidden) "true" else "false");
    try w.writeByte('}');
}

/// 在本地（或全局）shim 目录找 shim 文件：先 .shim 再 .ps1，对齐 Get-ShimPath。
pub fn findShimPath(allocator: std.mem.Allocator, io: std.Io, dir: []const u8, name: []const u8) !?[]u8 {
    const exts = [_][]const u8{ ".shim", ".ps1" };
    for (exts) |ext| {
        const full = try std.fmt.allocPrint(allocator, "{s}\\{s}{s}", .{ dir, name, ext });
        if (utils.pathExists(io, full)) return full;
        allocator.free(full);
    }
    return null;
}

/// PowerShell 5.1 内建别名（小写，来自 Get-Alias 实测）。Get-Command 会先命中它们。
const ps_aliases = [_][]const u8{
    "%",       "?",    "ac",    "asnp",  "cat",  "cd",      "cfs",     "chdir",   "clc",  "clear",  "clhy",
    "cli",     "clp",  "cls",   "clv",   "cnsn", "compare", "copy",    "cp",      "cpi",  "cpp",    "curl",
    "cvpa",    "dbp",  "del",   "diff",  "dir",  "dnsn",    "ebp",     "echo",    "epal", "epcsv",  "epsn",
    "erase",   "etsn", "exsn",  "fc",    "fhx",  "fl",      "foreach", "ft",      "fw",   "gal",    "gbp",
    "gc",      "gci",  "gcm",   "gcs",   "gdr",  "ghy",     "gi",      "gjb",     "gl",   "gm",     "gmo",
    "gp",      "gps",  "gpv",   "group", "gsn",  "gsnp",    "gsv",     "gu",      "gv",   "gwmi",   "h",
    "history", "icm",  "iex",   "ihy",   "ii",   "ipal",    "ipcsv",   "ipmo",    "ipsn", "irm",    "ise",
    "iwmi",    "iwr",  "kill",  "lp",    "ls",   "man",     "md",      "measure", "mi",   "mount",  "move",
    "mp",      "mv",   "nal",   "ndr",   "ni",   "nmo",     "npssc",   "nsn",     "nv",   "ogv",    "oh",
    "popd",    "ps",   "pushd", "pwd",   "r",    "rbp",     "rcjb",    "rcsn",    "rd",   "rdr",    "ren",
    "ri",      "rjb",  "rm",    "rmdir", "rmo",  "rni",     "rnp",     "rp",      "rsn",  "rsnp",   "rujb",
    "rv",      "rvpa", "rwmi",  "sajb",  "sal",  "saps",    "sasv",    "sbp",     "sc",   "select", "set",
    "shcm",    "si",   "sl",    "sleep", "sls",  "sort",    "sp",      "spjb",    "spps", "spsv",   "start",
    "sujb",    "sv",   "swmi",  "tee",   "trcm", "type",    "wget",    "where",   "wjb",  "write",
};

/// 判断名字是否是 PowerShell 内建别名（忽略大小写）。
fn isPowerShellAlias(name: []const u8) bool {
    for (ps_aliases) |a| {
        if (std.ascii.eqlIgnoreCase(a, name)) return true;
    }
    return false;
}

//! scoop shim 的 Zig 实现（覆盖只读的 list / info）。
const std = @import("std");
const utils = @import("../../utils.zig");
const env = @import("../../env.zig");
const paths_mod = @import("../../paths.zig");
const json = @import("../../out/json.zig");
const regex = @import("../../regex.zig");
const info_mod = @import("info.zig");

/// 参数解析结果。
const Parsed = struct {
    global: bool = false,
    positions: []const []const u8,
};

/// 解析 -g/--global 与普通参数；其余选项返回 null 交给原生报错。
fn parseArgs(allocator: std.mem.Allocator, args: []const []const u8) !?Parsed {
    var list = std.array_list.Managed([]const u8).init(allocator);
    defer list.deinit();
    var global = false;
    for (args) |a| {
        if (std.mem.eql(u8, a, "-g") or std.mem.eql(u8, a, "--global")) {
            global = true;
        } else if (a.len > 0 and a[0] == '-') {
            return null;
        } else {
            try list.append(a);
        }
    }
    return .{ .global = global, .positions = try list.toOwnedSlice() };
}

/// 路径排序比较（忽略大小写）。
fn pathLess(_: void, a: []const u8, b: []const u8) bool {
    return std.ascii.lessThanIgnoreCase(a, b);
}

/// 递归收集目录下的 *.shim 与 *.ps1，对齐 Get-ChildItem -Recurse -Include。
fn collectShimFiles(allocator: std.mem.Allocator, io: std.Io, dir_path: []const u8, out: *std.array_list.Managed([]u8)) !void {
    var dir = std.Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var subdirs = std.array_list.Managed([]const u8).init(allocator);
    defer {
        for (subdirs.items) |s| allocator.free(s);
        subdirs.deinit();
    }
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        switch (entry.kind) {
            .file => {
                if (std.ascii.endsWithIgnoreCase(entry.name, ".shim") or std.ascii.endsWithIgnoreCase(entry.name, ".ps1")) {
                    try out.append(try std.fs.path.join(allocator, &[_][]const u8{ dir_path, entry.name }));
                }
            },
            .directory => {
                const sub = try std.fs.path.join(allocator, &[_][]const u8{ dir_path, entry.name });
                try subdirs.append(sub);
            },
            else => {},
        }
    }
    for (subdirs.items) |sd| try collectShimFiles(allocator, io, sd, out);
}

/// shim list 实现。
fn listCmd(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const utils.Environ,
    p: paths_mod.Paths,
    global: bool,
    positions: []const []const u8,
    out: *std.Io.Writer,
) !u8 {
    // 去掉字面量 '*'，并校验/合并正则
    var patterns = std.array_list.Managed([]const u8).init(allocator);
    defer patterns.deinit();
    for (positions) |a| {
        if (std.mem.eql(u8, a, "*")) continue;
        if (regex.compile(allocator, a)) |pat_const| {
            var pat = pat_const;
            pat.deinit();
        } else |_| {
            try json.writeFailure(out, "invalid pattern");
            return 0;
        }
        try patterns.append(a);
    }
    const joined = if (patterns.items.len > 0) try std.mem.join(allocator, "|", patterns.items) else null;
    defer if (joined) |j| allocator.free(j);
    var pat_opt: ?regex.Pattern = null;
    defer if (pat_opt) |*pt| pt.deinit();
    if (joined) |j| {
        pat_opt = regex.compile(allocator, j) catch {
            try json.writeFailure(out, "invalid pattern");
            return 0;
        };
    }
    var paths = std.array_list.Managed([]u8).init(allocator);
    defer {
        for (paths.items) |item| allocator.free(item);
        paths.deinit();
    }
    if (!global and utils.pathExists(io, p.shims)) {
        try collectShimFiles(allocator, io, p.shims, &paths);
    }
    if (utils.pathExists(io, p.shims_global)) {
        try collectShimFiles(allocator, io, p.shims_global, &paths);
    }
    std.mem.sort([]u8, paths.items, {}, pathLess);
    var buf = std.Io.Writer.Allocating.init(allocator);
    defer buf.deinit();
    const w = &buf.writer;
    try w.writeByte('[');
    var count: usize = 0;
    for (paths.items) |path| {
        const base = std.fs.path.basename(path);
        const base_name = info_mod.stripExt(base);
        if (pat_opt) |pat| {
            if (!pat.match(base_name)) continue;
        }
        var info = try info_mod.inspect(allocator, io, environ, p, path, p.shims_global);
        defer info.deinit(allocator);
        if (count > 0) try w.writeByte(',');
        try info_mod.writeJson(w, info);
        count += 1;
    }
    try w.writeByte(']');
    try json.writeSuccess(out, "ScoopShims", &.{}, buf.written());
    return 0;
}

/// shim info 实现。
fn infoCmd(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const utils.Environ,
    p: paths_mod.Paths,
    global: bool,
    positions: []const []const u8,
    out: *std.Io.Writer,
) !u8 {
    if (positions.len == 0) {
        try json.writeFailure(out, "<shim_name> missing");
        return 0;
    }
    const name = positions[0];
    const dir = if (global) p.shims_global else p.shims;
    const found = try info_mod.findShimPath(allocator, io, dir, name);
    if (found == null) {
        // 找不到（或不匹配）时交给原生输出错误与退出码
        try json.writeFailure(out, "shim not found");
        return 0;
    }
    defer allocator.free(found.?);
    var info = try info_mod.inspect(allocator, io, environ, p, found.?, p.shims_global);
    defer info.deinit(allocator);
    var buf = std.Io.Writer.Allocating.init(allocator);
    defer buf.deinit();
    const w = &buf.writer;
    try w.writeByte('[');
    try info_mod.writeJson(w, info);
    try w.writeByte(']');
    try json.writeSuccess(out, null, &.{}, buf.written());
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
    if (rest.len == 0) {
        try json.writeFailure(out, "subcommand missing");
        return 0;
    }
    const sub = rest[0];
    const is_direct = std.ascii.eqlIgnoreCase(sub, "add") or std.ascii.eqlIgnoreCase(sub, "rm") or std.ascii.eqlIgnoreCase(sub, "alter");
    if (!is_direct and !std.ascii.eqlIgnoreCase(sub, "list") and !std.ascii.eqlIgnoreCase(sub, "info")) {
        try json.writeFailure(out, "shim subcommand not implemented");
        return 0;
    }
    const debug = utils.DebugLogger.init(io, false);
    var root = try env.resolveRoot(allocator, io, environ, debug);
    defer root.deinit();
    var p = try paths_mod.Paths.init(allocator, root);
    defer p.deinit();
    if (is_direct) {
        const console = @import("../../console.zig");
        const parsed_res = try @import("parse.zig").parse(allocator, rest[1..]);
        const parsed = switch (parsed_res) {
            .ok => |ok| ok,
            .err => |msg| {
                try console.err(out, "scoop shim: {s}", .{msg});
                return 1;
            },
        };
        defer allocator.free(parsed.positions);
        if (parsed.positions.len == 0) {
            try console.err(out, "<shim_name> must be specified for subcommand '{s}'", .{sub});
            try out.writeAll("Usage: scoop shim <subcommand> [<shim_name>...] [options] [other_args]\r\n");
            return 1;
        }
        if (std.ascii.eqlIgnoreCase(sub, "add")) return @import("add.zig").run(allocator, io, environ, root, p, parsed.global, parsed.positions, out);
        if (std.ascii.eqlIgnoreCase(sub, "rm")) return @import("rm.zig").run(allocator, io, p, parsed.global, parsed.positions, out);
        return @import("alter.zig").run(allocator, io, environ, p, parsed.global, parsed.positions, out);
    }
    const parsed = (try parseArgs(allocator, rest[1..])) orelse {
        try json.writeFailure(out, "invalid option");
        return 0;
    };
    defer allocator.free(parsed.positions);
    if (std.ascii.eqlIgnoreCase(sub, "list")) return listCmd(allocator, io, environ, p, parsed.global, parsed.positions, out);
    return infoCmd(allocator, io, environ, p, parsed.global, parsed.positions, out);
}

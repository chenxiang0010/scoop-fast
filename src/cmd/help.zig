//! scoop help：列出命令或显示单个命令的帮助（对齐 libexec/scoop-help.ps1 + lib/help.ps1）。
const std = @import("std");
const utils = @import("../utils.zig");
const env = @import("../env.zig");
const paths_mod = @import("../paths.zig");
const json = @import("../out/json.zig");
const console = @import("../console.zig");

/// 一个命令条目的信息。
const Entry = struct {
    name: []u8,
    summary: ?[]u8,
    path: []u8,
};

/// 释放条目列表。
fn freeEntries(allocator: std.mem.Allocator, list: *std.array_list.Managed(Entry)) void {
    for (list.items) |e| {
        allocator.free(e.name);
        if (e.summary) |s| allocator.free(s);
        allocator.free(e.path);
    }
    list.deinit();
}

/// 文件名排序（忽略大小写），对齐 Get-ChildItem 的默认排序。
fn nameLess(_: void, a: Entry, b: Entry) bool {
    const min = @min(a.name.len, b.name.len);
    for (0..min) |i| {
        const ca = std.ascii.toLower(a.name[i]);
        const cb = std.ascii.toLower(b.name[i]);
        if (ca != cb) return ca < cb;
    }
    return a.name.len < b.name.len;
}

/// 从文件内容里按正则语义找第一个 Summary/Usage 行。
fn findTaggedLine(allocator: std.mem.Allocator, content: []const u8, comptime tag: []const u8) !?[]u8 {
    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len < tag.len) continue;
        if (!std.ascii.eqlIgnoreCase(line[0..tag.len], tag)) continue;
        return try allocator.dupe(u8, line[tag.len..]);
    }
    return null;
}

/// 收集 libexec 与 shims 下的 scoop-*.ps1 命令文件。
fn collectCommands(
    allocator: std.mem.Allocator,
    io: std.Io,
    root_home: []const u8,
    shims_dir: []const u8,
) !std.array_list.Managed(Entry) {
    var list = std.array_list.Managed(Entry).init(allocator);
    const libexec = try std.fs.path.join(allocator, &[_][]const u8{ root_home, "apps", "scoop", "current", "libexec" });
    defer allocator.free(libexec);
    for ([_][]const u8{ libexec, shims_dir }) |dir_path| {
        const start: usize = list.items.len;
        var dir = std.Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true }) catch continue;
        defer dir.close(io);
        var it = dir.iterate();
        while (it.next(io) catch null) |entry| {
            if (entry.kind != .file) continue;
            if (entry.name.len < 11) continue;
            if (!std.ascii.startsWithIgnoreCase(entry.name, "scoop-")) continue;
            if (!std.ascii.endsWithIgnoreCase(entry.name, ".ps1")) continue;
            const cmd_name = try allocator.dupe(u8, entry.name["scoop-".len .. entry.name.len - 4]);
            const full = try std.fs.path.join(allocator, &[_][]const u8{ dir_path, entry.name });
            var summary: ?[]u8 = null;
            if (utils.readFileOwned(allocator, io, full, 1 << 20)) |content| {
                defer allocator.free(content);
                summary = try findTaggedLine(allocator, content, "# Summary: ");
            } else |_| {}
            try list.append(.{ .name = cmd_name, .summary = summary, .path = full });
        }
        const slice = list.items[start..];
        std.mem.sort(Entry, slice, {}, nameLess);
    }
    return list;
}

/// 取某个文件的帮助文本：对齐 scoop_help 的块提取与去前缀。
fn extractHelp(allocator: std.mem.Allocator, content: []const u8) !?[]u8 {
    var out = std.array_list.Managed(u8).init(allocator);
    errdefer out.deinit();
    var started = false;
    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (!started) {
            if (line.len >= 8 and std.ascii.eqlIgnoreCase(line[0..8], "# Help: ")) {
                started = true;
                try out.appendSlice(line[8..]);
            } else if (std.ascii.eqlIgnoreCase(line, "# Help:")) {
                started = true;
            } else continue;
            continue;
        }
        // 块内只接受以 # 开头的行；遇到空行或非注释行结束
        if (line.len == 0 or line[0] != '#') break;
        try out.append('\n');
        if (line.len > 2 and line[1] == ' ') {
            try out.appendSlice(line[2..]);
        } else if (line.len > 1) {
            try out.appendSlice(line[1..]);
        }
    }
    if (!started) {
        out.deinit();
        return null;
    }
    return try out.toOwnedSlice();
}

/// 主入口。
pub fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const utils.Environ,
    rest: []const []const u8,
    out: *std.Io.Writer,
) !u8 {
    const debug = utils.DebugLogger.init(io, false);
    var root = try env.resolveRoot(allocator, io, environ, debug);
    defer root.deinit();
    var p = try paths_mod.Paths.init(allocator, root);
    defer p.deinit();
    var entries = try collectCommands(allocator, io, root.home, p.shims);
    defer freeEntries(allocator, &entries);

    const cmd_arg: ?[]const u8 = if (rest.len > 0 and rest[0].len > 0) rest[0] else null;
    if (cmd_arg == null) {
        var buf = std.Io.Writer.Allocating.init(allocator);
        defer buf.deinit();
        const w = &buf.writer;
        try w.writeByte('[');
        for (entries.items, 0..) |e, i| {
            if (i > 0) try w.writeByte(',');
            try w.writeAll("{\"Command\":");
            try json.writeJsonString(w, e.name);
            try w.writeAll(",\"Summary\":");
            if (e.summary) |s| try json.writeJsonString(w, s) else try w.writeAll("null");
            try w.writeByte('}');
        }
        try w.writeByte(']');
        // 原生字符串里内嵌 CRLF，导致每行之间多一个空行
        const preamble = [_]json.PreambleLine{
            .{ .text = "Usage: scoop <command> [<args>]", .color = .none },
            .{ .text = "", .color = .none },
            .{ .text = "Available commands are listed below.", .color = .none },
            .{ .text = "", .color = .none },
            .{ .text = "Type 'scoop help <command>' to get more help for a specific command.", .color = .none },
        };
        try json.writeSuccess(out, null, &preamble, buf.written());
        return 0;
    }

    const cmd = cmd_arg.?;
    var found: ?Entry = null;
    for (entries.items) |e| {
        if (std.ascii.eqlIgnoreCase(e.name, cmd)) {
            found = e;
            break;
        }
    }
    const entry = found orelse {
        try console.err(out, "scoop help: no such command '{s}'", .{cmd});
        return 1;
    };
    const content = utils.readFileOwned(allocator, io, entry.path, 1 << 20) catch {
        try console.err(out, "scoop help: no such command '{s}'", .{cmd});
        return 1;
    };
    defer allocator.free(content);
    const usage = try findTaggedLine(allocator, content, "# Usage: ");
    defer if (usage) |u| allocator.free(u);
    const help_text = try extractHelp(allocator, content);
    defer if (help_text) |t| allocator.free(t);
    var buf = std.Io.Writer.Allocating.init(allocator);
    defer buf.deinit();
    const w = &buf.writer;
    if (usage) |u| try w.print("Usage: {s}\n\n", .{u});
    if (help_text) |t| try w.writeAll(t);
    try json.writeText(out, buf.written());
    return 0;
}

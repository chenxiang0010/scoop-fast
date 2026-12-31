//! scoop alias 的 Zig 实现。
//!
//! 对齐 libexec/scoop-alias.ps1 + lib/commands.ps1 的 list_aliases / add_alias / rm_alias。
const std = @import("std");
const utils = @import("../utils.zig");
const env = @import("../env.zig");
const paths_mod = @import("../paths.zig");
const json = @import("../out/json.zig");
const config_store = @import("../config_store.zig");

/// 命令解析结果：positions 是去掉 -v/--verbose 后的普通参数。
const Parsed = struct {
    verbose: bool = false,
    positions: []const []const u8,
};

/// 解析 getopt：只识别 -v/--verbose，其余以 - 开头的参数视为错误返回 null。
fn parseArgs(allocator: std.mem.Allocator, args: []const []const u8) !?Parsed {
    var list = std.array_list.Managed([]const u8).init(allocator);
    defer list.deinit();
    var verbose = false;
    for (args) |a| {
        if (std.mem.eql(u8, a, "-v") or std.mem.eql(u8, a, "--verbose")) {
            verbose = true;
        } else if (a.len > 0 and a[0] == '-') {
            return null;
        } else {
            try list.append(a);
        }
    }
    return .{ .verbose = verbose, .positions = try list.toOwnedSlice() };
}

/// 从配置里取 alias 对象；没有则返回 null。
fn findAliases(cfg: *std.json.ObjectMap) ?*std.json.ObjectMap {
    const v = config_store.getIgnoreCase(cfg.*, "alias") orelse return null;
    if (v.* != .object) return null;
    return &v.object;
}

/// 保证配置里有 alias 对象，没有就新建并挂到配置上。
fn ensureAliases(cfg: *std.json.ObjectMap, allocator: std.mem.Allocator) !*std.json.ObjectMap {
    if (findAliases(cfg)) |a| return a;
    const map: std.json.ObjectMap = .{};
    try cfg.put(allocator, "alias", .{ .object = map });
    return &config_store.getIgnoreCase(cfg.*, "alias").?.object;
}

/// 截掉字符串末尾的回车符。
fn trimCr(s: []const u8) []const u8 {
    return std.mem.trimEnd(u8, s, "\r");
}

/// 读取别名脚本：Command 取第二行起各行的 trim 后用空格拼接；Summary 取 # Summary: 行。
fn readAliasScript(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !struct { command: []u8, summary: ?[]u8 } {
    const content = utils.readFileOwned(allocator, io, path, 1 << 20) catch return .{ .command = try allocator.dupe(u8, ""), .summary = null };
    defer allocator.free(content);
    var lines = std.array_list.Managed([]const u8).init(allocator);
    defer lines.deinit();
    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |raw| try lines.append(trimCr(raw));
    var summary: ?[]u8 = null;
    if (lines.items.len > 0) {
        const first = std.mem.trim(u8, lines.items[0], " \t\r");
        if (std.mem.startsWith(u8, first, "# Summary:")) {
            summary = try allocator.dupe(u8, std.mem.trim(u8, first["# Summary:".len..], " \t\r"));
        }
    }
    var cmd_buf = std.array_list.Managed(u8).init(allocator);
    defer cmd_buf.deinit();
    var i: usize = 1;
    while (i < lines.items.len) : (i += 1) {
        const trimmed = std.mem.trim(u8, lines.items[i], " \t\r");
        if (trimmed.len == 0 and i + 1 == lines.items.len) continue;
        if (cmd_buf.items.len > 0) try cmd_buf.append(' ');
        try cmd_buf.appendSlice(trimmed);
    }
    return .{ .command = try allocator.dupe(u8, cmd_buf.items), .summary = summary };
}

/// 名字比较（忽略大小写）。
fn nameLess(_: void, a: []const u8, b: []const u8) bool {
    const min = @min(a.len, b.len);
    for (0..min) |i| {
        const ca = std.ascii.toLower(a[i]);
        const cb = std.ascii.toLower(b[i]);
        if (ca != cb) return ca < cb;
    }
    return a.len < b.len;
}

/// alias list 实现。
fn listCmd(allocator: std.mem.Allocator, io: std.Io, p: paths_mod.Paths, verbose: bool, out: *std.Io.Writer) !u8 {
    var loaded = try config_store.load(allocator, io, p.root.config_path);
    defer if (loaded) |*pr| pr.deinit();
    var names = std.array_list.Managed([]const u8).init(allocator);
    defer {
        for (names.items) |n| allocator.free(n);
        names.deinit();
    }
    if (loaded) |*pr| {
        if (pr.value == .object) {
            if (findAliases(&pr.value.object)) |aliases| {
                var it = aliases.iterator();
                while (it.next()) |entry| {
                    if (entry.key_ptr.*.len > 0) try names.append(try allocator.dupe(u8, entry.key_ptr.*));
                }
            }
        }
    }
    if (names.items.len == 0) {
        try json.writeSuccess(out, null, &[_]json.PreambleLine{.{ .text = "INFO  No alias found.", .color = .darkgray }}, "[]");
        return 0;
    }
    std.mem.sort([]const u8, names.items, {}, nameLess);
    var buf = std.Io.Writer.Allocating.init(allocator);
    defer buf.deinit();
    const w = &buf.writer;
    try w.writeByte('[');
    for (names.items, 0..) |name, idx| {
        if (idx > 0) try w.writeByte(',');
        try w.writeAll("{\"Name\":");
        try json.writeJsonString(w, name);
        const script = try std.fmt.allocPrint(allocator, "{s}\\scoop-{s}.ps1", .{ p.shims, name });
        defer allocator.free(script);
        if (!utils.pathExists(io, script)) {
            try w.writeAll(",\"Command\":\"<BROKEN>\"");
            if (verbose) try w.writeAll(",\"Summary\":null");
            try w.writeByte('}');
            continue;
        }
        const info = try readAliasScript(allocator, io, script);
        defer {
            allocator.free(info.command);
            if (info.summary) |s| allocator.free(s);
        }
        try w.writeAll(",\"Command\":");
        try json.writeJsonString(w, info.command);
        if (verbose) {
            try w.writeAll(",\"Summary\":");
            if (info.summary) |s| try json.writeJsonString(w, s) else try w.writeAll("null");
        }
        try w.writeByte('}');
    }
    try w.writeByte(']');
    try json.writeSuccess(out, null, &.{}, buf.written());
    return 0;
}

/// 取可修改的配置对象；配置文件不存在时用新对象。
fn prepareConfig(allocator: std.mem.Allocator, loaded: ?*std.json.Parsed(std.json.Value), owned: *std.json.ObjectMap) !*std.json.ObjectMap {
    _ = allocator;
    if (loaded) |pr| {
        if (pr.value != .object) return error.NotObject;
        return &pr.value.object;
    }
    owned.* = .{};
    return owned;
}

/// alias add 实现。
fn addCmd(allocator: std.mem.Allocator, io: std.Io, p: paths_mod.Paths, positions: []const []const u8, out: *std.Io.Writer) !u8 {
    if (positions.len < 2) {
        try json.writeFailure(out, "<name> and <command> must be specified");
        return 0;
    }
    const name = positions[0];
    const command = positions[1];
    const description = if (positions.len > 2) positions[2] else "";
    var loaded = try config_store.load(allocator, io, p.root.config_path);
    defer if (loaded) |*pr| pr.deinit();
    var owned: std.json.ObjectMap = undefined;
    const cfg = prepareConfig(allocator, if (loaded) |*pr| pr else null, &owned) catch {
        try json.writeFailure(out, "config is not an object");
        return 0;
    };
    if (findAliases(cfg)) |aliases| {
        if (config_store.getIgnoreCase(aliases.*, name)) |v| {
            if (v.* != .null) {
                try json.writeFailure(out, "alias already exists");
                return 0;
            }
        }
    }
    const script_name = try std.fmt.allocPrint(allocator, "scoop-{s}", .{name});
    defer allocator.free(script_name);
    const script_path = try std.fmt.allocPrint(allocator, "{s}\\scoop-{s}.ps1", .{ p.shims, name });
    defer allocator.free(script_path);
    if (utils.pathExists(io, script_path)) {
        try json.writeFailure(out, "alias script already exists");
        return 0;
    }
    const content = try std.fmt.allocPrint(allocator, "# Summary: {s}\n{s}\r\n", .{ description, command });
    defer allocator.free(content);
    config_store.writeFileAbsolute(io, script_path, content) catch {
        try json.writeFailure(out, "failed to write alias script");
        return 0;
    };
    const aliases = try ensureAliases(cfg, allocator);
    try aliases.put(allocator, try allocator.dupe(u8, name), .{ .string = try allocator.dupe(u8, script_name) });
    const root_val: std.json.Value = .{ .object = cfg.* };
    try config_store.save(allocator, io, p.root.config_path, root_val);
    try json.writeSuccess(out, null, &.{}, "[]");
    return 0;
}

/// alias rm 实现。
fn rmCmd(allocator: std.mem.Allocator, io: std.Io, p: paths_mod.Paths, positions: []const []const u8, out: *std.Io.Writer) !u8 {
    if (positions.len == 0) {
        try json.writeFailure(out, "<name> must be specified");
        return 0;
    }
    const name = positions[0];
    var loaded = try config_store.load(allocator, io, p.root.config_path);
    defer if (loaded) |*pr| pr.deinit();
    var owned: std.json.ObjectMap = undefined;
    const cfg = prepareConfig(allocator, if (loaded) |*pr| pr else null, &owned) catch {
        try json.writeFailure(out, "config is not an object");
        return 0;
    };
    const aliases = findAliases(cfg) orelse {
        try json.writeFailure(out, "alias doesn't exist");
        return 0;
    };
    const real_key = config_store.findKeyIgnoreCase(aliases.*, name) orelse {
        try json.writeFailure(out, "alias doesn't exist");
        return 0;
    };
    const msg = try std.fmt.allocPrint(allocator, "INFO  Removing alias '{s}'...", .{name});
    defer allocator.free(msg);
    const script_path = try std.fmt.allocPrint(allocator, "{s}\\scoop-{s}.ps1", .{ p.shims, name });
    defer allocator.free(script_path);
    if (utils.pathExists(io, script_path)) {
        std.Io.Dir.deleteFileAbsolute(io, script_path) catch {};
    }
    _ = aliases.orderedRemove(real_key);
    const root_val: std.json.Value = .{ .object = cfg.* };
    try config_store.save(allocator, io, p.root.config_path, root_val);
    try json.writeSuccess(out, null, &[_]json.PreambleLine{.{ .text = msg, .color = .darkgray }}, "[]");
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
    if (!std.ascii.eqlIgnoreCase(sub, "list") and !std.ascii.eqlIgnoreCase(sub, "add") and !std.ascii.eqlIgnoreCase(sub, "rm")) {
        try json.writeFailure(out, "alias subcommand not implemented");
        return 0;
    }
    const parsed = (try parseArgs(allocator, rest[1..])) orelse {
        try json.writeFailure(out, "invalid option");
        return 0;
    };
    defer allocator.free(parsed.positions);
    const debug = utils.DebugLogger.init(io, false);
    var root = try env.resolveRoot(allocator, io, environ, debug);
    defer root.deinit();
    var p = try paths_mod.Paths.init(allocator, root);
    defer p.deinit();
    if (std.ascii.eqlIgnoreCase(sub, "list")) return listCmd(allocator, io, p, parsed.verbose, out);
    if (std.ascii.eqlIgnoreCase(sub, "add")) return addCmd(allocator, io, p, parsed.positions, out);
    return rmCmd(allocator, io, p, parsed.positions, out);
}

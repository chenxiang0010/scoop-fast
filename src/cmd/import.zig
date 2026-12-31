//! scoop import，对齐 libexec/scoop-import.ps1。
const std = @import("std");
const utils = @import("../utils.zig");
const env = @import("../env.zig");
const paths_mod = @import("../paths.zig");
const console = @import("../console.zig");
const download = @import("../download.zig");
const arch_mod = @import("../arch.zig");
const win32 = @import("../win32.zig");
const bucket_add = @import("bucket/add.zig");
const config_cmd = @import("config.zig");
const install_cmd = @import("install.zig");
const hold_cmd = @import("hold.zig");

/// 忽略大小写取 object 里的字符串字段。
fn getStr(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    var it = obj.iterator();
    while (it.next()) |e| {
        if (std.ascii.eqlIgnoreCase(e.key_ptr.*, key)) {
            if (e.value_ptr.* == .string) return e.value_ptr.string;
            return null;
        }
    }
    return null;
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
        try console.err(out, "scoop import: <scoopfile> missing", .{});
        return 1;
    }
    const source = rest[0];
    var text_owned: ?[]u8 = null;
    defer if (text_owned) |t| allocator.free(t);
    if (utils.pathExists(io, source)) {
        text_owned = utils.readFileOwned(allocator, io, source, 64 << 20) catch null;
    } else if (std.mem.startsWith(u8, source, "http://") or std.mem.startsWith(u8, source, "https://") or std.mem.startsWith(u8, source, "ftp://") or std.mem.startsWith(u8, source, "\\\\")) {
        const tmp = try std.fmt.allocPrint(allocator, "{s}\\scoop-import.json", .{win32.getProcessEnv(allocator, "TEMP") orelse "."});
        defer allocator.free(tmp);
        if (try download.downloadUrl(allocator, io, source, tmp, null)) {
            text_owned = utils.readFileOwned(allocator, io, tmp, 64 << 20) catch null;
            std.Io.Dir.deleteFileAbsolute(io, tmp) catch {};
        }
    }
    const text = text_owned orelse {
        try console.abort(out, "Input file not a valid JSON.", .{});
        return 1;
    };
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, text, .{}) catch {
        try console.abort(out, "Input file not a valid JSON.", .{});
        return 1;
    };
    defer parsed.deinit();
    if (parsed.value != .object) {
        try console.abort(out, "Input file not a valid JSON.", .{});
        return 1;
    }
    const root_obj = parsed.value.object;
    const debug = utils.DebugLogger.init(io, false);
    var root = try env.resolveRoot(allocator, io, environ, debug);
    defer root.deinit();
    var p = try paths_mod.Paths.init(allocator, root);
    defer p.deinit();

    // config
    if (root_obj.get("config")) |cfg| {
        if (cfg == .object) {
            var it = cfg.object.iterator();
            while (it.next()) |entry| {
                const val = switch (entry.value_ptr.*) {
                    .string => |s| s,
                    .bool => |b| if (b) "true" else "false",
                    .integer => |n| try std.fmt.allocPrint(allocator, "{d}", .{n}),
                    else => continue,
                };
                var sink = std.Io.Writer.Allocating.init(allocator);
                defer sink.deinit();
                const args = [_][]const u8{ entry.key_ptr.*, val };
                _ = config_cmd.run(allocator, io, environ, &args, &sink.writer) catch {};
                try out.print("'{s}' has been set to '{s}'\r\n", .{ entry.key_ptr.*, val });
            }
        }
    }

    // buckets
    var bucket_names = std.array_list.Managed([]u8).init(allocator);
    defer {
        for (bucket_names.items) |b| allocator.free(b);
        bucket_names.deinit();
    }
    if (root_obj.get("buckets")) |bs| {
        if (bs == .array) {
            for (bs.array.items) |item| {
                if (item != .object) continue;
                const name = getStr(item.object, "Name") orelse continue;
                const src = getStr(item.object, "Source");
                var sink = std.Io.Writer.Allocating.init(allocator);
                defer sink.deinit();
                _ = bucket_add.run(allocator, io, environ, root, p, name, src, &sink.writer) catch {};
                try bucket_names.append(try allocator.dupe(u8, name));
            }
        }
    }

    // apps
    const def_arch = arch_mod.defaultArchitecture(allocator, root, environ);
    if (root_obj.get("apps")) |apps_val| {
        if (apps_val == .array) {
            for (apps_val.array.items) |item| {
                if (item != .object) continue;
                const name = getStr(item.object, "Name") orelse continue;
                const src = getStr(item.object, "Source") orelse "";
                const version = getStr(item.object, "Version") orelse "";
                const info = getStr(item.object, "Info") orelse "";
                var inst_args = std.array_list.Managed([]const u8).init(allocator);
                defer inst_args.deinit();
                var hold_args = std.array_list.Managed([]const u8).init(allocator);
                defer hold_args.deinit();
                const is_global = utils.containsIgnoreCase(info, "Global install");
                if (is_global) {
                    try inst_args.append("--global");
                    try hold_args.append("--global");
                }
                if (utils.containsIgnoreCase(info, "64bit") and !std.mem.eql(u8, def_arch.name(), "64bit")) {
                    try inst_args.append("--arch");
                    try inst_args.append("64bit");
                } else if (utils.containsIgnoreCase(info, "32bit") and !std.mem.eql(u8, def_arch.name(), "32bit")) {
                    try inst_args.append("--arch");
                    try inst_args.append("32bit");
                } else if (utils.containsIgnoreCase(info, "arm64") and !std.mem.eql(u8, def_arch.name(), "arm64")) {
                    try inst_args.append("--arch");
                    try inst_args.append("arm64");
                }
                var app_spec: []u8 = undefined;
                var is_bucket_src = false;
                for (bucket_names.items) |bn| {
                    if (std.mem.eql(u8, src, bn)) is_bucket_src = true;
                }
                if (is_bucket_src) {
                    app_spec = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ src, name });
                } else if (std.mem.eql(u8, src, "<auto-generated>")) {
                    app_spec = try std.fmt.allocPrint(allocator, "{s}@{s}", .{ name, version });
                } else {
                    app_spec = try allocator.dupe(u8, src);
                }
                defer allocator.free(app_spec);
                var call_args = std.array_list.Managed([]const u8).init(allocator);
                defer call_args.deinit();
                try call_args.append(app_spec);
                for (inst_args.items) |a| try call_args.append(a);
                _ = install_cmd.run(allocator, io, environ, call_args.items, out) catch {};
                if (utils.containsIgnoreCase(info, "Held package")) {
                    try hold_args.insert(0, name);
                    var sink = std.Io.Writer.Allocating.init(allocator);
                    defer sink.deinit();
                    _ = hold_cmd.runHold(allocator, io, environ, hold_args.items, &sink.writer, true) catch {};
                }
            }
        }
    }
    return 0;
}

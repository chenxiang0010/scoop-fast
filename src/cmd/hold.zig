//! scoop hold / unhold 的 Zig 实现。
//!
//! 对齐 libexec/scoop-hold.ps1 / scoop-unhold.ps1 + lib/manifest.ps1 的 install_info / save_install_info：
//! 在版本目录的 scoop-install.json 里增删 hold: true。
const std = @import("std");
const utils = @import("../utils.zig");
const env = @import("../env.zig");
const paths_mod = @import("../paths.zig");
const install_info = @import("../install_info.zig");
const json = @import("../out/json.zig");
const config_store = @import("../config_store.zig");
const pretty = @import("../out/pretty_json.zig");

/// 解析参数：支持 -g/--global 探测（遇到就回退原生处理），普通参数作为 app 列表。
const Parsed = struct {
    has_global: bool = false,
    apps: []const []const u8,
};

/// 解析 -g/--global 与 app 参数；未知选项返回 null。
fn parseArgs(allocator: std.mem.Allocator, args: []const []const u8) !?Parsed {
    var list = std.array_list.Managed([]const u8).init(allocator);
    defer list.deinit();
    var has_global = false;
    for (args) |a| {
        if (std.mem.eql(u8, a, "-g") or std.mem.eql(u8, a, "--global")) {
            has_global = true;
        } else if (a.len > 0 and a[0] == '-') {
            return null;
        } else {
            try list.append(a);
        }
    }
    return .{ .has_global = has_global, .apps = try list.toOwnedSlice() };
}

/// 把 install.json 内容写成 scoop-install.json，对齐 save_install_info：
/// 去掉顶层 null 值，4 空格缩进 + CRLF，末尾带换行。
fn saveInstallInfo(allocator: std.mem.Allocator, io: std.Io, version_dir: []const u8, value: *std.json.Value) !void {
    if (value.* != .object) return error.NotObject;
    var obj = &value.object;
    // 去掉 null 值（stripping null-valued）
    var null_keys = std.array_list.Managed([]const u8).init(allocator);
    defer null_keys.deinit();
    var it = obj.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.* == .null) try null_keys.append(entry.key_ptr.*);
    }
    for (null_keys.items) |k| _ = obj.orderedRemove(k);
    var buf = std.Io.Writer.Allocating.init(allocator);
    defer buf.deinit();
    const normalized = try pretty.normalize(allocator, value.*);
    try pretty.writeValue(&buf.writer, normalized, 0);
    try buf.writer.writeAll("\r\n");
    const out_path = try std.fs.path.join(allocator, &[_][]const u8{ version_dir, "scoop-install.json" });
    defer allocator.free(out_path);
    try config_store.writeFileAbsolute(io, out_path, buf.written());
}

/// 处理单个 app 的 hold/unhold，返回要输出的提示行。
fn processApp(
    allocator: std.mem.Allocator,
    io: std.Io,
    p: paths_mod.Paths,
    app: []const u8,
    no_junction: bool,
    hold: bool,
    lines: *std.array_list.Managed(json.PreambleLine),
) !void {
    const app_dir = try p.appDir(allocator, app, false);
    defer allocator.free(app_dir);
    const version_opt = try install_info.selectCurrentVersion(allocator, io, app_dir, no_junction);
    if (version_opt) |v_owned| {
        allocator.free(v_owned);
    } else {
        const msg = try std.fmt.allocPrint(allocator, "ERROR '{s}' is not installed.", .{app});
        try lines.append(.{ .text = msg, .color = .darkred });
        return;
    }
    const version = if (no_junction)
        (try install_info.selectCurrentVersion(allocator, io, app_dir, true)) orelse return
    else
        try allocator.dupe(u8, "current");
    defer allocator.free(version);
    const version_dir = try p.versionDir(allocator, app, version, false);
    defer allocator.free(version_dir);
    const info_path = try install_info.infoFilePath(allocator, io, version_dir);
    if (info_path == null) {
        if (hold) {
            const msg = try std.fmt.allocPrint(allocator, "ERROR Failed to hold '{s}'.", .{app});
            try lines.append(.{ .text = msg, .color = .darkred });
        } else {
            const msg = try std.fmt.allocPrint(allocator, "ERROR Failed to unhold '{s}'", .{app});
            try lines.append(.{ .text = msg, .color = .darkred });
        }
        return;
    }
    allocator.free(info_path.?);
    var info = try install_info.load(allocator, io, version_dir);
    defer info.deinit(allocator);
    var value = info.raw orelse {
        if (hold) {
            const msg = try std.fmt.allocPrint(allocator, "ERROR Failed to hold '{s}'.", .{app});
            try lines.append(.{ .text = msg, .color = .darkred });
        } else {
            const msg = try std.fmt.allocPrint(allocator, "ERROR Failed to unhold '{s}'", .{app});
            try lines.append(.{ .text = msg, .color = .darkred });
        }
        return;
    };
    if (value != .object) return error.NotObject;
    if (hold) {
        if (info.hold) {
            const msg = try std.fmt.allocPrint(allocator, "INFO  '{s}' is already held.", .{app});
            try lines.append(.{ .text = msg, .color = .darkgray });
            return;
        }
        if (config_store.getIgnoreCase(value.object, "hold")) |slot| {
            slot.* = .{ .bool = true };
        } else {
            try value.object.put(allocator, try allocator.dupe(u8, "hold"), .{ .bool = true });
        }
        try saveInstallInfo(allocator, io, version_dir, &value);
        const msg = try std.fmt.allocPrint(allocator, "{s} is now held and can not be updated anymore.", .{app});
        try lines.append(.{ .text = msg, .color = .darkgreen });
    } else {
        if (!info.hold) {
            const msg = try std.fmt.allocPrint(allocator, "INFO  '{s}' is not held.", .{app});
            try lines.append(.{ .text = msg, .color = .darkgray });
            return;
        }
        if (config_store.findKeyIgnoreCase(value.object, "hold")) |real| {
            _ = value.object.orderedRemove(real);
        }
        try saveInstallInfo(allocator, io, version_dir, &value);
        const msg = try std.fmt.allocPrint(allocator, "{s} is no longer held and can be updated again.", .{app});
        try lines.append(.{ .text = msg, .color = .darkgreen });
    }
}

/// hold / unhold 共同的主流程。
pub fn runHold(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const utils.Environ,
    rest: []const []const u8,
    out: *std.Io.Writer,
    hold: bool,
) !u8 {
    const parsed = (try parseArgs(allocator, rest)) orelse {
        try json.writeFailure(out, "invalid option");
        return 0;
    };
    defer allocator.free(parsed.apps);
    if (parsed.apps.len == 0) {
        try json.writeFailure(out, "apps missing");
        return 0;
    }
    // 全局安装需要管理员权限，且 scoop 自身的 hold 涉及日期文案，统一回退原生
    for (parsed.apps) |a| {
        if (parsed.has_global) {
            try json.writeFailure(out, "global hold");
            return 0;
        }
        if (std.ascii.eqlIgnoreCase(a, "scoop")) {
            try json.writeFailure(out, "hold scoop");
            return 0;
        }
    }
    const debug = utils.DebugLogger.init(io, false);
    var root = try env.resolveRoot(allocator, io, environ, debug);
    defer root.deinit();
    var p = try paths_mod.Paths.init(allocator, root);
    defer p.deinit();
    const no_junction = env.configGetBool(allocator, root, "no_junction");
    var lines = std.array_list.Managed(json.PreambleLine).init(allocator);
    defer lines.deinit();
    for (parsed.apps) |app| {
        processApp(allocator, io, p, app, no_junction, hold, &lines) catch {
            if (hold) {
                const msg = try std.fmt.allocPrint(allocator, "ERROR Failed to hold '{s}'.", .{app});
                try lines.append(.{ .text = msg, .color = .darkred });
            } else {
                const msg = try std.fmt.allocPrint(allocator, "ERROR Failed to unhold '{s}'", .{app});
                try lines.append(.{ .text = msg, .color = .darkred });
            }
        };
    }
    try json.writeSuccess(out, null, lines.items, "[]");
    return 0;
}

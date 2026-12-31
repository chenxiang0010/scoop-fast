//! scoop config 的 Zig 实现。
//!
//! 对齐 libexec/scoop-config.ps1 + lib/core.ps1 的 get_config / set_config：
//!   scoop config                    列出整个配置对象
//!   scoop config <name>             取一个值
//!   scoop config <name> <value>     写一个值（True/False 转布尔，其余原样字符串）
//!   scoop config rm <name>          删一个键
const std = @import("std");
const utils = @import("../utils.zig");
const env = @import("../env.zig");
const json = @import("../out/json.zig");
const config_store = @import("../config_store.zig");
const ps5 = @import("../out/ps5_json.zig");

/// 把单个 JSON 值转成 PowerShell 打印出来的文本（仅处理标量）。
fn scalarText(allocator: std.mem.Allocator, v: std.json.Value) !?[]u8 {
    return switch (v) {
        .string => |s| try allocator.dupe(u8, s),
        .bool => |b| try allocator.dupe(u8, if (b) "True" else "False"),
        .integer => |i| try std.fmt.allocPrint(allocator, "{d}", .{i}),
        .float => |f| try std.fmt.allocPrint(allocator, "{d}", .{f}),
        .number_string => |s| try allocator.dupe(u8, s),
        else => null,
    };
}

/// 只输出 preamble（没有对象输出）的响应。
fn preambleOnly(out: *std.Io.Writer, text: []const u8, color: json.Color) !void {
    try json.writeSuccess(out, null, &[_]json.PreambleLine{.{ .text = text, .color = color }}, "[]");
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

    var loaded: ?std.json.Parsed(std.json.Value) = try config_store.load(allocator, io, root.config_path);
    defer if (loaded) |*p| p.deinit();

    // 无参数：输出整个配置对象，交给 PowerShell 走默认列表视图
    if (rest.len == 0) {
        const p = &(loaded orelse {
            try json.writeSuccess(out, null, &.{}, "[]");
            return 0;
        });
        if (p.value != .object) {
            try json.writeFailure(out, "config is not an object");
            return 1;
        }
        var buf = std.Io.Writer.Allocating.init(allocator);
        defer buf.deinit();
        try buf.writer.writeByte('[');
        try ps5.writeCompact(&buf.writer, p.value);
        try buf.writer.writeByte(']');
        try json.writeSuccess(out, null, &.{}, buf.written());
        return 0;
    }

    const name = rest[0];
    // --help 交给原生打印用法
    if (std.mem.eql(u8, name, "--help") or std.mem.eql(u8, name, "-h")) {
        try json.writeFailure(out, "usage");
        return 0;
    }

    // rm <name>
    if (std.ascii.eqlIgnoreCase(name, "rm")) {
        if (rest.len < 2) {
            try json.writeFailure(out, "<name> missing");
            return 1;
        }
        const target = rest[1];
        var owned: std.json.ObjectMap = undefined;
        var obj: *std.json.ObjectMap = undefined;
        if (loaded) |*p| {
            if (p.value != .object) {
                try json.writeFailure(out, "config is not an object");
                return 1;
            }
            obj = &p.value.object;
        } else {
            owned = .{};
            obj = &owned;
        }
        if (config_store.findKeyIgnoreCase(obj.*, target)) |real| {
            _ = obj.orderedRemove(real);
        }
        var root_val: std.json.Value = .{ .object = obj.* };
        // set_config 里改的是 $scoopConfig 全局对象，保存时仍写整个对象
        try config_store.save(allocator, io, root.config_path, root_val);
        _ = &root_val;
        const msg = try std.fmt.allocPrint(allocator, "'{s}' has been removed", .{target});
        defer allocator.free(msg);
        try preambleOnly(out, msg, .none);
        return 0;
    }

    // 只有一个参数：取单个配置值
    if (rest.len == 1) {
        const val: ?std.json.Value = blk: {
            if (loaded) |p| {
                if (p.value == .object) {
                    if (config_store.getIgnoreCase(p.value.object, name)) |slot| break :blk slot.*;
                }
            }
            break :blk null;
        };
        if (val == null or val.? == .null) {
            const msg = try std.fmt.allocPrint(allocator, "'{s}' is not set", .{name});
            defer allocator.free(msg);
            try preambleOnly(out, msg, .none);
            return 0;
        }
        if (try scalarText(allocator, val.?)) |text| {
            defer allocator.free(text);
            try json.writeText(out, text);
            return 0;
        }
        // 对象/数组交给原生格式化，避免复刻复杂视图
        try json.writeFailure(out, "complex config value");
        return 0;
    }

    // 写配置：config <name> <value>
    if (std.ascii.eqlIgnoreCase(name, "use_isolated_path")) {
        // 原生会同步改 PATH 环境变量，这里回退让它处理
        try json.writeFailure(out, "use_isolated_path side effects");
        return 0;
    }
    const value_text = rest[1];
    const is_bool = std.ascii.eqlIgnoreCase(value_text, "True") or std.ascii.eqlIgnoreCase(value_text, "False");
    const new_val: std.json.Value = if (is_bool)
        .{ .bool = std.ascii.eqlIgnoreCase(value_text, "True") }
    else
        .{ .string = try allocator.dupe(u8, value_text) };

    var owned_obj: std.json.ObjectMap = undefined;
    var obj: *std.json.ObjectMap = undefined;
    if (loaded) |*p| {
        if (p.value != .object) {
            try json.writeFailure(out, "config is not an object");
            return 1;
        }
        obj = &p.value.object;
    } else {
        owned_obj = .{};
        obj = &owned_obj;
    }
    if (config_store.getIgnoreCase(obj.*, name)) |slot| {
        slot.* = new_val;
    } else {
        const lower = try allocator.alloc(u8, name.len);
        for (name, 0..) |c, i| lower[i] = std.ascii.toLower(c);
        try obj.put(allocator, lower, new_val);
    }
    const root_val: std.json.Value = .{ .object = obj.* };
    try config_store.save(allocator, io, root.config_path, root_val);
    const msg = try std.fmt.allocPrint(allocator, "'{s}' has been set to '{s}'", .{ name, value_text });
    defer allocator.free(msg);
    try preambleOnly(out, msg, .none);
    return 0;
}

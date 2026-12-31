//! 解析 Scoop 根目录，对齐 lib/core.ps1:1335-1385 的引导逻辑。
//!
//! 优先级：
//!   home   = SCOOP > config.root_path > 从 PATH 里的 scoop shim 反推 > USERPROFILE\scoop
//!   global = SCOOP_GLOBAL > config.global_path > ProgramData\scoop

const std = @import("std");
const utils = @import("utils.zig");

/// Scoop 的根目录集合。
pub const Root = struct {
    allocator: std.mem.Allocator,
    home: []const u8,
    global: []const u8,
    config_path: []const u8,
    /// config.json 的原始文本，用于按 key 查询（可能为 null）
    config_json: ?[]const u8,

    pub fn deinit(self: *Root) void {
        self.allocator.free(self.home);
        self.allocator.free(self.global);
        self.allocator.free(self.config_path);
        if (self.config_json) |j| self.allocator.free(j);
    }

    /// 按 global 标记返回对应根目录
    pub fn basedir(self: Root, global: bool) []const u8 {
        return if (global) self.global else self.home;
    }

    /// 拼接根目录下的子路径，调用方负责释放
    pub fn join(self: Root, allocator: std.mem.Allocator, global: bool, parts: []const []const u8) ![]u8 {
        var list = std.array_list.Managed([]const u8).init(allocator);
        defer list.deinit();
        try list.append(self.basedir(global));
        for (parts) |p| try list.append(p);
        return try std.fs.path.join(allocator, list.items);
    }
};

/// 从 config.json 里取一个顶层字符串字段（大小写不敏感）。
fn configString(allocator: std.mem.Allocator, json_text: []const u8, key: []const u8) ?[]const u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, json_text, .{}) catch return null;
    defer parsed.deinit();
    const obj = switch (parsed.value) {
        .object => |o| o,
        else => return null,
    };
    var it = obj.iterator();
    while (it.next()) |entry| {
        if (!std.ascii.eqlIgnoreCase(entry.key_ptr.*, key)) continue;
        const v = switch (entry.value_ptr.*) {
            .string => |s| s,
            else => return null,
        };
        if (v.len == 0) return null;
        return allocator.dupe(u8, v) catch null;
    }
    return null;
}

/// 从 PATH 找 scoop 的 shim 目录反推根目录（<root>/shims -> <root>）。
fn inferHomeFromPath(allocator: std.mem.Allocator, io: std.Io, environ: *const utils.Environ) ?[]const u8 {
    const path = utils.getEnv(environ, "PATH") orelse return null;
    var it = std.mem.splitScalar(u8, path, ';');
    while (it.next()) |entry| {
        if (entry.len == 0) continue;
        const ps1 = std.fs.path.join(allocator, &[_][]const u8{ entry, "scoop.ps1" }) catch continue;
        const has_ps1 = utils.pathExists(io, ps1);
        allocator.free(ps1);
        if (!has_ps1) {
            const exe = std.fs.path.join(allocator, &[_][]const u8{ entry, "scoop.exe" }) catch continue;
            const has_exe = utils.pathExists(io, exe);
            allocator.free(exe);
            if (!has_exe) continue;
        }
        const root = std.fs.path.dirname(entry) orelse continue;
        return allocator.dupe(u8, root) catch null;
    }
    return null;
}

/// 解析出全部根目录信息。
pub fn resolveRoot(allocator: std.mem.Allocator, io: std.Io, environ: *const utils.Environ, debug: utils.DebugLogger) !Root {
    const user_profile = utils.getEnv(environ, "USERPROFILE") orelse return error.MissingUserProfile;

    // 1. 定位 config.json
    const config_home = if (utils.getEnv(environ, "XDG_CONFIG_HOME")) |x|
        try allocator.dupe(u8, x)
    else
        try std.fs.path.join(allocator, &[_][]const u8{ user_profile, ".config" });
    defer allocator.free(config_home);

    var config_path = try std.fs.path.join(allocator, &[_][]const u8{ config_home, "scoop", "config.json" });

    // 2. 读配置文本
    var config_json: ?[]const u8 = null;
    if (utils.readFileOwned(allocator, io, config_path, 1 << 20)) |text| {
        config_json = text;
    } else |_| {}

    // 3. 便携安装：<root>/config.json 覆盖默认位置
    if (config_json) |text| {
        if (configString(allocator, text, "root_path")) |rp| {
            defer allocator.free(rp);
            const portable = try std.fs.path.join(allocator, &[_][]const u8{ rp, "config.json" });
            if (utils.pathExists(io, portable)) {
                if (utils.readFileOwned(allocator, io, portable, 1 << 20)) |ptext| {
                    if (config_json) |old| allocator.free(old);
                    config_json = ptext;
                    allocator.free(config_path);
                    config_path = portable;
                } else |_| {
                    allocator.free(portable);
                }
            } else {
                allocator.free(portable);
            }
        }
    }

    // 4. home
    var home: []const u8 = undefined;
    if (utils.getEnv(environ, "SCOOP")) |s| {
        home = try allocator.dupe(u8, s);
    } else if (config_json != null and configString(allocator, config_json.?, "root_path") != null) {
        home = configString(allocator, config_json.?, "root_path").?;
    } else if (inferHomeFromPath(allocator, io, environ)) |inferred| {
        home = inferred;
    } else {
        home = try std.fs.path.join(allocator, &[_][]const u8{ user_profile, "scoop" });
    }

    // 5. global
    var global_dir: []const u8 = undefined;
    if (utils.getEnv(environ, "SCOOP_GLOBAL")) |g| {
        global_dir = try allocator.dupe(u8, g);
    } else if (config_json != null and configString(allocator, config_json.?, "global_path") != null) {
        global_dir = configString(allocator, config_json.?, "global_path").?;
    } else if (utils.getEnv(environ, "ProgramData")) |pd| {
        global_dir = try std.fs.path.join(allocator, &[_][]const u8{ pd, "scoop" });
    } else {
        global_dir = try allocator.dupe(u8, home);
    }

    debug.log("home={s} global={s} config={s}\n", .{ home, global_dir, config_path });

    return .{
        .allocator = allocator,
        .home = home,
        .global = global_dir,
        .config_path = config_path,
        .config_json = config_json,
    };
}

/// 按 key 取配置字符串。
pub fn configGetString(allocator: std.mem.Allocator, root: Root, key: []const u8) ?[]const u8 {
    const text = root.config_json orelse return null;
    return configString(allocator, text, key);
}

/// 按 key 取配置布尔值，不存在时返回默认值。
pub fn configGetBoolDefault(allocator: std.mem.Allocator, root: Root, key: []const u8, default_val: bool) bool {
    const text = root.config_json orelse return default_val;
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, text, .{}) catch return default_val;
    defer parsed.deinit();
    const obj = switch (parsed.value) {
        .object => |o| o,
        else => return default_val,
    };
    var it = obj.iterator();
    while (it.next()) |entry| {
        if (!std.ascii.eqlIgnoreCase(entry.key_ptr.*, key)) continue;
        return switch (entry.value_ptr.*) {
            .bool => |b| b,
            .string => |s| utils.truthy(s),
            .integer => |i| i != 0,
            else => false,
        };
    }
    return default_val;
}

/// 按 key 取配置布尔值。
pub fn configGetBool(allocator: std.mem.Allocator, root: Root, key: []const u8) bool {
    const text = root.config_json orelse return false;
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, text, .{}) catch return false;
    defer parsed.deinit();
    const obj = switch (parsed.value) {
        .object => |o| o,
        else => return false,
    };
    var it = obj.iterator();
    while (it.next()) |entry| {
        if (!std.ascii.eqlIgnoreCase(entry.key_ptr.*, key)) continue;
        return switch (entry.value_ptr.*) {
            .bool => |b| b,
            .string => |s| utils.truthy(s),
            .integer => |i| i != 0,
            else => false,
        };
    }
    return false;
}

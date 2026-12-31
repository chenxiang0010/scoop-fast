//! config.json 的读写，对齐 lib/core.ps1 的 load_cfg / set_config。
const std = @import("std");
const utils = @import("utils.zig");
const ps5 = @import("out/ps5_json.zig");

/// 读 config.json，解析成 std.json.Value。文件不存在返回 null。
/// 调用方负责 parsed.deinit()。
pub fn load(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !?std.json.Parsed(std.json.Value) {
    const text = utils.readFileOwned(allocator, io, path, 1 << 20) catch return null;
    defer allocator.free(text);
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, text, .{}) catch return null;
    return parsed;
}

/// 按 key 大小写不敏感取对象里的值。
pub fn getIgnoreCase(obj: std.json.ObjectMap, key: []const u8) ?*std.json.Value {
    var it = obj.iterator();
    while (it.next()) |entry| {
        if (std.ascii.eqlIgnoreCase(entry.key_ptr.*, key)) return entry.value_ptr;
    }
    return null;
}

/// 按 key 大小写不敏感找真实键名。
pub fn findKeyIgnoreCase(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    var it = obj.iterator();
    while (it.next()) |entry| {
        if (std.ascii.eqlIgnoreCase(entry.key_ptr.*, key)) return entry.key_ptr.*;
    }
    return null;
}

/// 写 config.json：Windows PowerShell 5.1 的 ConvertTo-Json + WriteAllLines。
pub fn save(allocator: std.mem.Allocator, io: std.Io, path: []const u8, value: std.json.Value) !void {
    var buf = std.Io.Writer.Allocating.init(allocator);
    defer buf.deinit();
    try ps5.writeValue(&buf.writer, value, 0);
    try buf.writer.writeAll("\r\n");
    try writeFileAbsolute(io, path, buf.written());
}

/// 写一个绝对路径文件（覆盖），必要时建父目录。对齐 Out-UTF8File / save_install_info 的落盘步骤。
pub fn writeFileAbsolute(io: std.Io, path: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(path)) |parent| {
        if (!utils.pathExists(io, parent)) {
            std.Io.Dir.createDirPath(.cwd(), io, parent) catch {};
        }
    }
    const file = try std.Io.Dir.createFileAbsolute(io, path, .{ .truncate = true });
    defer file.close(io);
    try file.writeStreamingAll(io, data);
}

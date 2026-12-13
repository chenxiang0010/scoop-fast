//! scoop info 的输出容器。
//!
//! 按插入顺序收集字段，最后渲染成 PSObject 形状的 JSON（键名原样，可含空格），
//! 交给 PowerShell 钩子还原成对象渲染。拆成独立文件是为了让 info.zig 保持精简。

const std = @import("std");
const json = @import("../../out/json.zig");

/// 一个待输出的字段（保持插入顺序）。
pub const Field = struct {
    key: []const u8,
    value: []const u8,
};

/// 输出容器，负责按 scoop info 的格式渲染。
pub const InfoOut = struct {
    allocator: std.mem.Allocator,
    fields: std.array_list.Managed(Field),
    owned: std.array_list.Managed([]const u8),

    /// 创建空容器。
    pub fn init(allocator: std.mem.Allocator) InfoOut {
        return .{
            .allocator = allocator,
            .fields = std.array_list.Managed(Field).init(allocator),
            .owned = std.array_list.Managed([]const u8).init(allocator),
        };
    }

    /// 释放所有接管的值与列表。
    pub fn deinit(self: *InfoOut) void {
        for (self.owned.items) |s| self.allocator.free(s);
        self.owned.deinit();
        self.fields.deinit();
    }

    /// 添加一个字段，value 会被复制接管。
    pub fn add(self: *InfoOut, key: []const u8, value: []const u8) !void {
        const owned = try self.allocator.dupe(u8, value);
        try self.owned.append(owned);
        try self.fields.append(.{ .key = key, .value = owned });
    }

    /// 添加已分配的值（接管所有权）。
    pub fn addOwned(self: *InfoOut, key: []const u8, value: []u8) !void {
        try self.owned.append(value);
        try self.fields.append(.{ .key = key, .value = value });
    }

    /// 判断某个字段是否已添加。
    pub fn has(self: InfoOut, key: []const u8) bool {
        for (self.fields.items) |f| {
            if (std.mem.eql(u8, f.key, key)) return true;
        }
        return false;
    }

    /// 渲染成 PSObject 形状的 JSON。
    pub fn render(self: InfoOut, w: *std.Io.Writer) !void {
        try w.writeAll("{");
        for (self.fields.items, 0..) |f, i| {
            if (i > 0) try w.writeAll(",");
            try json.writeJsonString(w, f.key);
            try w.writeAll(":");
            try json.writeJsonString(w, f.value);
        }
        try w.writeAll("}");
    }
};

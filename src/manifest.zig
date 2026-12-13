//! Manifest 解析。用 std.json.Value 保留原始结构，再提供带 arch 回退的访问器。
//!
//! arch_specific 语义（lib/manifest.ps1）：
//!   先看 manifest.architecture.<arch>.<prop>，有值就用；
//!   否则回退到 manifest.<prop>。

const std = @import("std");
const utils = @import("utils.zig");

/// 一个已解析的 manifest。持有原始 JSON 文本与解析树。
pub const Manifest = struct {
    allocator: std.mem.Allocator,
    /// 原始文本，便于排错与按需重解析
    text: []const u8,
    /// 解析树（字符串切片指向 text）
    value: std.json.Value,
    /// 解析树所属的 arena
    arena: *std.heap.ArenaAllocator,

    pub fn deinit(self: *Manifest) void {
        self.arena.deinit();
        self.allocator.destroy(self.arena);
        self.allocator.free(self.text);
    }

    /// 顶层字符串字段，缺失或类型不符返回 null。
    pub fn str(self: Manifest, key: []const u8) ?[]const u8 {
        const obj = switch (self.value) {
            .object => |o| o,
            else => return null,
        };
        const v = obj.get(key) orelse return null;
        return switch (v) {
            .string => |s| s,
            else => null,
        };
    }

    /// 顶层字段的原始 JSON 值。
    pub fn field(self: Manifest, key: []const u8) ?std.json.Value {
        const obj = switch (self.value) {
            .object => |o| o,
            else => return null,
        };
        return obj.get(key);
    }

    /// 取某个 arch 下的对象（architecture.<arch>）。
    fn archObject(self: Manifest, arch: []const u8) ?std.json.ObjectMap {
        const arch_field = self.field("architecture") orelse return null;
        const arch_obj = switch (arch_field) {
            .object => |o| o,
            else => return null,
        };
        const target = arch_obj.get(arch) orelse return null;
        return switch (target) {
            .object => |o| o,
            else => null,
        };
    }

    /// arch_specific：先查 architecture.<arch>.<key>，回退到顶层 <key>。
    pub fn archSpecific(self: Manifest, key: []const u8, arch: []const u8) ?std.json.Value {
        if (self.archObject(arch)) |ao| {
            if (ao.get(key)) |v| {
                if (!isJsonEmpty(v)) return v;
            }
        }
        const top = self.field(key) orelse return null;
        if (isJsonEmpty(top)) return null;
        return top;
    }

    /// arch_specific 的字符串版本（数组取第一个）。
    pub fn archSpecificString(self: Manifest, key: []const u8, arch: []const u8) ?[]const u8 {
        const v = self.archSpecific(key, arch) orelse return null;
        return switch (v) {
            .string => |s| s,
            .array => |a| if (a.items.len > 0) switch (a.items[0]) {
                .string => |s| s,
                else => null,
            } else null,
            else => null,
        };
    }

    /// arch_specific 的字符串数组版本（标量也当单元素数组）。
    pub fn archSpecificStrings(self: Manifest, key: []const u8, arch: []const u8, allocator: std.mem.Allocator) ![][]const u8 {
        const v = self.archSpecific(key, arch) orelse return try allocator.alloc([]const u8, 0);
        var out = std.array_list.Managed([]const u8).init(allocator);
        switch (v) {
            .string => |s| try out.append(s),
            .array => |a| for (a.items) |item| {
                switch (item) {
                    .string => |s| try out.append(s),
                    // 二维数组（bin 的 [target, name, args] 形式）取第一项
                    .array => |inner| if (inner.items.len > 0) switch (inner.items[0]) {
                        .string => |s| try out.append(s),
                        else => {},
                    },
                    else => {},
                }
            },
            else => {},
        }
        return out.toOwnedSlice();
    }

    /// bin 字段：返回 (target, name, args) 三元组列表。name/args 可为 null。
    pub const BinEntry = struct {
        target: []const u8,
        name: ?[]const u8 = null,
        args: ?[]const u8 = null,
    };

    pub fn bins(self: Manifest, arch: []const u8, allocator: std.mem.Allocator) ![]BinEntry {
        const v = self.archSpecific("bin", arch) orelse return try allocator.alloc(BinEntry, 0);
        var out = std.array_list.Managed(BinEntry).init(allocator);
        switch (v) {
            .string => |s| try out.append(.{ .target = s }),
            .array => |a| for (a.items) |item| {
                switch (item) {
                    .string => |s| try out.append(.{ .target = s }),
                    .array => |inner| {
                        if (inner.items.len == 0) continue;
                        const target = switch (inner.items[0]) {
                            .string => |s| s,
                            else => continue,
                        };
                        var e = BinEntry{ .target = target };
                        if (inner.items.len >= 2) {
                            if (inner.items[1] == .string) e.name = inner.items[1].string;
                        }
                        if (inner.items.len >= 3) {
                            if (inner.items[2] == .string) e.args = inner.items[2].string;
                        }
                        try out.append(e);
                    },
                    else => {},
                }
            },
            else => {},
        }
        return out.toOwnedSlice();
    }

    /// shortcuts 字段：(target, name, args, icon) 四元组。
    pub const ShortcutEntry = struct {
        target: []const u8,
        name: []const u8,
        args: ?[]const u8 = null,
        icon: ?[]const u8 = null,
    };

    pub fn shortcuts(self: Manifest, arch: []const u8, allocator: std.mem.Allocator) ![]ShortcutEntry {
        const v = self.archSpecific("shortcuts", arch) orelse return try allocator.alloc(ShortcutEntry, 0);
        var out = std.array_list.Managed(ShortcutEntry).init(allocator);
        switch (v) {
            .array => |a| for (a.items) |item| {
                const inner = switch (item) {
                    .array => |i| i,
                    else => continue,
                };
                if (inner.items.len < 2) continue;
                const target = switch (inner.items[0]) {
                    .string => |s| s,
                    else => continue,
                };
                const name = switch (inner.items[1]) {
                    .string => |s| s,
                    else => continue,
                };
                var e = ShortcutEntry{ .target = target, .name = name };
                if (inner.items.len >= 3) {
                    if (inner.items[2] == .string) e.args = inner.items[2].string;
                }
                if (inner.items.len >= 4) {
                    if (inner.items[3] == .string) e.icon = inner.items[3].string;
                }
                try out.append(e);
            },
            else => {},
        }
        return out.toOwnedSlice();
    }

    /// env_set 字段：键值对列表。
    pub fn envSet(self: Manifest, arch: []const u8, allocator: std.mem.Allocator) ![]const struct { key: []const u8, value: []const u8 } {
        const v = self.archSpecific("env_set", arch) orelse return try allocator.alloc(struct { key: []const u8, value: []const u8 }, 0);
        var out = std.array_list.Managed(struct { key: []const u8, value: []const u8 }).init(allocator);
        switch (v) {
            .object => |o| {
                var it = o.iterator();
                while (it.next()) |e| {
                    const val = switch (e.value_ptr.*) {
                        .string => |s| s,
                        else => continue,
                    };
                    try out.append(.{ .key = e.key_ptr.*, .value = val });
                }
            },
            else => {},
        }
        return out.toOwnedSlice();
    }

    /// depends 字段。
    pub fn depends(self: Manifest, allocator: std.mem.Allocator) ![][]const u8 {
        return self.archSpecificStrings("depends", "64bit", allocator);
    }

    /// suggest 字段：{ "name": ["a","b"] } 展开成 "name: a | b" 列表。
    pub fn suggestions(self: Manifest, allocator: std.mem.Allocator) ![][]const u8 {
        const v = self.field("suggest") orelse return try allocator.alloc([]const u8, 0);
        var out = std.array_list.Managed([]const u8).init(allocator);
        switch (v) {
            .object => |o| {
                var it = o.iterator();
                while (it.next()) |e| {
                    var parts = std.array_list.Managed([]const u8).init(allocator);
                    defer parts.deinit();
                    switch (e.value_ptr.*) {
                        .string => |s| try parts.append(s),
                        .array => |a| for (a.items) |item| {
                            if (item == .string) try parts.append(item.string);
                        },
                        else => {},
                    }
                    const joined = try std.mem.join(allocator, " | ", parts.items);
                    try out.append(joined);
                }
            },
            else => {},
        }
        return out.toOwnedSlice();
    }
};

/// JSON 值是否“空”（null / 空串 / 空数组 / 空对象）。
fn isJsonEmpty(v: std.json.Value) bool {
    return switch (v) {
        .null => true,
        .string => |s| s.len == 0,
        .array => |a| a.items.len == 0,
        .object => |o| o.count() == 0,
        else => false,
    };
}

/// 从文件路径解析 manifest。文件不存在返回 null。
pub fn loadFromFile(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !?Manifest {
    const text = utils.readFileOwned(allocator, io, path, 32 << 20) catch |e| switch (e) {
        error.FileNotFound => return null,
        else => return e,
    };
    errdefer allocator.free(text);

    const arena = try allocator.create(std.heap.ArenaAllocator);
    arena.* = std.heap.ArenaAllocator.init(allocator);
    errdefer {
        arena.deinit();
        allocator.destroy(arena);
    }

    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), text, .{}) catch {
        return null;
    };

    return .{
        .allocator = allocator,
        .text = text,
        .value = parsed,
        .arena = arena,
    };
}

/// 从内存文本解析 manifest。
pub fn loadFromText(allocator: std.mem.Allocator, text: []const u8) !?Manifest {
    const owned = try allocator.dupe(u8, text);
    errdefer allocator.free(owned);

    const arena = try allocator.create(std.heap.ArenaAllocator);
    arena.* = std.heap.ArenaAllocator.init(allocator);
    errdefer {
        arena.deinit();
        allocator.destroy(arena);
    }

    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), owned, .{}) catch {
        return null;
    };

    return .{
        .allocator = allocator,
        .text = owned,
        .value = parsed,
        .arena = arena,
    };
}

// ===== 单元测试 =====

const testing = std.testing;

test "解析基本字段" {
    const text =
        "{\"version\":\"1.2.3\",\"description\":\"A tool\",\"homepage\":\"https://example.com\"}";
    var m = (try loadFromText(testing.allocator, text)).?;
    defer m.deinit();
    try testing.expectEqualStrings("1.2.3", m.str("version").?);
    try testing.expectEqualStrings("A tool", m.str("description").?);
}

test "arch_specific 回退" {
    const text =
        "{\"version\":\"1\",\"url\":\"https://generic.zip\",\"architecture\":{\"64bit\":{\"url\":\"https://x64.zip\"},\"32bit\":{}}}";
    var m = (try loadFromText(testing.allocator, text)).?;
    defer m.deinit();
    try testing.expectEqualStrings("https://x64.zip", m.archSpecificString("url", "64bit").?);
    // 32bit 下 architecture.32bit.url 不存在，回退到顶层
    try testing.expectEqualStrings("https://generic.zip", m.archSpecificString("url", "32bit").?);
}

test "bin 三元组" {
    const text =
        "{\"version\":\"1\",\"bin\":[\"a.exe\",[\"b.exe\",\"bee\",\"--flag\"]]}";
    var m = (try loadFromText(testing.allocator, text)).?;
    defer m.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const list = try m.bins("64bit", arena.allocator());
    try testing.expectEqual(@as(usize, 2), list.len);
    try testing.expectEqualStrings("a.exe", list[0].target);
    try testing.expectEqualStrings("b.exe", list[1].target);
    try testing.expectEqualStrings("bee", list[1].name.?);
    try testing.expectEqualStrings("--flag", list[1].args.?);
}

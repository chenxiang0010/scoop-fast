//! scoop info 的字段格式化：变量替换、license、大小、多值拼接。
//!
//! 这些函数都在对齐 libexec/scoop-info.ps1 里的具体分支。

const std = @import("std");
const size_fmt = @import("../../size.zig");

/// substitute：把 $dir / $original_dir / $persist_dir 替换成实际路径。
///
/// 必须按长度降序替换，否则 $dir 会先吃掉 $original_dir 的前缀。
pub fn substitute(
    allocator: std.mem.Allocator,
    text: []const u8,
    dir: []const u8,
    original_dir: []const u8,
    persist_dir: []const u8,
) ![]u8 {
    var out = try allocator.dupe(u8, text);
    const pairs = [_]struct { from: []const u8, to: []const u8 }{
        .{ .from = "$original_dir", .to = original_dir },
        .{ .from = "$persist_dir", .to = persist_dir },
        .{ .from = "$dir", .to = dir },
    };
    for (pairs) |pair| {
        const replaced = try replaceAll(allocator, out, pair.from, pair.to);
        allocator.free(out);
        out = replaced;
    }
    return out;
}

/// 全局替换子串。
pub fn replaceAll(allocator: std.mem.Allocator, haystack: []const u8, needle: []const u8, replacement: []const u8) ![]u8 {
    if (needle.len == 0) return allocator.dupe(u8, haystack);
    var out = std.array_list.Managed(u8).init(allocator);
    errdefer out.deinit();

    var i: usize = 0;
    while (i < haystack.len) {
        if (i + needle.len <= haystack.len and std.mem.eql(u8, haystack[i .. i + needle.len], needle)) {
            try out.appendSlice(replacement);
            i += needle.len;
        } else {
            try out.append(haystack[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice();
}

/// 格式化 license，对齐 scoop-info.ps1 的四种分支：
///   1. 对象形式 {identifier, url}
///   2. 本身就是 URL
///   3. 含 | 或 , 的多 license
///   4. 单个 SPDX 标识
pub fn formatLicense(allocator: std.mem.Allocator, lic: std.json.Value, verbose: bool) ![]u8 {
    if (lic == .object) {
        const obj = lic.object;
        const ident = if (obj.get("identifier")) |v| (if (v == .string) v.string else null) else null;
        const url = if (obj.get("url")) |v| (if (v == .string) v.string else null) else null;
        if (ident != null and url != null) {
            if (verbose) return std.fmt.allocPrint(allocator, "{s} ({s})", .{ ident.?, url.? });
            return allocator.dupe(u8, ident.?);
        }
        if (ident) |i| return allocator.dupe(u8, i);
        if (url) |u| return allocator.dupe(u8, u);
        return allocator.dupe(u8, "");
    }
    if (lic != .string) return allocator.dupe(u8, "");
    const s = lic.string;

    if (std.ascii.startsWithIgnoreCase(s, "http://") or std.ascii.startsWithIgnoreCase(s, "https://")) {
        return allocator.dupe(u8, s);
    }

    const has_sep = std.mem.indexOfScalar(u8, s, '|') != null or std.mem.indexOfScalar(u8, s, ',') != null;
    if (has_sep) {
        if (!verbose) return allocator.dupe(u8, s);
        var urls = std.array_list.Managed(u8).init(allocator);
        defer urls.deinit();
        var it = std.mem.tokenizeAny(u8, s, "|,");
        var first = true;
        while (it.next()) |part| {
            const trimmed = std.mem.trim(u8, part, " ");
            if (trimmed.len == 0) continue;
            if (!first) try urls.appendSlice(", ");
            first = false;
            const u = try std.fmt.allocPrint(allocator, "https://spdx.org/licenses/{s}.html", .{trimmed});
            defer allocator.free(u);
            try urls.appendSlice(u);
        }
        return std.fmt.allocPrint(allocator, "{s} ({s})", .{ s, urls.items });
    }

    if (verbose) return std.fmt.allocPrint(allocator, "{s} (https://spdx.org/licenses/{s}.html)", .{ s, s });
    return allocator.dupe(u8, s);
}

/// 把字符串或字符串数组用换行连接（notes 用）。
pub fn joinStringOrArrayNewline(allocator: std.mem.Allocator, value: std.json.Value) ![]u8 {
    switch (value) {
        .string => |s| return allocator.dupe(u8, s),
        .array => |arr| {
            var list = std.array_list.Managed([]const u8).init(allocator);
            defer list.deinit();
            for (arr.items) |item| {
                if (item == .string) try list.append(item.string);
            }
            return std.mem.join(allocator, "\n", list.items);
        },
        else => return allocator.dupe(u8, ""),
    }
}

/// 把字符串或字符串数组拼成 " | " 形式（suggest 用）。
pub fn joinStringOrArray(allocator: std.mem.Allocator, value: std.json.Value) ![]u8 {
    switch (value) {
        .string => |s| return allocator.dupe(u8, s),
        .array => |arr| {
            var list = std.array_list.Managed([]const u8).init(allocator);
            defer list.deinit();
            for (arr.items) |item| {
                if (item == .string) try list.append(item.string);
            }
            return std.mem.join(allocator, " | ", list.items);
        },
        else => return allocator.dupe(u8, ""),
    }
}

/// 追加一行 "标签<大小>"，值为 0 时跳过。
pub fn appendSizeLine(allocator: std.mem.Allocator, lines: *std.array_list.Managed(u8), label: []const u8, value: u64) !void {
    if (value == 0) return;
    if (lines.items.len > 0) try lines.append('\n');
    const s = try size_fmt.format(allocator, value);
    defer allocator.free(s);
    try lines.appendSlice(label);
    try lines.appendSlice(s);
}

// ===== 单元测试 =====

const testing = std.testing;

test "substitute 优先替换长变量名" {
    const s = try substitute(testing.allocator, "$original_dir/x $dir/y $persist_dir/z", "D", "O", "P");
    defer testing.allocator.free(s);
    try testing.expectEqualStrings("O/x D/y P/z", s);
}

test "replaceAll 多次出现" {
    const s = try replaceAll(testing.allocator, "a-b-a-b", "a", "X");
    defer testing.allocator.free(s);
    try testing.expectEqualStrings("X-b-X-b", s);
}

test "formatLicense 单个 SPDX" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const v = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), "\"MIT\"", .{});
    const s = try formatLicense(testing.allocator, v, false);
    defer testing.allocator.free(s);
    try testing.expectEqualStrings("MIT", s);
}

test "formatLicense 多 license 非 verbose 原样" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const v = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), "\"MIT|Apache-2.0\"", .{});
    const s = try formatLicense(testing.allocator, v, false);
    defer testing.allocator.free(s);
    try testing.expectEqualStrings("MIT|Apache-2.0", s);
}

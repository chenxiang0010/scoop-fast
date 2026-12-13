//! 从 manifest 文本里只提取 scoop search 需要的两个字段：version 与 bin。
//!
//! 用 std.json.Scanner 流式扫描，跳过不关心的值，不建完整 AST。
//! 3.8 万个 manifest 全量 parse 会慢一倍以上，这里只走一遍文本。
//!
//! 注意一：字符串里含转义（最常见的是 bin 路径的 `\\`）时，Scanner 会先返回
//! `.partial_string` 再返回剩余部分，直接读 `.string` 会拿到半截。
//! 所以统一走 nextAllocMax，由它把分段拼成完整字符串。
//!
//! 注意二：nextAllocMax 在 `.alloc_if_needed` 下可能返回指向输入缓冲的切片，
//! 输入缓冲的生命周期比 Fields 短，所以这里一律复制进自己的 arena。

const std = @import("std");

/// 单个字符串的长度上限，与 Scanner 的默认值一致。
const max_value_len = 4 * 1024 * 1024;

/// 提取结果。
pub const Fields = struct {
    version: ?[]u8 = null,
    /// 顶层 bin 字段的原始 JSON 值（可能是 string / array）
    bin: ?BinValue = null,
    /// bin 的所有权数据，随 deinit 释放
    arena: std.heap.ArenaAllocator,
    /// 外部分配器（只用于 version，arena 自己记着它）
    allocator: std.mem.Allocator,

    /// 释放 version 副本与 bin 的 arena。
    pub fn deinit(self: *Fields) void {
        if (self.version) |v| self.allocator.free(v);
        self.arena.deinit();
    }
};

/// bin 字段的两种形态。
pub const BinValue = union(enum) {
    /// 单个可执行文件名
    one: []const u8,
    /// 多个条目：字符串，或 [exe, alias, args...]
    list: []const BinItem,
};

/// [exe, alias, ...] 形式的两个字段。
pub const Pair = struct { exe: []const u8, alias: ?[]const u8 };

/// bin 数组里的一个条目。
pub const BinItem = union(enum) {
    /// 纯字符串：可执行文件名
    exe: []const u8,
    /// [exe, alias, ...] 形式
    pair: Pair,
};

/// 读一个完整字符串并复制进 a。调用前必须确认下一个 token 是字符串。
fn nextString(a: std.mem.Allocator, scanner: *std.json.Scanner) ![]const u8 {
    const tok = try scanner.nextAllocMax(a, .alloc_if_needed, max_value_len);
    return switch (tok) {
        // 借用输入缓冲的切片，必须复制
        .string => |s| try a.dupe(u8, s),
        // 已经是新分配的，直接接管
        .allocated_string => |s| s,
        else => "",
    };
}

/// 扫描 manifest 文本，取出顶层 version 与 bin。
pub fn extract(allocator: std.mem.Allocator, content: []const u8) !Fields {
    var result = Fields{
        .allocator = allocator,
        .arena = std.heap.ArenaAllocator.init(allocator),
    };
    errdefer result.deinit();

    var scanner = std.json.Scanner.initCompleteInput(allocator, content);
    defer scanner.deinit();

    // 顶层必须是对象
    const first = try scanner.next();
    if (first != .object_begin) return result;

    const arena_alloc = result.arena.allocator();

    while (true) {
        // 先 peek：键名可能含转义，nextAllocMax 会替我们把分段拼完整，
        // 所以不能直接用 next() 读 key。
        switch (try scanner.peekNextTokenType()) {
            .object_end => {
                _ = try scanner.next();
                break;
            },
            .string => {
                const key = try nextString(arena_alloc, &scanner);
                if (std.mem.eql(u8, key, "version")) {
                    if (try scanner.peekNextTokenType() == .string) {
                        result.version = try allocator.dupe(u8, try nextString(arena_alloc, &scanner));
                    } else {
                        try scanner.skipValue();
                    }
                } else if (std.mem.eql(u8, key, "bin")) {
                    result.bin = try parseBin(arena_alloc, &scanner);
                } else {
                    try scanner.skipValue();
                }
            },
            else => break,
        }
    }
    return result;
}

/// 把当前位置的 bin 值解析成 BinValue。
fn parseBin(a: std.mem.Allocator, scanner: *std.json.Scanner) !?BinValue {
    switch (try scanner.peekNextTokenType()) {
        .string => return .{ .one = try nextString(a, scanner) },
        .array_begin => {
            _ = try scanner.next(); // 吃掉 array_begin
            var items = std.array_list.Managed(BinItem).init(a);
            while (true) {
                switch (try scanner.peekNextTokenType()) {
                    .array_end => {
                        _ = try scanner.next();
                        break;
                    },
                    .string => try items.append(.{ .exe = try nextString(a, scanner) }),
                    .array_begin => {
                        _ = try scanner.next();
                        try items.append(.{ .pair = try parsePair(a, scanner) });
                    },
                    else => try scanner.skipValue(),
                }
            }
            return .{ .list = try items.toOwnedSlice() };
        },
        else => {
            try scanner.skipValue();
            return null;
        },
    }
}

/// 解析 [exe, alias, args...] 形式，只保留前两个字符串。
fn parsePair(a: std.mem.Allocator, scanner: *std.json.Scanner) !Pair {
    var parts = std.array_list.Managed([]const u8).init(a);
    while (true) {
        switch (try scanner.peekNextTokenType()) {
            .array_end => {
                _ = try scanner.next();
                break;
            },
            .string => try parts.append(try nextString(a, scanner)),
            else => try scanner.skipValue(),
        }
    }
    return .{
        .exe = if (parts.items.len > 0) parts.items[0] else "",
        .alias = if (parts.items.len > 1) parts.items[1] else null,
    };
}

// ===== 单元测试 =====
const testing = std.testing;

test "提取 version 与字符串 bin" {
    var f = try extract(testing.allocator,
        \\{"version":"1.2.3","bin":"foo.exe","description":"x"}
    );
    defer f.deinit();
    try testing.expectEqualStrings("1.2.3", f.version.?);
    try testing.expectEqualStrings("foo.exe", f.bin.?.one);
}

test "提取数组形式的 bin" {
    var f = try extract(testing.allocator,
        \\{"version":"2.0","bin":["a.exe","b"],"url":"http://x"}
    );
    defer f.deinit();
    try testing.expectEqualStrings("2.0", f.version.?);
    try testing.expectEqual(@as(usize, 2), f.bin.?.list.len);
    try testing.expectEqualStrings("a.exe", f.bin.?.list[0].exe);
}

test "嵌套对象被正确跳过" {
    var f = try extract(testing.allocator,
        \\{"architecture":{"64bit":{"bin":["ignored.exe"]}},"version":"3.0","bin":"real.exe"}
    );
    defer f.deinit();
    try testing.expectEqualStrings("3.0", f.version.?);
    // bin 必须取顶层那个，不是 architecture 里的
    try testing.expectEqualStrings("real.exe", f.bin.?.one);
}

test "缺少字段时返回 null" {
    var f = try extract(testing.allocator,
        \\{"description":"nothing here"}
    );
    defer f.deinit();
    try testing.expect(f.version == null);
    try testing.expect(f.bin == null);
}

test "bin 的 [exe, alias] 形式" {
    var f = try extract(testing.allocator,
        \\{"version":"4.0","bin":[["real.exe","alias"],"plain.exe"]}
    );
    defer f.deinit();
    try testing.expectEqual(@as(usize, 2), f.bin.?.list.len);
    try testing.expectEqualStrings("real.exe", f.bin.?.list[0].pair.exe);
    try testing.expectEqualStrings("alias", f.bin.?.list[0].pair.alias.?);
    try testing.expectEqualStrings("plain.exe", f.bin.?.list[1].exe);
}

test "大数组不会截断" {
    var f = try extract(testing.allocator,
        \\{"version":"5.0","bin":["a.exe","b.exe","c.exe","d.exe","e.exe"]}
    );
    defer f.deinit();
    try testing.expectEqual(@as(usize, 5), f.bin.?.list.len);
    try testing.expectEqualStrings("e.exe", f.bin.?.list[4].exe);
}

test "含转义反斜杠的 bin 路径" {
    // JSON 文本里写的是 bin\\awk.exe（一个反斜杠的转义形式），
    // Scanner 会把它拆成 partial_string + 剩余部分，
    // 直接读 .string 只能拿到半截，必须走 nextAllocMax 拼完整。
    var f = try extract(testing.allocator,
        \\{"version":"6.0","bin":["bin\\awk.exe","bin\\zip.exe"]}
    );
    defer f.deinit();
    try testing.expectEqual(@as(usize, 2), f.bin.?.list.len);
    try testing.expectEqualStrings("bin\\awk.exe", f.bin.?.list[0].exe);
    try testing.expectEqualStrings("bin\\zip.exe", f.bin.?.list[1].exe);
}

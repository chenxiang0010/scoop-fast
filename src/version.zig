//! 版本比较，逐语义移植 lib/versions.ps1 的 Compare-Version / SplitVersion。
//!
//! 关键语义（不可“理解后重写”，必须逐条对齐）：
//!   1. '+' 视为 post-release，先替换成 '-'
//!   2. 字符串完全相等直接返回 0
//!   3. SplitVersion：把每段连续字母用分隔符包起来，再按分隔符切分，
//!      纯数字段转成整数，其余保持字符串
//!   4. nightly 特例：两边首段都是 nightly 时，按 UPDATE_NIGHTLY 配置比日期或视为相等
//!   5. 长度不齐：缺的那边含 alpha/beta/rc/pre 判小，否则判大
//!   6. 段内含 '.' 或 '_' 时用该分隔符递归比较
//!   7. 数字与字符串混比时，先把两边都转成字符串再比（PS 的 -gt 语义）

const std = @import("std");

/// 版本段：要么是整数，要么是字符串（对应 PS 里的 [Long] / [String]）。
pub const Segment = union(enum) {
    num: i64,
    text: []const u8,
};

/// 比较结果：-1 小于，0 相等，1 大于。
pub const Order = enum(i8) { less = -1, equal = 0, greater = 1 };

/// 段是否含指定的子串（PS 的 -match 'alpha|beta|rc|pre'）。
fn isPreRelease(seg: Segment) bool {
    const s = switch (seg) {
        .num => return false,
        .text => |t| t,
    };
    const patterns = [_][]const u8{ "alpha", "beta", "rc", "pre" };
    for (patterns) |p| {
        if (indexOfIgnoreCase(s, p) != null) return true;
    }
    return false;
}

/// 大小写不敏感的子串查找。
fn indexOfIgnoreCase(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0) return 0;
    if (haystack.len < needle.len) return null;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        var match = true;
        for (needle, 0..) |c, k| {
            if (std.ascii.toLower(haystack[i + k]) != std.ascii.toLower(c)) {
                match = false;
                break;
            }
        }
        if (match) return i;
    }
    return null;
}

/// 段是否包含某个字符。
fn contains(seg: Segment, ch: u8) bool {
    const s = switch (seg) {
        .num => return false,
        .text => |t| t,
    };
    return std.mem.indexOfScalar(u8, s, ch) != null;
}

/// 把段转成可比较的字符串视图。
fn segAsText(seg: Segment, buf: *[32]u8) []const u8 {
    return switch (seg) {
        .num => |n| std.fmt.bufPrint(buf, "{d}", .{n}) catch "",
        .text => |t| t,
    };
}

/// SplitVersion：按分隔符切分，字母段被分隔符包裹，纯数字转整数。
/// 返回的切片由调用方传入的 allocator 分配（arena 最省事）。
pub fn splitVersion(allocator: std.mem.Allocator, version: []const u8, delimiter: u8) ![]Segment {
    var out = std.array_list.Managed(Segment).init(allocator);

    // 先把每段连续字母用分隔符包起来，等价于 PS 的 -replace '[a-zA-Z]+', "$d$&$d"
    var wrapped = std.array_list.Managed(u8).init(allocator);
    var i: usize = 0;
    while (i < version.len) {
        const c = version[i];
        if (std.ascii.isAlphabetic(c)) {
            // 吃掉整段字母
            var j = i;
            while (j < version.len and std.ascii.isAlphabetic(version[j])) : (j += 1) {}
            try wrapped.append(delimiter);
            try wrapped.appendSlice(version[i..j]);
            try wrapped.append(delimiter);
            i = j;
        } else {
            try wrapped.append(c);
            i += 1;
        }
    }

    // 按分隔符切分，丢弃空段
    var it = std.mem.splitScalar(u8, wrapped.items, delimiter);
    while (it.next()) |raw| {
        if (raw.len == 0) continue;
        // 纯数字 -> 整数
        var all_digits = true;
        for (raw) |c| {
            if (!std.ascii.isDigit(c)) {
                all_digits = false;
                break;
            }
        }
        if (all_digits) {
            const n = std.fmt.parseInt(i64, raw, 10) catch {
                try out.append(.{ .text = try allocator.dupe(u8, raw) });
                continue;
            };
            try out.append(.{ .num = n });
        } else {
            try out.append(.{ .text = try allocator.dupe(u8, raw) });
        }
    }
    return out.toOwnedSlice();
}

/// 比较两个版本。行为对齐 Compare-Version。
/// update_nightly 对应配置项 UPDATE_NIGHTLY；today 用于 nightly 的日期补位（yyyyMMdd）。
pub fn compare(
    allocator: std.mem.Allocator,
    reference: []const u8,
    difference: []const u8,
    update_nightly: bool,
    today: []const u8,
) !Order {
    return compareWithDelimiter(allocator, reference, difference, '-', update_nightly, today);
}

/// 带分隔符的递归比较。
fn compareWithDelimiter(
    allocator: std.mem.Allocator,
    reference_in: []const u8,
    difference_in: []const u8,
    delimiter: u8,
    update_nightly: bool,
    today: []const u8,
) !Order {
    // 1. '+' 视为 post-release
    const reference = try replacePlus(allocator, reference_in);
    defer allocator.free(reference);
    const difference = try replacePlus(allocator, difference_in);
    defer allocator.free(difference);

    // 2. 完全相等
    if (std.mem.eql(u8, reference, difference)) return .equal;

    // 3. 切分
    const ref_segs = try splitVersion(allocator, reference, delimiter);
    defer allocator.free(ref_segs);
    const diff_segs = try splitVersion(allocator, difference, delimiter);
    defer allocator.free(diff_segs);

    // 4. nightly 特例
    if (ref_segs.len > 0 and diff_segs.len > 0) {
        const ref_first = ref_segs[0];
        const diff_first = diff_segs[0];
        const both_nightly = isNightly(ref_first) and isNightly(diff_first);
        if (both_nightly) {
            if (!update_nightly) return .equal;
            // 按日期比较：缺失的段补今天
            var rbuf: [32]u8 = undefined;
            var dbuf: [32]u8 = undefined;
            const ref_date = if (ref_segs.len > 1) segAsText(ref_segs[1], &rbuf) else today;
            const diff_date = if (diff_segs.len > 1) segAsText(diff_segs[1], &dbuf) else today;
            const c = std.mem.order(u8, diff_date, ref_date);
            return switch (c) {
                .lt => .less,
                .eq => .equal,
                .gt => .greater,
            };
        }
    }

    // 5. 逐段比较
    const max_len = @max(ref_segs.len, diff_segs.len);
    var idx: usize = 0;
    while (idx < max_len) : (idx += 1) {
        // 参考版本已耗尽
        if (idx >= ref_segs.len) {
            return if (isPreRelease(diff_segs[idx])) .less else .greater;
        }
        // 差异版本已耗尽
        if (idx >= diff_segs.len) {
            return if (isPreRelease(ref_segs[idx])) .greater else .less;
        }
        const r = ref_segs[idx];
        const d = diff_segs[idx];

        // 6. 段内含 '.' 时递归
        if (contains(r, '.') or contains(d, '.')) {
            var rb: [32]u8 = undefined;
            var db: [32]u8 = undefined;
            const rs = segAsText(r, &rb);
            const ds = segAsText(d, &db);
            const res = try compareWithDelimiter(allocator, rs, ds, '.', update_nightly, today);
            if (res != .equal) return res;
            continue;
        }
        // 段内含 '_' 时递归
        if (contains(r, '_') or contains(d, '_')) {
            var rb: [32]u8 = undefined;
            var db: [32]u8 = undefined;
            const rs = segAsText(r, &rb);
            const ds = segAsText(d, &db);
            const res = try compareWithDelimiter(allocator, rs, ds, '_', update_nightly, today);
            if (res != .equal) return res;
            continue;
        }

        // 7. 同类型直接比，混类型统一转字符串
        const cmp = compareSegment(r, d);
        if (cmp != .equal) return cmp;
    }
    return .equal;
}

/// 单个段的比较。数字与数字比数值，其余一律按字符串（大小写不敏感）比。
fn compareSegment(a: Segment, b: Segment) Order {
    switch (a) {
        .num => |an| switch (b) {
            .num => |bn| {
                if (bn > an) return .greater;
                if (bn < an) return .less;
                return .equal;
            },
            .text => |bt| {
                var ab: [32]u8 = undefined;
                const as = segAsText(.{ .num = an }, &ab);
                return compareText(bt, as);
            },
        },
        .text => |at| switch (b) {
            .num => |bn| {
                var bb: [32]u8 = undefined;
                const bs = segAsText(.{ .num = bn }, &bb);
                return compareText(bs, at);
            },
            .text => |bt| return compareText(bt, at),
        },
    }
}

/// 字符串比较，语义对齐 PS 的 -gt（大小写不敏感）。
fn compareText(difference: []const u8, reference: []const u8) Order {
    var i: usize = 0;
    const n = @min(difference.len, reference.len);
    while (i < n) : (i += 1) {
        const d = std.ascii.toLower(difference[i]);
        const r = std.ascii.toLower(reference[i]);
        if (d > r) return .greater;
        if (d < r) return .less;
    }
    if (difference.len > reference.len) return .greater;
    if (difference.len < reference.len) return .less;
    return .equal;
}

/// 判断段是否为 nightly。
fn isNightly(seg: Segment) bool {
    return switch (seg) {
        .num => false,
        .text => |t| std.ascii.eqlIgnoreCase(t, "nightly"),
    };
}

/// 把 '+' 替换成 '-'。
fn replacePlus(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    const out = try allocator.dupe(u8, s);
    for (out) |*c| {
        if (c.* == '+') c.* = '-';
    }
    return out;
}

// ===== 单元测试 =====

const testing = std.testing;

fn cmpStr(ref: []const u8, diff: []const u8) !i8 {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const o = try compare(arena.allocator(), ref, diff, false, "20260101");
    return @backingInt(o);
}

test "相等" {
    try testing.expectEqual(@as(i8, 0), try cmpStr("1.0.0", "1.0.0"));
}

test "简单数字递增" {
    try testing.expectEqual(@as(i8, 1), try cmpStr("1.0.0", "1.0.1"));
    try testing.expectEqual(@as(i8, -1), try cmpStr("1.0.1", "1.0.0"));
    try testing.expectEqual(@as(i8, 1), try cmpStr("1.9", "1.10"));
}

test "预发布版本小于正式版" {
    try testing.expectEqual(@as(i8, -1), try cmpStr("1.1", "1.1-alpha"));
    try testing.expectEqual(@as(i8, 1), try cmpStr("1.1-alpha", "1.1"));
    try testing.expectEqual(@as(i8, -1), try cmpStr("1.1", "1.1-beta"));
    try testing.expectEqual(@as(i8, -1), try cmpStr("1.1", "1.1-rc1"));
}

test "加号视为 post-release" {
    try testing.expectEqual(@as(i8, 1), try cmpStr("1.0", "1.0+build1"));
}

test "nightly 默认相等" {
    try testing.expectEqual(@as(i8, 0), try cmpStr("nightly", "nightly"));
}

test "下划线段" {
    try testing.expectEqual(@as(i8, 1), try cmpStr("1.0_1", "1.0_2"));
}

test "字母与数字混排" {
    // 已用 PowerShell 的 Compare-Version 实测对齐：
    //   Compare-Version -ReferenceVersion 1.0rc2 -DifferenceVersion 1.0rc10 => 1
    try testing.expectEqual(@as(i8, 1), try cmpStr("1.0rc1", "1.0rc2"));
    try testing.expectEqual(@as(i8, 1), try cmpStr("1.0rc2", "1.0rc10"));
    try testing.expectEqual(@as(i8, -1), try cmpStr("1.0rc10", "1.0rc2"));
}

test "真实版本号（对齐 PS 实测）" {
    try testing.expectEqual(@as(i8, -1), try cmpStr("22.1.0", "22.0.9"));
    try testing.expectEqual(@as(i8, -1), try cmpStr("0.6.0", "0.5.3"));
    try testing.expectEqual(@as(i8, 1), try cmpStr("2024.1", "2024.10"));
    try testing.expectEqual(@as(i8, 1), try cmpStr("1.2.3", "1.2.3.4"));
}

test "分段数不同" {
    try testing.expectEqual(@as(i8, 1), try cmpStr("1.0", "1.0.1"));
    try testing.expectEqual(@as(i8, -1), try cmpStr("1.0.1", "1.0"));
}

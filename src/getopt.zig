//! 对齐 lib/getopt.ps1 的参数解析器。
const std = @import("std");

/// 选项规格：短选项（带冒号表示需要参数）与长选项（带 = 表示需要参数）。
pub const Spec = struct {
    short: []const u8 = "",
    long: []const []const u8 = &.{},
};

/// 一个选项键值对。
pub const Entry = struct { key: []u8, value: []u8 };

/// 解析结果。
pub const Result = struct {
    opts: std.array_list.Managed(Entry),
    rem: [][]const u8,
    err: ?[]u8 = null,

    pub fn deinit(self: *Result, allocator: std.mem.Allocator) void {
        for (self.opts.items) |e| {
            allocator.free(e.key);
            allocator.free(e.value);
        }
        self.opts.deinit();
        for (self.rem) |r| allocator.free(r);
        allocator.free(self.rem);
        if (self.err) |e| allocator.free(e);
    }

    /// 取选项值（不存在返回 null）。
    pub fn get(self: Result, name: []const u8) ?[]const u8 {
        for (self.opts.items) |e| {
            if (std.mem.eql(u8, e.key, name)) return e.value;
        }
        return null;
    }

    /// 布尔开关是否出现。
    pub fn has(self: Result, name: []const u8) bool {
        return self.get(name) != null;
    }
};

/// 写入一个选项，同名覆盖旧值。
fn addOpt(allocator: std.mem.Allocator, opts: *std.array_list.Managed(Entry), key: []u8, value: []u8) !void {
    for (opts.items) |*e| {
        if (std.mem.eql(u8, e.key, key)) {
            allocator.free(e.value);
            e.value = value;
            allocator.free(key);
            return;
        }
    }
    try opts.append(.{ .key = key, .value = value });
}

/// 打包错误结果（rem 转为切片）。
fn fail(allocator: std.mem.Allocator, opts: std.array_list.Managed(Entry), rem: *std.array_list.Managed([]const u8), comptime msg: []const u8, args: anytype) !Result {
    var r = Result{ .opts = opts, .rem = try rem.toOwnedSlice() };
    r.err = try std.fmt.allocPrint(allocator, msg, args);
    return r;
}

/// 解析 argv。调用方负责释放。
pub fn parse(allocator: std.mem.Allocator, argv: []const []const u8, spec: Spec) !Result {
    var opts = std.array_list.Managed(Entry).init(allocator);
    var rem = std.array_list.Managed([]const u8).init(allocator);
    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (std.mem.eql(u8, arg, "--") or std.mem.eql(u8, arg, "--%")) {
            if (i + 1 < argv.len) {
                for (argv[i + 1 ..]) |a| try rem.append(try allocator.dupe(u8, a));
            }
            break;
        } else if (std.mem.startsWith(u8, arg, "--")) {
            const name = arg[2..];
            var matched: ?[]const u8 = null;
            var value: ?[]const u8 = null;
            for (spec.long) |l| {
                const has_eq = std.mem.endsWith(u8, l, "=");
                const base = if (has_eq) l[0 .. l.len - 1] else l;
                if (std.mem.eql(u8, base, name)) {
                    matched = base;
                    if (has_eq) {
                        if (i + 1 >= argv.len) {
                            return fail(allocator, opts, &rem, "Option --{s} requires an argument.", .{name});
                        }
                        i += 1;
                        value = argv[i];
                    }
                    break;
                }
            }
            if (matched) |m| {
                const k = try allocator.dupe(u8, m);
                const v = if (value) |vv| try allocator.dupe(u8, vv) else try allocator.dupe(u8, "true");
                try addOpt(allocator, &opts, k, v);
            } else {
                return fail(allocator, opts, &rem, "Option --{s} not recognized.", .{name});
            }
        } else if (arg.len > 1 and arg[0] == '-') {
            var j: usize = 1;
            while (j < arg.len) : (j += 1) {
                const letter = arg[j];
                var found = false;
                var needs: usize = 0;
                for (spec.short, 0..) |c, si| {
                    if (c == ':') continue;
                    if (c == letter) {
                        found = true;
                        if (si + 1 < spec.short.len and spec.short[si + 1] == ':') needs = 1;
                        break;
                    }
                }
                if (!found) {
                    return fail(allocator, opts, &rem, "Option -{c} not recognized.", .{letter});
                }
                if (needs == 1) {
                    if (j != arg.len - 1 or i == argv.len - 1) {
                        return fail(allocator, opts, &rem, "Option -{c} requires an argument.", .{letter});
                    }
                    const k = try allocator.dupe(u8, &[_]u8{letter});
                    i += 1;
                    try addOpt(allocator, &opts, k, try allocator.dupe(u8, argv[i]));
                    break;
                } else {
                    const k = try allocator.dupe(u8, &[_]u8{letter});
                    try addOpt(allocator, &opts, k, try allocator.dupe(u8, "true"));
                }
            }
        } else {
            try rem.append(try allocator.dupe(u8, arg));
        }
    }
    return .{ .opts = opts, .rem = try rem.toOwnedSlice() };
}

//! shim 直出子命令的参数解析与 shim 查找辅助。
const std = @import("std");
const utils = @import("../../utils.zig");

/// 解析结果：global 开关和按出现顺序收集的位置参数。
pub const Parsed = struct {
    global: bool = false,
    positions: []const []const u8,
};

/// 解析结果联合：成功或错误文案（对齐 getopt 的错误输出）。
pub const Result = union(enum) {
    ok: Parsed,
    err: []const u8,
};

/// 解析 shim 的参数，支持 --/--% 终止符和 -g/--global。
pub fn parse(allocator: std.mem.Allocator, args: []const []const u8) !Result {
    var list = std.array_list.Managed([]const u8).init(allocator);
    errdefer list.deinit();
    var global = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--") or std.mem.eql(u8, a, "--%")) {
            if (i + 1 < args.len) try list.appendSlice(args[i + 1 ..]);
            break;
        } else if (std.mem.startsWith(u8, a, "--")) {
            const name = a[2..];
            if (std.mem.eql(u8, name, "global")) {
                global = true;
            } else {
                return .{ .err = try std.fmt.allocPrint(allocator, "Option --{s} not recognized.", .{name}) };
            }
        } else if (a.len > 1 and a[0] == '-') {
            var j: usize = 1;
            while (j < a.len) : (j += 1) {
                if (a[j] == 'g') {
                    global = true;
                } else {
                    return .{ .err = try std.fmt.allocPrint(allocator, "Option -{c} not recognized.", .{a[j]}) };
                }
            }
        } else {
            try list.append(a);
        }
    }
    return .{ .ok = .{ .global = global, .positions = try list.toOwnedSlice() } };
}

/// 查找 shim 主文件（先 .shim 再 .ps1），对齐 Get-ShimPath。
pub fn findShimPath(allocator: std.mem.Allocator, io: std.Io, dir: []const u8, name: []const u8) !?[]u8 {
    for ([_][]const u8{ ".shim", ".ps1" }) |ext| {
        const p = try std.fmt.allocPrint(allocator, "{s}\\{s}{s}", .{ dir, name, ext });
        if (utils.pathExists(io, p)) return p;
        allocator.free(p);
    }
    return null;
}

/// 取 shim 目标路径（对齐 Get-ShimTarget）。读不到返回 null。
pub fn shimTarget(allocator: std.mem.Allocator, io: std.Io, shim_path: []const u8) !?[]u8 {
    const text = utils.readFileOwned(allocator, io, shim_path, 1 << 20) catch return null;
    defer allocator.free(text);
    var target: ?[]const u8 = null;
    if (std.ascii.endsWithIgnoreCase(shim_path, ".shim")) {
        const line_end = std.mem.indexOfAny(u8, text, "\r\n") orelse text.len;
        const first = text[0..line_end];
        var s = first;
        if (std.mem.startsWith(u8, s, "path = ")) s = s[7..];
        // 去掉引号
        var out = std.array_list.Managed(u8).init(allocator);
        for (s) |c| {
            if (c != '"') try out.append(c);
        }
        target = try out.toOwnedSlice();
    } else {
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |raw_line| {
            const line = std.mem.trimEnd(u8, raw_line, "\r");
            if (std.mem.startsWith(u8, line, "@rem ") or std.mem.startsWith(u8, line, "#")) {
                var v = line;
                if (std.mem.startsWith(u8, v, "@rem")) v = v[4..] else v = v[1..];
                v = std.mem.trimStart(u8, v, " \t");
                if (v.len > 0) {
                    target = try allocator.dupe(u8, v);
                    break;
                }
            }
        }
        if (target == null) {
            // 退化为找最后一个引号包裹的内容
            var last: ?[]const u8 = null;
            var idx: usize = 0;
            while (idx < text.len) : (idx += 1) {
                if (text[idx] == '"' or text[idx] == '\'') {
                    const start = idx + 1;
                    var end = start;
                    while (end < text.len and text[end] != text[idx]) : (end += 1) {}
                    if (end < text.len) {
                        const cand = text[start..end];
                        if (std.mem.indexOfAny(u8, cand, "@&") == null) last = cand;
                        idx = end;
                    }
                }
            }
            if (last) |l| target = try allocator.dupe(u8, l);
        }
    }
    const t = target orelse return null;
    defer allocator.free(t);
    if (t.len == 0) return null;
    if (!utils.pathExists(io, t)) {
        if (utils.containsIgnoreCase(t, "\\Sysnative\\")) {
            const fixed = try std.mem.replaceOwned(u8, allocator, t, "\\Sysnative\\", "\\System32\\");
            defer allocator.free(fixed);
            if (utils.pathExists(io, fixed)) return try allocator.dupe(u8, fixed);
        }
        return null;
    }
    const resolved = std.Io.Dir.realPathFileAlloc(.cwd(), io, t, allocator) catch return try allocator.dupe(u8, t);
    return resolved;
}

/// 在 PATH 中查找可执行文件（对齐 Get-Command -CommandType Application）。
pub fn findInPath(allocator: std.mem.Allocator, io: std.Io, path_env: []const u8, name: []const u8) !?[]u8 {
    const pathext = try allocator.dupe(u8, ".COM;.EXE;.BAT;.CMD");
    defer allocator.free(pathext);
    var it = std.mem.splitScalar(u8, path_env, ';');
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        if (std.mem.indexOfScalar(u8, name, '.') != null) {
            const cand = try std.fs.path.join(allocator, &[_][]const u8{ dir, name });
            if (utils.pathExists(io, cand)) return cand;
            allocator.free(cand);
        }
        var eit = std.mem.splitScalar(u8, pathext, ';');
        while (eit.next()) |ext| {
            const fname = try std.fmt.allocPrint(allocator, "{s}{s}", .{ name, ext });
            defer allocator.free(fname);
            const cand = try std.fs.path.join(allocator, &[_][]const u8{ dir, fname });
            if (utils.pathExists(io, cand)) return cand;
            allocator.free(cand);
        }
    }
    return null;
}

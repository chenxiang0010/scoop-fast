//! scoop create，对齐 libexec/scoop-create.ps1（交互式生成 manifest）。
const std = @import("std");
const utils = @import("../utils.zig");
const console = @import("../console.zig");
const win32 = @import("../win32.zig");

/// 把字符串转义成 JSON 字符串内容。
fn jsonEscape(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    var out = std.array_list.Managed(u8).init(allocator);
    for (s) |c| {
        switch (c) {
            '"' => try out.appendSlice("\\\""),
            '\\' => try out.appendSlice("\\\\"),
            '\n' => try out.appendSlice("\\n"),
            '\r' => try out.appendSlice("\\r"),
            '\t' => try out.appendSlice("\\t"),
            else => try out.append(c),
        }
    }
    return out.toOwnedSlice();
}

/// 从 stdin 按行读取输入。
const StdinLines = struct {
    data: []u8,
    pos: usize = 0,

    /// 取下一行（不含换行符），EOF 返回 null。
    fn next(self: *StdinLines) ?[]const u8 {
        if (self.pos >= self.data.len) return null;
        const start = self.pos;
        while (self.pos < self.data.len and self.data[self.pos] != '\n' and self.data[self.pos] != '\r') : (self.pos += 1) {}
        const line = self.data[start..self.pos];
        while (self.pos < self.data.len and (self.data[self.pos] == '\r' or self.data[self.pos] == '\n')) : (self.pos += 1) {}
        return line;
    }
};

/// 列出候选项并读取选择，对齐 choose_item。
fn chooseItem(allocator: std.mem.Allocator, lines: *StdinLines, items: []const []const u8, out: *std.Io.Writer) !?[]u8 {
    for (items, 0..) |it, i| {
        try out.print("{d}) {s}\r\n", .{ i + 1, it });
    }
    const sel = lines.next() orelse return null;
    const trimmed = std.mem.trim(u8, sel, " \t");
    if (trimmed.len == 1 and (std.ascii.isDigit(trimmed[0]) or trimmed[0] == '+')) {
        const d = trimmed[0] - '0';
        var idx: usize = undefined;
        if (d == 0) {
            if (items.len == 0) return null;
            idx = items.len - 1;
        } else {
            idx = d - 1;
        }
        if (idx < items.len) return try allocator.dupe(u8, items[idx]);
        return null;
    }
    return try allocator.dupe(u8, sel);
}

/// 主入口。
pub fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const utils.Environ,
    rest: []const []const u8,
    out: *std.Io.Writer,
) !u8 {
    _ = environ;
    const url = if (rest.len > 0) rest[0] else "";
    if (url.len == 0) {
        // 无参数显示帮助
        try console.err(out, "Usage: scoop create <url>", .{});
        return 0;
    }
    // 解析 URL 的 pathandquery 并去掉开头的 /
    var pq: []const u8 = url;
    if (std.mem.indexOf(u8, pq, "://")) |idx| {
        const after = pq[idx + 3 ..];
        if (std.mem.indexOfAny(u8, after, "/?")) |s| {
            pq = after[s..];
        } else {
            pq = "";
        }
    }
    if (pq.len > 0 and pq[0] == '/') pq = pq[1..];
    if (std.mem.indexOfScalar(u8, pq, '#')) |h| pq = pq[0..h];
    var items = std.array_list.Managed([]const u8).init(allocator);
    defer items.deinit();
    var it = std.mem.splitScalar(u8, pq, '/');
    while (it.next()) |seg| try items.append(seg);

    const stdin_data = try win32.readStdinAll(allocator);
    defer allocator.free(stdin_data);
    var lines = StdinLines{ .data = stdin_data };

    const name_opt = try chooseItem(allocator, &lines, items.items, out);
    defer if (name_opt) |n| allocator.free(n);
    var name: []u8 = undefined;
    if (name_opt) |n| {
        if (n.len > 0) {
            name = try allocator.dupe(u8, n);
        } else {
            const last = if (items.items.len > 0) items.items[items.items.len - 1] else "";
            const dot = std.mem.lastIndexOfScalar(u8, last, '.');
            name = try allocator.dupe(u8, if (dot) |d| last[0..d] else last);
        }
    } else {
        const last = if (items.items.len > 0) items.items[items.items.len - 1] else "";
        const dot = std.mem.lastIndexOfScalar(u8, last, '.');
        name = try allocator.dupe(u8, if (dot) |d| last[0..d] else last);
    }
    defer allocator.free(name);
    const version_opt = try chooseItem(allocator, &lines, items.items, out);
    defer if (version_opt) |v| allocator.free(v);

    const esc_url = try jsonEscape(allocator, url);
    defer allocator.free(esc_url);
    var json = std.Io.Writer.Allocating.init(allocator);
    defer json.deinit();
    try json.writer.print("{{\r\n  \"version\": ", .{});
    if (version_opt) |v| {
        const ev = try jsonEscape(allocator, v);
        defer allocator.free(ev);
        try json.writer.print("\"{s}\"", .{ev});
    } else {
        try json.writer.writeAll("null");
    }
    try json.writer.print(",\r\n  \"url\": \"{s}\",\r\n", .{esc_url});
    try json.writer.writeAll("  \"depends\": \"\",\r\n  \"bin\": \"\",\r\n  \"homepage\": \"\",\r\n  \"hash\": \"\",\r\n  \"license\": \"\",\r\n  \"extract_dir\": \"\"\r\n}\r\n");

    const fname = try std.fmt.allocPrint(allocator, "{s}.json", .{name});
    defer allocator.free(fname);
    const f = std.Io.Dir.createFileAbsolute(io, fname, .{ .truncate = true }) catch {
        try console.err(out, "Could not create '{s}'.", .{fname});
        return 1;
    };
    defer f.close(io);
    try f.writeStreamingAll(io, json.written());
    const cwd = std.Io.Dir.realPathFileAlloc(.cwd(), io, ".", allocator) catch try allocator.dupe(u8, ".");
    defer allocator.free(cwd);
    const full = try std.fs.path.join(allocator, &[_][]const u8{ cwd, fname });
    defer allocator.free(full);
    try out.print("Created '{s}'.\r\n", .{full});
    return 0;
}

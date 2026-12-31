//! scoop cat：输出指定 manifest 的美化 JSON（对齐 libexec/scoop-cat.ps1）。
const std = @import("std");
const utils = @import("../utils.zig");
const env = @import("../env.zig");
const paths_mod = @import("../paths.zig");
const manifest_lookup = @import("../manifest_lookup.zig");
const pretty = @import("../out/pretty_json.zig");
const json = @import("../out/json.zig");

/// 尝试用 bat 美化输出（配置了 cat_style 时）。成功返回 true 并写入 out。
fn tryBat(allocator: std.mem.Allocator, io: std.Io, pretty_text: []const u8, style: []const u8, out: *std.Io.Writer) !bool {
    const argv = [_][]const u8{ "bat", "--no-paging", "--style", style, "--language", "json" };
    var child = std.process.spawn(io, .{
        .argv = &argv,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
        .create_no_window = true,
    }) catch return false;
    if (child.stdin) |stdin_file| {
        stdin_file.writeStreamingAll(io, pretty_text) catch {};
        stdin_file.close(io);
        child.stdin = null;
    }
    var stdout_buf = std.Io.Writer.Allocating.init(allocator);
    defer stdout_buf.deinit();
    if (child.stdout) |stdout_file| {
        var buf: [8192]u8 = undefined;
        while (true) {
            const streams: []const []u8 = &.{&buf};
            const n = stdout_file.readStreaming(io, streams) catch break;
            if (n == 0) break;
            try stdout_buf.writer.writeAll(buf[0..n]);
        }
        stdout_file.close(io);
        child.stdout = null;
    }
    if (child.stderr) |stderr_file| {
        stderr_file.close(io);
        child.stderr = null;
    }
    _ = child.wait(io) catch {};
    if (stdout_buf.written().len == 0) return false;
    try out.writeAll(stdout_buf.written());
    return true;
}

/// 主入口。
pub fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const utils.Environ,
    rest: []const []const u8,
    out: *std.Io.Writer,
) !u8 {
    if (rest.len == 0 or rest[0].len == 0) {
        try json.writeFailure(out, "<app> missing");
        return 0;
    }
    const app = rest[0];
    const debug = utils.DebugLogger.init(io, false);
    var root = try env.resolveRoot(allocator, io, environ, debug);
    defer root.deinit();
    var p = try paths_mod.Paths.init(allocator, root);
    defer p.deinit();
    var res = try manifest_lookup.resolve(allocator, io, environ, p, app);
    defer res.deinit();
    const m = res.manifest orelse {
        // 找不到 manifest 时交给原生 abort，保证错误文案与退出码一致
        try json.writeFailure(out, "manifest not found");
        return 0;
    };
    var buf = std.Io.Writer.Allocating.init(allocator);
    defer buf.deinit();
    try pretty.writePretty(allocator, &buf.writer, m.value);
    var text_buf: ?std.Io.Writer.Allocating = null;
    defer if (text_buf) |*tb| tb.deinit();
    var final_text: []const u8 = buf.written();
    const style = env.configGetString(allocator, root, "cat_style");
    if (style) |s| {
        if (s.len > 0) {
            text_buf = std.Io.Writer.Allocating.init(allocator);
            if (try tryBat(allocator, io, buf.written(), s, &text_buf.?.writer)) {
                final_text = text_buf.?.written();
            } else {
                text_buf.?.deinit();
                text_buf = null;
            }
        }
    }
    try writeTextWithPreamble(out, final_text, res.warnings.items);
    return 0;
}

/// 输出带 preamble 警告的 text 信封（hook 先打印警告再返回文本）。
fn writeTextWithPreamble(out: *std.Io.Writer, text: []const u8, warnings: []const []u8) !void {
    try out.writeAll("{\"ok\":true,\"preamble\":[");
    for (warnings, 0..) |w, i| {
        if (i > 0) try out.writeByte(',');
        try out.writeAll("{\"text\":");
        try json.writeJsonString(out, w);
        try out.writeAll(",\"color\":\"darkyellow\"}");
    }
    try out.writeAll("],\"text\":");
    try json.writeJsonString(out, text);
    try out.writeAll("}\n");
}

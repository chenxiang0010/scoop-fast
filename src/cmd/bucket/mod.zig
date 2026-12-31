//! scoop bucket 的 Zig 实现（目前覆盖只读的 list / known）。
const std = @import("std");
const utils = @import("../../utils.zig");
const env = @import("../../env.zig");
const paths_mod = @import("../../paths.zig");
const json = @import("../../out/json.zig");
const bucket_info = @import("../../bucket_info.zig");
const ts = @import("../../ts.zig");

/// bucket list 子命令：对齐 lib/buckets.ps1 的 list_buckets。
fn listCmd(allocator: std.mem.Allocator, io: std.Io, environ: *const utils.Environ, p: paths_mod.Paths, out: *std.Io.Writer) !u8 {
    const user_home = utils.getEnv(environ, "USERPROFILE") orelse "";
    const infos = try bucket_info.collect(allocator, io, environ, p, user_home);
    defer bucket_info.freeInfos(allocator, infos);
    var buf = std.Io.Writer.Allocating.init(allocator);
    defer buf.deinit();
    const w = &buf.writer;
    try w.writeByte('[');
    for (infos, 0..) |info, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"Name\":");
        try json.writeJsonString(w, info.name);
        try w.writeAll(",\"Source\":");
        try json.writeJsonString(w, info.source);
        try w.writeAll(",\"Updated\":");
        try ts.writeIso(w, info.updated);
        try w.print(",\"Manifests\":{d}}}", .{info.manifests});
    }
    try w.writeByte(']');
    try json.writeSuccess(out, null, &.{}, buf.written());
    return 0;
}

/// bucket known 子命令：对齐 lib/buckets.ps1 的 known_buckets。
fn knownCmd(allocator: std.mem.Allocator, io: std.Io, p: paths_mod.Paths, out: *std.Io.Writer) !u8 {
    const names = try bucket_info.knownNames(allocator, io, p);
    defer {
        for (names) |n| allocator.free(n);
        allocator.free(names);
    }
    var buf = std.Io.Writer.Allocating.init(allocator);
    defer buf.deinit();
    const w = &buf.writer;
    try w.writeByte('[');
    for (names, 0..) |n, i| {
        if (i > 0) try w.writeByte(',');
        try json.writeJsonString(w, n);
    }
    try w.writeByte(']');
    try json.writeSuccess(out, null, &.{}, buf.written());
    return 0;
}

/// 主入口：解析 bucket 子命令。
pub fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const utils.Environ,
    rest: []const []const u8,
    out: *std.Io.Writer,
) !u8 {
    if (rest.len == 0) {
        try json.writeFailure(out, "subcommand missing");
        return 0;
    }
    const sub = rest[0];
    if (!std.ascii.eqlIgnoreCase(sub, "list") and !std.ascii.eqlIgnoreCase(sub, "known") and
        !std.ascii.eqlIgnoreCase(sub, "add") and !std.ascii.eqlIgnoreCase(sub, "rm"))
    {
        // 未知子命令交给原生
        try json.writeFailure(out, "bucket subcommand not implemented");
        return 0;
    }
    const debug = utils.DebugLogger.init(io, false);
    var root = try env.resolveRoot(allocator, io, environ, debug);
    defer root.deinit();
    var p = try paths_mod.Paths.init(allocator, root);
    defer p.deinit();
    if (std.ascii.eqlIgnoreCase(sub, "list")) {
        return listCmd(allocator, io, environ, p, out);
    }
    if (std.ascii.eqlIgnoreCase(sub, "known")) {
        return knownCmd(allocator, io, p, out);
    }
    if (std.ascii.eqlIgnoreCase(sub, "add")) {
        if (rest.len < 2 or rest[1].len == 0) {
            try @import("../../console.zig").err(out, "<name> missing", .{});
            try out.writeAll("usage: scoop bucket add <name> [<repo>]\r\n");
            return 1;
        }
        const repo: ?[]const u8 = if (rest.len >= 3) rest[2] else null;
        return @import("add.zig").run(allocator, io, environ, root, p, rest[1], repo, out);
    }
    if (rest.len < 2 or rest[1].len == 0) {
        try @import("../../console.zig").err(out, "<name> missing", .{});
        try out.writeAll("usage: scoop bucket rm <name>\r\n");
        return 1;
    }
    return @import("rm.zig").run(allocator, io, root, p, rest[1], out);
}

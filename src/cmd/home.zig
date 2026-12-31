//! scoop home：打开 app 的 homepage（对齐 libexec/scoop-home.ps1）。
const std = @import("std");
const utils = @import("../utils.zig");
const env = @import("../env.zig");
const paths_mod = @import("../paths.zig");
const manifest_lookup = @import("../manifest_lookup.zig");
const win32 = @import("../win32.zig");
const json = @import("../out/json.zig");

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
        try json.writeFailure(out, "manifest not found");
        return 0;
    };
    const homepage = m.str("homepage") orelse "";
    if (homepage.len == 0) {
        try json.writeFailure(out, "homepage not found");
        return 0;
    }
    _ = win32.shellOpen(homepage);
    var pre = std.array_list.Managed(json.PreambleLine).init(allocator);
    defer pre.deinit();
    for (res.warnings.items) |w| try pre.append(.{ .text = w, .color = .darkyellow });
    try json.writeSuccess(out, null, pre.items, "null");
    return 0;
}

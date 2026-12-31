//! scoop prefix 的 Zig 实现。
//!
//! 对齐 libexec/scoop-prefix.ps1 + lib/core.ps1 的 currentdir / appdir：
//!   - 先找本地 apps/<app>, 再找全局
//!   - NO_JUNCTION 时用 Select-CurrentVersion 选版本目录，否则用 current
const std = @import("std");
const utils = @import("../utils.zig");
const env = @import("../env.zig");
const paths_mod = @import("../paths.zig");
const install_info = @import("../install_info.zig");
const json = @import("../out/json.zig");

/// 找 app 的目录：先本地后全局，返回存在的目录路径。
/// 对齐 libexec/scoop-prefix.ps1 的 currentdir + Test-Path 回退逻辑。
fn findAppPath(
    allocator: std.mem.Allocator,
    io: std.Io,
    p: paths_mod.Paths,
    app: []const u8,
    no_junction: bool,
) !?[]u8 {
    const use_version = no_junction and !std.ascii.eqlIgnoreCase(app, "scoop");
    for ([_]bool{ false, true }) |global| {
        const app_dir = try p.appDir(allocator, app, global);
        defer allocator.free(app_dir);
        if (!utils.pathExists(io, app_dir)) continue;
        if (use_version) {
            const version = try install_info.selectCurrentVersion(allocator, io, app_dir, true);
            if (version) |v| {
                defer allocator.free(v);
                const full = try std.fs.path.join(allocator, &[_][]const u8{ app_dir, v });
                if (utils.pathExists(io, full)) return full;
                allocator.free(full);
            }
            continue;
        }
        const current = try std.fs.path.join(allocator, &[_][]const u8{ app_dir, "current" });
        if (utils.pathExists(io, current)) return current;
        allocator.free(current);
    }
    return null;
}

/// 主入口。
pub fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const utils.Environ,
    rest: []const []const u8,
    out: *std.Io.Writer,
) !u8 {
    const app = if (rest.len > 0) rest[0] else {
        try json.writeFailure(out, "<app> missing");
        return 1;
    };
    const debug = utils.DebugLogger.init(io, false);
    var root = try env.resolveRoot(allocator, io, environ, debug);
    defer root.deinit();
    var p = try paths_mod.Paths.init(allocator, root);
    defer p.deinit();
    const no_junction = env.configGetBool(allocator, root, "no_junction");
    const found = try findAppPath(allocator, io, p, app, no_junction);
    if (found) |path| {
        defer allocator.free(path);
        try json.writeText(out, path);
        return 0;
    }
    // 找不到时交给原生报 abort，保证错误文案一致
    try json.writeFailure(out, "Could not find app path");
    return 1;
}

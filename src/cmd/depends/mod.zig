//! scoop depends 的 Zig 实现。
//!
//! 对齐 libexec/scoop-depends.ps1 + lib/depends.ps1 的 Get-Dependency：
//!   - 后序遍历（依赖在前，目标 app 在最后）
//!   - 循环依赖检测
//!   - 顺带补齐安装辅助包（7zip/lessmsi/innounp/dark）
//!   - 输出 Source/Name 两列
//!
//! 求解逻辑在 resolver.zig，辅助包判定在 helpers.zig，本文件只负责
//! 解析参数、驱动求解、把结果渲染成 Source/Name 两列。

const std = @import("std");
const utils = @import("../../utils.zig");
const env = @import("../../env.zig");
const paths_mod = @import("../../paths.zig");
const arch_mod = @import("../../arch.zig");
const json = @import("../../out/json.zig");
const Resolver = @import("resolver.zig").Resolver;

/// 主入口。
pub fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const utils.Environ,
    rest: []const []const u8,
    out: *std.Io.Writer,
) !u8 {
    const debug = utils.DebugLogger.init(io, false);

    var app_name: ?[]const u8 = null;
    var arch_opt: ?[]const u8 = null;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const a = rest[i];
        if (std.mem.eql(u8, a, "-a") or std.mem.eql(u8, a, "--arch")) {
            if (i + 1 < rest.len) {
                arch_opt = rest[i + 1];
                i += 1;
            }
        } else if (std.mem.startsWith(u8, a, "--arch=")) {
            arch_opt = a["--arch=".len..];
        } else if (app_name == null and !std.mem.startsWith(u8, a, "-")) {
            app_name = a;
        }
    }

    const query = app_name orelse {
        try json.writeFailure(out, "<app> missing");
        return 1;
    };

    var root = try env.resolveRoot(allocator, io, environ, debug);
    defer root.deinit();
    var p = try paths_mod.Paths.init(allocator, root);
    defer p.deinit();

    // 架构：命令行 > 配置 > 系统默认
    const arch = if (arch_opt) |a| a else arch_mod.defaultArchitecture(allocator, root, environ).name();

    var warnings = std.array_list.Managed([]u8).init(allocator);
    defer {
        for (warnings.items) |w| allocator.free(w);
        warnings.deinit();
    }
    var resolver = Resolver{
        .allocator = allocator,
        .io = io,
        .p = p,
        .root = root,
        .arch = arch,
        .resolved = std.array_list.Managed([]const u8).init(allocator),
        .unresolved = std.array_list.Managed([]const u8).init(allocator),
        .owned = std.array_list.Managed([]u8).init(allocator),
        .debug = debug,
        .warnings = &warnings,
    };
    defer resolver.deinit();

    if (!try resolver.resolve(query)) {
        try json.writeFailure(out, "manifest not found or circular dependency");
        return 1;
    }

    // 输出：每项拆成 Source/Name
    var items = std.Io.Writer.Allocating.init(allocator);
    defer items.deinit();
    const w = &items.writer;

    try w.writeAll("[");
    for (resolver.resolved.items, 0..) |entry, idx| {
        if (idx > 0) try w.writeAll(",");
        // url 形式（含 http 或反斜杠）当 Source 用，Name 取文件名
        var source: []const u8 = entry;
        var name: []const u8 = entry;
        if (std.mem.startsWith(u8, entry, "http://") or std.mem.startsWith(u8, entry, "https://")) {
            const base = std.fs.path.basename(entry);
            name = if (std.mem.lastIndexOfScalar(u8, base, '.')) |dot| base[0..dot] else base;
        } else if (std.mem.indexOfScalar(u8, entry, '/')) |slash| {
            source = entry[0..slash];
            name = entry[slash + 1 ..];
        }
        try w.writeAll("{\"Source\":");
        try json.writeJsonString(w, source);
        try w.writeAll(",\"Name\":");
        try json.writeJsonString(w, name);
        try w.writeAll("}");
    }
    try w.writeAll("]");

    var preamble = std.array_list.Managed(json.PreambleLine).init(allocator);
    defer preamble.deinit();
    for (warnings.items) |wmsg| try preamble.append(.{ .text = wmsg, .color = .darkyellow });
    try json.writeSuccess(out, null, preamble.items, items.written());
    return 0;
}

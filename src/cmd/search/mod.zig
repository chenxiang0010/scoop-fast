//! scoop search 的 Zig 实现。
//!
//! 参考 shilangyu/scoop-search 的结构，语义对齐 libexec/scoop-search.ps1 的本地搜索部分：
//!   - 查询按 PowerShell 的 `Regex`（IgnoreCase）解释
//!   - 先匹配 app 名；名字不中时再匹配 manifest 里 bin 的文件名/别名
//!   - 命中 bin 时输出 Binaries 列（多个用 " | " 连接）
//!   - 有结果时先打印 "Results from local buckets..."
//!
//! 并行策略：先把所有 bucket 的 manifest 文件收集成一张扁平列表，再按文件并行匹配。
//! 早先是按 bucket 并行，但 cmontage + spc 占了 84% 的文件，16 核只用得上 2 核。
//!
//! 差异：不复刻 search_remotes（要 GitHub API，且只在本地零命中时才跑）。

const std = @import("std");
const utils = @import("../../utils.zig");
const env = @import("../../env.zig");
const paths_mod = @import("../../paths.zig");
const buckets = @import("../../buckets.zig");
const regex = @import("../../regex.zig");
const json = @import("../../out/json.zig");
const parallel = @import("../../parallel.zig");
const scan_bucket = @import("bucket.zig");
const Hit = @import("bucket.zig").Hit;

/// 主入口。
pub fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const utils.Environ,
    rest: []const []const u8,
    out: *std.Io.Writer,
) !u8 {
    const debug = utils.DebugLogger.init(io, false);

    // 查询词：第一个非 - 开头的参数；没有则等价于匹配全部
    var query: ?[]const u8 = null;
    for (rest) |a| {
        if (std.mem.startsWith(u8, a, "-")) continue;
        query = a;
        break;
    }
    const pattern_text = query orelse "";

    var root = try env.resolveRoot(allocator, io, environ, debug);
    defer root.deinit();
    var p = try paths_mod.Paths.init(allocator, root);
    defer p.deinit();

    var pattern = regex.compile(allocator, pattern_text) catch {
        try json.writeFailure(out, "invalid regular expression");
        return 1;
    };
    defer pattern.deinit();

    const names = try buckets.listBuckets(allocator, io, p);
    defer {
        for (names) |n| allocator.free(n);
        allocator.free(names);
    }

    // 第一阶段：每个 bucket 一个任务，只 readdir 收集 *.json（不读文件内容）
    const lists = try allocator.alloc(std.array_list.Managed(scan_bucket.FileRef), names.len);
    defer allocator.free(lists);
    for (lists) |*l| l.* = std.array_list.Managed(scan_bucket.FileRef).init(allocator);

    var collect_ctx = scan_bucket.CollectCtx{
        .allocator = allocator,
        .io = io,
        .p = p,
        .names = names,
        .lists = lists,
        .debug = debug,
    };
    try parallel.forEach(allocator, names.len, &collect_ctx, scan_bucket.collect);

    // 第二阶段：扁平化成一张文件表，顺序 = bucket 顺序 + bucket 内枚举顺序
    var files = std.array_list.Managed(scan_bucket.FileRef).init(allocator);
    defer {
        for (files.items) |f| allocator.free(f.path);
        files.deinit();
    }
    for (lists) |*l| {
        try files.appendSlice(l.items);
        l.deinit();
    }

    // 第三阶段：按文件并行匹配，每个下标只写一次
    const results = try allocator.alloc(?Hit, files.items.len);
    for (results) |*r| r.* = null;
    defer {
        for (results) |*r| if (r.*) |*h| h.deinit(allocator);
        allocator.free(results);
    }

    var match_ctx = scan_bucket.MatchCtx{
        .allocator = allocator,
        .io = io,
        .pattern = &pattern,
        .files = files.items,
        .results = results,
    };
    try parallel.forEach(allocator, files.items.len, &match_ctx, scan_bucket.matchFile);

    // 汇总：按文件表顺序输出（与原生一致）
    var total: usize = 0;
    for (results) |r| {
        if (r != null) total += 1;
    }

    var items = std.Io.Writer.Allocating.init(allocator);
    defer items.deinit();
    const w = &items.writer;
    try w.writeAll("[");
    var first = true;
    for (results, 0..) |r, i| {
        const h = r orelse continue;
        if (!first) try w.writeAll(",");
        first = false;
        try w.writeAll("{\"Name\":");
        try json.writeJsonString(w, h.name);
        try w.writeAll(",\"Version\":");
        try json.writeJsonString(w, h.version);
        try w.writeAll(",\"Source\":");
        try json.writeJsonString(w, names[files.items[i].bucket_idx]);
        try w.writeAll(",\"Binaries\":");
        try json.writeJsonString(w, h.binaries);
        try w.writeAll("}");
    }
    try w.writeAll("]");

    if (total == 0) {
        try json.writeFailure(out, "no matches found");
        return 1;
    }

    const preamble = [_]json.PreambleLine{
        .{ .text = "Results from local buckets...", .color = .none },
    };
    try json.writeSuccess(out, null, &preamble, items.written());
    return 0;
}

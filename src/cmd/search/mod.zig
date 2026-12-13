//! scoop search 的 Zig 实现。
//!
//! 参考 shilangyu/scoop-search 的结构（bucket 并行 + 每个 bucket 内部再并行），
//! 语义对齐 libexec/scoop-search.ps1 的本地搜索部分：
//!   - 查询按 PowerShell 的 `Regex`（IgnoreCase）解释
//!   - 先匹配 app 名；名字不中时再匹配 manifest 里 bin 的文件名/别名
//!   - 命中 bin 时输出 Binaries 列（多个用 " | " 连接）
//!   - 有结果时先打印 "Results from local buckets..."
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

    // 每个 bucket 一份结果槽，并行写互不干扰
    const slots = try allocator.alloc(scan_bucket.Slot, names.len);
    defer allocator.free(slots);
    for (slots) |*s| s.* = scan_bucket.Slot.init(allocator);

    var ctx = scan_bucket.Ctx{
        .allocator = allocator,
        .io = io,
        .p = p,
        .pattern = &pattern,
        .names = names,
        .slots = slots,
        .debug = debug,
    };
    try parallel.forEach(allocator, names.len, &ctx, scan_bucket.runOne);

    // 汇总：按 bucket 顺序拼接，bucket 内按名字排序（对齐 scoop-search 的 sortMatches）
    var total: usize = 0;
    for (slots) |*s| total += s.hits.items.len;

    var items = std.Io.Writer.Allocating.init(allocator);
    defer items.deinit();
    const w = &items.writer;
    try w.writeAll("[");
    var first = true;
    for (slots) |*s| {
        for (s.hits.items) |h| {
            if (!first) try w.writeAll(",");
            first = false;
            try w.writeAll("{\"Name\":");
            try json.writeJsonString(w, h.name);
            try w.writeAll(",\"Version\":");
            try json.writeJsonString(w, h.version);
            try w.writeAll(",\"Source\":");
            try json.writeJsonString(w, h.source);
            try w.writeAll(",\"Binaries\":");
            try json.writeJsonString(w, h.binaries);
            try w.writeAll("}");
        }
    }
    try w.writeAll("]");

    for (slots) |*s| s.deinit();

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

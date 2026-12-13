//! 扫描单个 bucket。参考 scoop-search 的 searchBucket：
//! 遍历目录里的 manifest，名字命中就直接记一条；
//! 名字不中再看 bin 的文件名/别名是否命中。
//!
//! 与参考实现的差异：这里用「每个 bucket 一个字符串池」代替
//! 「每线程独立分配器」，因为 bucket 数远小于 manifest 数，
//! 池子少且生命周期清晰，回收更简单。

const std = @import("std");
const utils = @import("../../utils.zig");
const paths_mod = @import("../../paths.zig");
const buckets = @import("../../buckets.zig");
const regex = @import("../../regex.zig");
const fields_mod = @import("fields.zig");
const extractFields = fields_mod.extract;

/// 一条搜索结果。
pub const Hit = struct {
    name: []const u8,
    version: []const u8,
    source: []const u8,
    /// bin 命中的文件名，多个用 " | " 连接；名字命中时为空
    binaries: []const u8,
};

/// 单个 bucket 的结果槽。
pub const Slot = struct {
    hits: std.array_list.Managed(Hit),
    /// 本 bucket 分配的所有字符串，统一在这里释放
    pool: std.array_list.Managed([]u8),

    pub fn init(allocator: std.mem.Allocator) Slot {
        return .{
            .hits = std.array_list.Managed(Hit).init(allocator),
            .pool = std.array_list.Managed([]u8).init(allocator),
        };
    }

    pub fn deinit(self: *Slot) void {
        for (self.pool.items) |s| self.hits.allocator.free(s);
        self.pool.deinit();
        self.hits.deinit();
    }
};

/// 并行扫描的上下文。
pub const Ctx = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    p: paths_mod.Paths,
    pattern: *const regex.Pattern,
    names: [][]const u8,
    slots: []Slot,
    debug: utils.DebugLogger,
};

/// 扫描第 idx 个 bucket（在线程里跑）。
pub fn runOne(ctx: *Ctx, idx: usize) void {
    const allocator = ctx.allocator;
    const io = ctx.io;
    const bucket_name = ctx.names[idx];

    const dir_path = buckets.bucketDir(allocator, io, ctx.p, bucket_name) catch return;
    defer allocator.free(dir_path);

    var dir = std.Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(io);

    // 不排序：原生 scoop search 按文件枚举顺序输出，排序反而会造成差异
    walk(ctx, idx, dir_path, &dir, 0);
}

/// 递归遍历目录。深度上限与 buckets.manifestPath 一致。
fn walk(ctx: *Ctx, idx: usize, dir_path: []const u8, dir: *std.Io.Dir, depth: usize) void {
    if (depth > 3) return;
    const allocator = ctx.allocator;
    const io = ctx.io;

    var subdirs = std.array_list.Managed([]u8).init(allocator);
    defer {
        for (subdirs.items) |s| allocator.free(s);
        subdirs.deinit();
    }

    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind == .directory) {
            // 跳过 deprecated 目录：那里的 app 已下架，不该出现在搜索结果里
            if (std.mem.eql(u8, entry.name, "deprecated")) continue;
            const full = std.fs.path.join(allocator, &[_][]const u8{ dir_path, entry.name }) catch continue;
            subdirs.append(full) catch allocator.free(full);
            continue;
        }
        if (!std.mem.endsWith(u8, entry.name, ".json")) continue;
        // 跳过隐藏文件（如 .markdownlint.json）
        if (entry.name.len > 0 and entry.name[0] == '.') continue;

        const full = std.fs.path.join(allocator, &[_][]const u8{ dir_path, entry.name }) catch continue;
        defer allocator.free(full);
        matchOne(ctx, idx, full, entry.name[0 .. entry.name.len - 5]) catch continue;
    }

    for (subdirs.items) |sd| {
        var sub = std.Io.Dir.openDirAbsolute(io, sd, .{ .iterate = true }) catch continue;
        defer sub.close(io);
        walk(ctx, idx, sd, &sub, depth + 1);
    }
}

/// 判断一个 manifest 是否命中，命中就记一条。
///
/// 严格对齐 search_bucket 的判定顺序：
///   1. 名字和整份 JSON 文本都不匹配 -> 直接跳过（不做 bin 匹配）
///   2. 名字匹配 -> 记一条，Binaries 留空
///   3. 否则看顶层 bin 的文件名与别名（**只看顶层，不做 arch_specific**）
fn matchOne(ctx: *Ctx, idx: usize, path: []const u8, app_name: []const u8) !void {
    const allocator = ctx.allocator;
    const io = ctx.io;

    const content = utils.readFileOwned(allocator, io, path, 16 * 1024 * 1024) catch return;
    defer allocator.free(content);

    const name_hit = ctx.pattern.match(app_name);
    // 原生的 content 匹配是在整份 JSON 文本上跑正则，包含键名与 URL
    if (!name_hit and !ctx.pattern.match(content)) return;

    // 只按需提取 version 与 bin，不建完整 AST —— 3.8 万个 manifest
    // 全量 parse 会慢一倍以上。
    var fields = extractFields(allocator, content) catch return;
    defer fields.deinit();

    const version = fields.version orelse "";

    if (name_hit) {
        try record(ctx, idx, app_name, version, "");
        return;
    }

    // 名字不中：检查顶层 bin（对齐 bin_match_json，不查 architecture.<arch>.bin）
    const bin_field = fields.bin orelse return;

    var matched = std.array_list.Managed([]const u8).init(allocator);
    defer matched.deinit();
    var owned = std.array_list.Managed([]u8).init(allocator);
    defer {
        for (owned.items) |s| allocator.free(s);
        owned.deinit();
    }

    switch (bin_field) {
        // bin 是单个字符串
        .one => |s| _ = try matchBinString(ctx, allocator, s, &matched, &owned),
        // bin 是数组
        .list => |arr| for (arr) |item| {
            switch (item) {
                .exe => |s| _ = try matchBinString(ctx, allocator, s, &matched, &owned),
                // [exe, alias, ...]：先试 exe，没命中再试别名（对齐原生 elseif）
                .pair => |pair| {
                    const exe_hit = try matchBinString(ctx, allocator, pair.exe, &matched, &owned);
                    if (!exe_hit) {
                        if (pair.alias) |alias| {
                            if (ctx.pattern.match(alias)) {
                                const dup = try allocator.dupe(u8, alias);
                                try owned.append(dup);
                                try matched.append(dup);
                            }
                        }
                    }
                },
            }
        },
    }
    if (matched.items.len == 0) return;

    const joined = try std.mem.join(allocator, " | ", matched.items);
    try record(ctx, idx, app_name, version, joined);
}

/// 单个 bin 路径：用去掉扩展名的文件名匹配，命中则记录带扩展名的文件名。
/// 对齐 bin_match_json 里的 `GetFileNameWithoutExtension(...) -match $query` + `GetFileName(...)`。
fn matchBinString(
    ctx: *Ctx,
    allocator: std.mem.Allocator,
    bin: []const u8,
    matched: *std.array_list.Managed([]const u8),
    owned: *std.array_list.Managed([]u8),
) !bool {
    const leaf = std.fs.path.basename(bin);
    const stem = if (std.mem.lastIndexOfScalar(u8, leaf, '.')) |dot| leaf[0..dot] else leaf;
    if (!ctx.pattern.match(stem)) return false;
    const dup = try allocator.dupe(u8, leaf);
    try owned.append(dup);
    try matched.append(dup);
    return true;
}

/// 往结果槽里记一条，所有字符串都进本 bucket 的池子。
fn record(ctx: *Ctx, idx: usize, app_name: []const u8, version: []const u8, binaries: []const u8) !void {
    const allocator = ctx.allocator;
    const slot = &ctx.slots[idx];
    const name_dup = try allocator.dupe(u8, app_name);
    try slot.pool.append(name_dup);
    const version_dup = try allocator.dupe(u8, version);
    try slot.pool.append(version_dup);
    const source_dup = try allocator.dupe(u8, ctx.names[idx]);
    try slot.pool.append(source_dup);
    var bin_dup: []u8 = &.{};
    if (binaries.len > 0) {
        bin_dup = try allocator.dupe(u8, binaries);
        try slot.pool.append(bin_dup);
    }
    try slot.hits.append(.{
        .name = name_dup,
        .version = version_dup,
        .source = source_dup,
        .binaries = bin_dup,
    });
}

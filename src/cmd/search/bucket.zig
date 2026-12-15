//! 扫描单个 bucket：先把 manifest 文件收集成扁平列表，再按文件并行匹配。
//!
//! 为什么不再按 bucket 并行：10 个 bucket 里 cmontage(18854) + spc(13006) 占了 84%
//! 的文件，16 核只用得上 2 核。改成「收集 → 扁平化 → 按文件并行」后每核负载才均匀。
//!
//! 输出顺序必须与原生一致：bucket 顺序 + bucket 内枚举顺序（不排序）。

const std = @import("std");
const utils = @import("../../utils.zig");
const paths_mod = @import("../../paths.zig");
const buckets = @import("../../buckets.zig");
const regex = @import("../../regex.zig");
const fields_mod = @import("fields.zig");
const extractFields = fields_mod.extract;

/// 一条搜索结果。字符串各自独立分配，由调用方释放。
pub const Hit = struct {
    name: []u8,
    version: []u8,
    /// bin 命中的文件名，多个用 " | " 连接；名字命中时为空串
    binaries: []u8,

    /// 释放三个字段。
    pub fn deinit(self: *Hit, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.version);
        allocator.free(self.binaries);
    }
};

/// 一个待匹配的 manifest 文件。
pub const FileRef = struct {
    bucket_idx: u32,
    path: []u8,
};

/// 收集阶段的上下文。
pub const CollectCtx = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    p: paths_mod.Paths,
    names: [][]const u8,
    lists: []std.array_list.Managed(FileRef),
    debug: utils.DebugLogger,
};

/// 收集第 idx 个 bucket 下所有 manifest 文件（只 readdir，不读文件内容）。
pub fn collect(ctx: *CollectCtx, idx: usize) void {
    const allocator = ctx.allocator;
    const io = ctx.io;
    const bucket_name = ctx.names[idx];

    const dir_path = buckets.bucketDir(allocator, io, ctx.p, bucket_name) catch return;
    defer allocator.free(dir_path);

    var dir = std.Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(io);

    walkCollect(ctx, idx, dir_path, &dir, 0);
}

/// 递归收集 *.json。不排序：原生 scoop search 按文件枚举顺序输出，排序反而会造成差异。
fn walkCollect(ctx: *CollectCtx, idx: usize, dir_path: []const u8, dir: *std.Io.Dir, depth: usize) void {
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
        ctx.lists[idx].append(.{ .bucket_idx = @intCast(idx), .path = full }) catch allocator.free(full);
    }

    for (subdirs.items) |sd| {
        var sub = std.Io.Dir.openDirAbsolute(io, sd, .{ .iterate = true }) catch continue;
        defer sub.close(io);
        walkCollect(ctx, idx, sd, &sub, depth + 1);
    }
}

/// 匹配阶段的上下文。
pub const MatchCtx = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    pattern: *const regex.Pattern,
    files: []const FileRef,
    results: []?Hit,
};

/// 匹配第 i 个文件，结果写进 results[i]（每个下标只被一个线程写，无需加锁）。
pub fn matchFile(ctx: *MatchCtx, i: usize) void {
    ctx.results[i] = matchOne(ctx, ctx.files[i]) catch null;
}

/// 判断一个 manifest 是否命中，命中就返回 Hit。
///
/// 严格对齐 search_bucket 的判定顺序：
///   1. 名字和整份 JSON 文本都不匹配 -> 直接跳过（不做 bin 匹配）
///   2. 名字匹配 -> 记一条，Binaries 留空
///   3. 否则看顶层 bin 的文件名与别名（**只看顶层，不做 arch_specific**）
fn matchOne(ctx: *MatchCtx, file: FileRef) !?Hit {
    const allocator = ctx.allocator;
    const io = ctx.io;

    // 绝大多数 manifest 都远小于 64KB：先读进栈缓冲区，省掉每文件一次分配
    // 和 ArrayList 的逐次扩容（search 要读 3.8 万个文件）。超大的才回退到分配路径。
    // 实测 manifest 大小 p99 = 6.2KB，16KB 能覆盖 99.8% 的文件；
    // 缓冲区太大反而会在 Windows 上触发 __chkstk 逐页探测。
    var stack_buf: [16 * 1024]u8 = undefined;
    var owned_content: ?[]u8 = null;
    defer if (owned_content) |c| allocator.free(c);
    const content = utils.readFileIntoBuffer(io, file.path, &stack_buf) orelse blk: {
        owned_content = utils.readFileOwned(allocator, io, file.path, 16 * 1024 * 1024) catch return null;
        break :blk owned_content.?;
    };

    // 文件名去掉 ".json" 就是 app 名
    const base = std.fs.path.basename(file.path);
    const app_name = base[0 .. base.len - 5];

    const name_hit = ctx.pattern.match(app_name);
    // 原生的 content 匹配是在整份 JSON 文本上跑正则，包含键名与 URL
    if (!name_hit and !ctx.pattern.match(content)) return null;

    // 只按需提取 version 与 bin，不建完整 AST —— 3.8 万个 manifest
    // 全量 parse 会慢一倍以上。
    var fields = extractFields(allocator, content) catch return null;
    defer fields.deinit();

    const version = fields.version orelse "";

    if (name_hit) {
        return Hit{
            .name = try allocator.dupe(u8, app_name),
            .version = try allocator.dupe(u8, version),
            .binaries = try allocator.dupe(u8, ""),
        };
    }

    // 名字不中：检查顶层 bin（对齐 bin_match_json，不查 architecture.<arch>.bin）
    const bin_field = fields.bin orelse return null;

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
    if (matched.items.len == 0) return null;

    const joined = try std.mem.join(allocator, " | ", matched.items);
    return Hit{
        .name = try allocator.dupe(u8, app_name),
        .version = try allocator.dupe(u8, version),
        .binaries = joined,
    };
}

/// 单个 bin 路径：用去掉扩展名的文件名匹配，命中则记录带扩展名的文件名。
/// 对齐 bin_match_json 里的 `GetFileNameWithoutExtension(...) -match $query` + `GetFileName(...)`。
fn matchBinString(
    ctx: *MatchCtx,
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

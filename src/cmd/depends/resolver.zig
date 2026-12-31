//! depends 的递归求解器。
//! 对齐 lib/depends.ps1 的 Get-Dependency：后序遍历、循环检测、URL/bucket 两种来源。

const std = @import("std");
const utils = @import("../../utils.zig");
const env = @import("../../env.zig");
const paths_mod = @import("../../paths.zig");
const buckets = @import("../../buckets.zig");
const scan = @import("../../scan.zig");
const Manifest = @import("../../manifest.zig").Manifest;
const helpers = @import("helpers.zig");
const manifest_lookup = @import("../../manifest_lookup.zig");
const manifest_mod = @import("../../manifest.zig");

/// 递归求解上下文。
pub const Resolver = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    p: paths_mod.Paths,
    arch: []const u8,
    root: env.Root,
    /// 已解析完成的条目，格式是 "bucket/app" 或 URL 或纯 app 名
    resolved: std.array_list.Managed([]const u8),
    /// 正在解析中的条目，用来检测循环依赖
    unresolved: std.array_list.Managed([]const u8),
    /// 本 resolver 分配的所有字符串，统一释放
    owned: std.array_list.Managed([]u8),
    debug: utils.DebugLogger,
    /// 多 bucket 命中警告收集（可选）
    warnings: ?*std.array_list.Managed([]u8) = null,
    /// 已安装应用索引，惰性构建：只有未指定 bucket 时才需要
    index: ?scan.Index = null,

    /// 释放所有持有的内存。
    pub fn deinit(self: *Resolver) void {
        for (self.owned.items) |s| self.allocator.free(s);
        self.owned.deinit();
        self.resolved.deinit();
        self.unresolved.deinit();
        if (self.index) |*idx| idx.deinit();
    }

    /// 惰性构建并复用已安装索引。
    fn ensureIndex(self: *Resolver) ?*scan.Index {
        if (self.index == null) {
            self.index = scan.buildInternal(self.allocator, self.io, self.p, self.root, self.debug, false) catch return null;
        }
        return &self.index.?;
    }

    /// 记录一个需要释放的字符串。
    fn own(self: *Resolver, s: []u8) ![]const u8 {
        try self.owned.append(s);
        return s;
    }

    /// 判断列表是否包含某值。
    fn contains(list: []const []const u8, needle: []const u8) bool {
        for (list) |x| {
            if (std.mem.eql(u8, x, needle)) return true;
        }
        return false;
    }

    /// 递归解析依赖。返回 false 表示中断（找不到 manifest 或循环）。
    pub fn resolve(self: *Resolver, app_name: []const u8) !bool {
        // URL 和本地 manifest 路径不按 bucket/app 语法拆分
        const is_url = manifest_lookup.isUrlOrUnc(app_name);
        const is_local = !is_url and (utils.pathExists(self.io, app_name) or std.ascii.endsWithIgnoreCase(app_name, ".json"));
        const parsed = if (is_url or is_local) buckets.parseApp("") else buckets.parseApp(app_name);
        const name = if (is_url or is_local) app_name else parsed.app;
        const explicit_bucket: ?[]const u8 = if (is_url or is_local) null else parsed.bucket;

        var found = try self.findManifest(name, explicit_bucket);
        defer if (found.manifest) |*m| m.deinit();

        try self.unresolved.append(try self.own(try self.allocator.dupe(u8, app_name)));

        if (found.manifest == null) {
            self.debug.log("depends: manifest not found for {s}\n", .{app_name});
            return false;
        }
        const m = &found.manifest.?;

        // 收集依赖：manifest 声明的 depends + 安装辅助包
        var deps = std.array_list.Managed([]const u8).init(self.allocator);
        defer deps.deinit();
        const declared = try m.archSpecificStrings("depends", self.arch, self.allocator);
        defer self.allocator.free(declared);
        for (declared) |d| {
            if (!contains(deps.items, d)) try deps.append(d);
        }
        const helper_list = try helpers.installationHelpers(self.allocator, self.io, self.p, self.root, m, self.arch);
        defer self.allocator.free(helper_list);
        for (helper_list) |h| {
            if (!contains(deps.items, h)) try deps.append(h);
        }

        for (deps.items) |dep| {
            if (contains(self.resolved.items, dep)) continue;
            if (contains(self.unresolved.items, dep)) {
                self.debug.log("depends: circular {s} -> {s}\n", .{ app_name, dep });
                return false;
            }
            if (!try self.resolve(dep)) return false;
        }

        // 从 unresolved 移除自身
        var i: usize = 0;
        while (i < self.unresolved.items.len) {
            if (std.mem.eql(u8, self.unresolved.items[i], app_name)) {
                _ = self.unresolved.orderedRemove(i);
            } else {
                i += 1;
            }
        }

        // 自身加入 resolved：bucket/app，或 url 形式
        const entry = if (found.bucket) |b|
            try std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ b, name })
        else if (found.url) |u|
            try self.allocator.dupe(u8, u)
        else
            try self.allocator.dupe(u8, name);
        try self.resolved.append(try self.own(entry));
        return true;
    }

    /// manifest 的查找结果。
    const Found = struct {
        manifest: ?Manifest = null,
        /// 命中的 bucket 名（拷贝后归 self 所有）
        bucket: ?[]const u8 = null,
        /// 命中的 URL manifest（拷贝后归 self 所有）
        url: ?[]const u8 = null,
    };

    /// 按 Get-Manifest 的优先级找 manifest。
    fn findManifest(self: *Resolver, name: []const u8, explicit_bucket: ?[]const u8) !Found {
        var found = Found{};
        // URL 或本地 Json 路径：直接读取 manifest
        if (manifest_lookup.isUrlOrUnc(name)) {
            var warnings = std.array_list.Managed([]u8).init(self.allocator);
            defer {
                for (warnings.items) |w| self.allocator.free(w);
                warnings.deinit();
            }
            found.manifest = try manifest_lookup.urlManifest(self.allocator, self.io, name, &warnings);
            if (found.manifest != null) found.url = try self.own(try self.allocator.dupe(u8, name));
            return found;
        }
        if (std.ascii.endsWithIgnoreCase(name, ".json") or utils.pathExists(self.io, name)) {
            if (utils.pathExists(self.io, name)) {
                found.manifest = manifest_mod.loadFromFile(self.allocator, self.io, name) catch null;
                if (found.manifest != null) found.url = try self.own(try self.allocator.dupe(u8, name));
                return found;
            }
        }

        // 命令行显式给了 bucket：只用它
        if (explicit_bucket) |b| {
            found.manifest = try buckets.loadManifest(self.allocator, self.io, self.p, name, b, null);
            if (found.manifest != null) found.bucket = b;
            return found;
        }

        // 对齐 Get-Manifest：已安装的 app 优先用它 install.json 里记录的 bucket，
        // 而不是在 bucket 列表里按名字重搜（同名 app 可能同时存在于多个 bucket）
        if (self.ensureIndex()) |index| {
            if (index.find(name)) |a| {
                if (a.info.bucket) |b| {
                    found.manifest = try buckets.loadManifest(self.allocator, self.io, self.p, name, b, null);
                    if (found.manifest != null) found.bucket = try self.own(try self.allocator.dupe(u8, b));
                } else if (a.info.url) |u| {
                    // 没有 bucket 但有 url：走 URL 形式的 manifest
                    found.manifest = try buckets.loadManifest(self.allocator, self.io, self.p, name, null, u);
                    if (found.manifest != null) found.url = try self.own(try self.allocator.dupe(u8, u));
                }
            }
        }

        // 未安装，或 install.json 记录的 bucket 已失效：退回全局搜索
        if (found.manifest == null) {
            var local_warnings = std.array_list.Managed([]u8).init(self.allocator);
            defer local_warnings.deinit();
            if (try manifest_lookup.findAppBucketAll(self.allocator, self.io, self.p, name, &local_warnings)) |hit| {
                found.manifest = hit.manifest;
                found.bucket = try self.own(hit.bucket);
            }
            if (self.warnings) |target| {
                for (local_warnings.items) |w| try target.append(w);
            } else {
                for (local_warnings.items) |w| self.allocator.free(w);
            }
        }
        return found;
    }
};

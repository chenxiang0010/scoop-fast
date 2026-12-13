//! Scoop 目录布局。对齐 lib/core.ps1 的 basedir/appsdir/shimdir/... 一族。

const std = @import("std");
const Root = @import("env.zig").Root;

pub const Paths = struct {
    allocator: std.mem.Allocator,
    root: Root,
    apps: []const u8,
    apps_global: []const u8,
    shims: []const u8,
    shims_global: []const u8,
    buckets: []const u8,
    cache: []const u8,
    persist: []const u8,

    pub fn init(allocator: std.mem.Allocator, root: Root) !Paths {
        return .{
            .allocator = allocator,
            .root = root,
            .apps = try root.join(allocator, false, &[_][]const u8{"apps"}),
            .apps_global = try root.join(allocator, true, &[_][]const u8{"apps"}),
            .shims = try root.join(allocator, false, &[_][]const u8{"shims"}),
            .shims_global = try root.join(allocator, true, &[_][]const u8{"shims"}),
            .buckets = try root.join(allocator, false, &[_][]const u8{"buckets"}),
            .cache = try root.join(allocator, false, &[_][]const u8{"cache"}),
            .persist = try root.join(allocator, false, &[_][]const u8{"persist"}),
        };
    }

    pub fn deinit(self: *Paths) void {
        self.allocator.free(self.apps);
        self.allocator.free(self.apps_global);
        self.allocator.free(self.shims);
        self.allocator.free(self.shims_global);
        self.allocator.free(self.buckets);
        self.allocator.free(self.cache);
        self.allocator.free(self.persist);
    }

    /// apps 根目录，按 global 区分
    pub fn appsDir(self: Paths, global: bool) []const u8 {
        return if (global) self.apps_global else self.apps;
    }

    /// <apps>/<app>
    pub fn appDir(self: Paths, allocator: std.mem.Allocator, app: []const u8, global: bool) ![]u8 {
        return std.fs.path.join(allocator, &[_][]const u8{ self.appsDir(global), app });
    }

    /// <apps>/<app>/current
    pub fn currentDir(self: Paths, allocator: std.mem.Allocator, app: []const u8, global: bool) ![]u8 {
        return std.fs.path.join(allocator, &[_][]const u8{ self.appsDir(global), app, "current" });
    }

    /// <apps>/<app>/<version>
    pub fn versionDir(self: Paths, allocator: std.mem.Allocator, app: []const u8, version: []const u8, global: bool) ![]u8 {
        return std.fs.path.join(allocator, &[_][]const u8{ self.appsDir(global), app, version });
    }

    /// <persist>/<app>
    pub fn persistDir(self: Paths, allocator: std.mem.Allocator, app: []const u8) ![]u8 {
        return std.fs.path.join(allocator, &[_][]const u8{ self.persist, app });
    }

    /// <buckets>/<bucket>/bucket
    pub fn bucketManifestDir(self: Paths, allocator: std.mem.Allocator, bucket: []const u8) ![]u8 {
        return std.fs.path.join(allocator, &[_][]const u8{ self.buckets, bucket, "bucket" });
    }
};

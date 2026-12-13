//! scoop info 各字段构建器共用的上下文。
//!
//! 把 run() 里解析出来的东西集中成一份，避免每个字段函数都传一长串参数。

const std = @import("std");
const utils = @import("../../utils.zig");
const paths_mod = @import("../../paths.zig");
const scan = @import("../../scan.zig");
const Manifest = @import("../../manifest.zig").Manifest;

/// 一次 info 渲染需要的全部上下文。
pub const Ctx = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    p: paths_mod.Paths,
    debug: utils.DebugLogger,
    /// 应用名（不含 bucket 前缀）
    app: []const u8,
    /// 命令行里显式指定的 bucket（bucket/app 形式），没有则为 null
    parsed_bucket: ?[]const u8,
    /// 已加载的 manifest
    m: *Manifest,
    /// 已安装时的索引项，未安装为 null
    installed: ?*const scan.InstalledApp,
    /// manifest 里的版本号
    manifest_version: []const u8,
    /// 是否 global 安装
    global: bool,
    /// 已装版本（未安装为 null）
    installed_version: ?[]const u8,
    /// 是否在 deprecated 目录里
    deprecated: bool,
    /// -v/--verbose
    verbose: bool,
    /// current 目录：verbose 时是真实路径，否则 "<root>"
    dir_current: []const u8,
    /// 版本目录：verbose 时是真实路径，否则 "<root>"
    dir_original: []const u8,
    /// persist 目录：verbose 时是真实路径，否则 "<root>"
    dir_persist: []const u8,
};

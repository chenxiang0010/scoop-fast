//! 架构判定，对齐 Get-DefaultArchitecture / Format-ArchitectureString。

const std = @import("std");
const builtin = @import("builtin");
const env = @import("env.zig");

pub const Arch = enum {
    x64,
    x86,
    arm64,

    /// manifest 里使用的架构名
    pub fn name(self: Arch) []const u8 {
        return switch (self) {
            .x64 => "64bit",
            .x86 => "32bit",
            .arm64 => "arm64",
        };
    }
};

/// 规范化架构字符串，无法识别返回 null。
pub fn formatArchitecture(s: []const u8) ?Arch {
    var lower_buf: [32]u8 = undefined;
    if (s.len > lower_buf.len) return null;
    for (s, 0..) |c, i| lower_buf[i] = std.ascii.toLower(c);
    const lower = lower_buf[0..s.len];

    const x64 = [_][]const u8{ "64bit", "64", "x64", "amd64", "x86_64", "x86-64" };
    for (x64) |v| if (std.mem.eql(u8, lower, v)) return .x64;

    const x86 = [_][]const u8{ "32bit", "32", "x86", "i386", "386", "i686" };
    for (x86) |v| if (std.mem.eql(u8, lower, v)) return .x86;

    const arm = [_][]const u8{ "arm64", "arm", "aarch64" };
    for (arm) |v| if (std.mem.eql(u8, lower, v)) return .arm64;

    return null;
}

/// 系统架构。
pub fn systemArchitecture(environ: *const @import("utils.zig").Environ) Arch {
    if (environ.get("ProgramFiles(Arm)") != null) return .arm64;
    // Windows x64 上 ProgramFiles(x86) 存在；32 位系统没有
    if (environ.get("ProgramFiles(x86)") != null) return .x64;
    return switch (builtin.target.cpu.arch) {
        .x86_64 => .x64,
        .x86 => .x86,
        .aarch64 => .arm64,
        else => .x64,
    };
}

/// 默认架构：配置里的 default_architecture 优先，无效则回退系统架构。
pub fn defaultArchitecture(allocator: std.mem.Allocator, root: env.Root, environ: *const @import("utils.zig").Environ) Arch {
    if (env.configGetString(allocator, root, "default_architecture")) |s| {
        defer allocator.free(s);
        if (formatArchitecture(s)) |a| return a;
    }
    return systemArchitecture(environ);
}

// ===== 单元测试 =====

const testing = std.testing;

test "架构字符串规范化" {
    try testing.expectEqual(Arch.x64, formatArchitecture("x64").?);
    try testing.expectEqual(Arch.x64, formatArchitecture("AMD64").?);
    try testing.expectEqual(Arch.x86, formatArchitecture("i686").?);
    try testing.expectEqual(Arch.arm64, formatArchitecture("aarch64").?);
    try testing.expect(formatArchitecture("mips") == null);
}

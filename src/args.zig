//! 命令行参数解析。只处理 scoop-fast 自己的开关，
//! 其余参数原样交给子命令，避免和 scoop 的语法打架。

const std = @import("std");

/// 顶层选项。
pub const Options = struct {
    /// 子命令名，如 list/status/info
    command: ?[]const u8 = null,
    /// 子命令之后的原始参数
    rest: []const []const u8 = &.{},
    /// --json：始终输出 JSON 信封
    json: bool = false,
    /// --hook：输出 PowerShell hook 文本
    hook: bool = false,
    /// --debug：打印调试信息到 stderr
    debug: bool = false,
    /// --version / -v
    version: bool = false,
    /// --help / -h
    help: bool = false,
};

/// 解析参数。返回的切片指向传入的 argv，不额外分配。
pub fn parse(argv: []const []const u8) Options {
    var opt = Options{};
    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const a = argv[i];
        if (std.mem.eql(u8, a, "--json")) {
            opt.json = true;
        } else if (std.mem.eql(u8, a, "--hook")) {
            opt.hook = true;
        } else if (std.mem.eql(u8, a, "--debug")) {
            opt.debug = true;
        } else if (std.mem.eql(u8, a, "--version") or std.mem.eql(u8, a, "-v")) {
            opt.version = true;
        } else if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
            opt.help = true;
        } else if (a.len > 0 and a[0] == '-') {
            // 未知开关：交给子命令自己处理，不在这里报错
            continue;
        } else {
            opt.command = a;
            opt.rest = argv[i + 1 ..];
            break;
        }
    }
    return opt;
}

// ===== 单元测试 =====

const testing = std.testing;

test "解析子命令与剩余参数" {
    const argv = [_][]const u8{ "status", "-l" };
    const o = parse(&argv);
    try testing.expectEqualStrings("status", o.command.?);
    try testing.expectEqual(@as(usize, 1), o.rest.len);
    try testing.expectEqualStrings("-l", o.rest[0]);
}

test "解析全局开关" {
    const argv = [_][]const u8{ "--json", "list", "python" };
    const o = parse(&argv);
    try testing.expect(o.json);
    try testing.expectEqualStrings("list", o.command.?);
    try testing.expectEqualStrings("python", o.rest[0]);
}

test "无子命令" {
    const argv = [_][]const u8{"--hook"};
    const o = parse(&argv);
    try testing.expect(o.hook);
    try testing.expect(o.command == null);
}

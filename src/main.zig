//! scoop-fast 入口：解析参数、分发子命令、输出结果。
//!
//! 设计：所有子命令都输出 JSON 信封，由 PowerShell hook 还原成对象，
//! 借用 scoop 自带的 ps1xml 渲染表格，保证与原生 scoop 输出完全一致。

const std = @import("std");
const utils = @import("utils.zig");
const args_mod = @import("args.zig");
const hook = @import("hook.zig");
const json = @import("out/json.zig");

pub fn main(init: std.process.Init) !void {
    var heap = utils.HeapAllocator.init();
    defer heap.deinit();
    const allocator = heap.allocator();
    const io = init.io;

    // 环境变量表：整个进程用这一份
    var environ = try utils.createEnviron(init.minimal.environ, allocator);
    defer environ.deinit();

    const argv_full = try init.minimal.args.toSlice(allocator);
    defer allocator.free(argv_full);
    const argv = if (argv_full.len > 1) argv_full[1..] else argv_full[0..0];
    const opt = args_mod.parse(argv);

    var buf: [64 * 1024]u8 = undefined;
    var fw = std.Io.File.stdout().writer(io, &buf);
    const out = &fw.interface;
    defer out.flush() catch {};

    if (opt.hook) {
        try hook.write(out);
        return;
    }
    if (opt.version) {
        try out.writeAll("scoop-fast 0.2.1\n");
        return;
    }
    if (opt.help or opt.command == null) {
        try printUsage(out);
        return;
    }

    const code = try dispatch(allocator, io, &environ, opt, out);
    if (code != 0) {
        // std.process.exit 不会执行 defer，必须手动 flush，否则缓冲的输出会丢
        out.flush() catch {};
        std.process.exit(code);
    }
}

/// 子命令分发。
fn dispatch(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const utils.Environ,
    opt: args_mod.Options,
    out: *std.Io.Writer,
) !u8 {
    const cmd = opt.command.?;
    if (std.mem.eql(u8, cmd, "list")) {
        return @import("cmd/list.zig").run(allocator, io, environ, opt.rest, out);
    }
    if (std.mem.eql(u8, cmd, "status")) {
        return @import("cmd/status.zig").run(allocator, io, environ, opt.rest, out);
    }
    if (std.mem.eql(u8, cmd, "which")) {
        return @import("cmd/which.zig").run(allocator, io, environ, opt.rest, out);
    }
    if (std.mem.eql(u8, cmd, "export")) {
        return @import("cmd/export.zig").run(allocator, io, environ, opt.rest, out);
    }
    if (std.mem.eql(u8, cmd, "info")) {
        return @import("cmd/info/mod.zig").run(allocator, io, environ, opt.rest, out);
    }
    if (std.mem.eql(u8, cmd, "search")) {
        return @import("cmd/search/mod.zig").run(allocator, io, environ, opt.rest, out);
    }
    if (std.mem.eql(u8, cmd, "depends")) {
        return @import("cmd/depends/mod.zig").run(allocator, io, environ, opt.rest, out);
    }
    if (std.mem.eql(u8, cmd, "prefix")) {
        return @import("cmd/prefix.zig").run(allocator, io, environ, opt.rest, out);
    }
    if (std.mem.eql(u8, cmd, "cache")) {
        return @import("cmd/cache.zig").run(allocator, io, environ, opt.rest, out);
    }
    if (std.mem.eql(u8, cmd, "config")) {
        return @import("cmd/config.zig").run(allocator, io, environ, opt.rest, out);
    }
    if (std.mem.eql(u8, cmd, "bucket")) {
        return @import("cmd/bucket/mod.zig").run(allocator, io, environ, opt.rest, out);
    }
    if (std.mem.eql(u8, cmd, "alias")) {
        return @import("cmd/alias.zig").run(allocator, io, environ, opt.rest, out);
    }
    if (std.mem.eql(u8, cmd, "shim")) {
        return @import("cmd/shim/mod.zig").run(allocator, io, environ, opt.rest, out);
    }
    if (std.mem.eql(u8, cmd, "hold")) {
        return @import("cmd/hold.zig").runHold(allocator, io, environ, opt.rest, out, true);
    }
    if (std.mem.eql(u8, cmd, "unhold")) {
        return @import("cmd/hold.zig").runHold(allocator, io, environ, opt.rest, out, false);
    }
    if (std.mem.eql(u8, cmd, "home")) {
        return @import("cmd/home.zig").run(allocator, io, environ, opt.rest, out);
    }
    if (std.mem.eql(u8, cmd, "help")) {
        return @import("cmd/help.zig").run(allocator, io, environ, opt.rest, out);
    }
    if (std.mem.eql(u8, cmd, "virustotal")) {
        return @import("cmd/virustotal.zig").run(allocator, io, environ, opt.rest, out);
    }
    if (std.mem.eql(u8, cmd, "import")) {
        return @import("cmd/import.zig").run(allocator, io, environ, opt.rest, out);
    }
    if (std.mem.eql(u8, cmd, "update")) {
        return @import("cmd/update.zig").run(allocator, io, environ, opt.rest, out);
    }
    if (std.mem.eql(u8, cmd, "create")) {
        return @import("cmd/create.zig").run(allocator, io, environ, opt.rest, out);
    }
    if (std.mem.eql(u8, cmd, "checkup")) {
        return @import("cmd/checkup.zig").run(allocator, io, environ, opt.rest, out);
    }
    if (std.mem.eql(u8, cmd, "reset")) {
        return @import("cmd/reset.zig").run(allocator, io, environ, opt.rest, out);
    }
    if (std.mem.eql(u8, cmd, "cleanup")) {
        return @import("cmd/cleanup.zig").run(allocator, io, environ, opt.rest, out);
    }
    if (std.mem.eql(u8, cmd, "uninstall")) {
        return @import("cmd/uninstall.zig").run(allocator, io, environ, opt.rest, out);
    }
    if (std.mem.eql(u8, cmd, "install")) {
        return @import("cmd/install.zig").run(allocator, io, environ, opt.rest, out);
    }
    if (std.mem.eql(u8, cmd, "download")) {
        return @import("cmd/download.zig").run(allocator, io, environ, opt.rest, out);
    }
    if (std.mem.eql(u8, cmd, "cat")) {
        return @import("cmd/cat.zig").run(allocator, io, environ, opt.rest, out);
    }
    try json.writeFailure(out, "not implemented");
    return 0;
}

/// 打印用法。
fn printUsage(out: *std.Io.Writer) !void {
    try out.writeAll(
        \\scoop-fast - fast paths for Scoop
        \\
        \\Usage:
        \\  scoop-fast <command> [args...]
        \\
        \\Commands:
        \\  list [query]        List installed apps
        \\  status [-l]         Show status and check for updates
        \\  which <command>     Locate a shim/executable
        \\  info <app>          Show app information
        \\  export [-c]         Export installed apps as JSON
        \\  depends <app>       List dependencies in install order
        \\  search <query>      Search local buckets (regex, matches names and bins)
        \\  prefix <app>        Print the path to an installed app
        \\  cache [show|rm]     Show or clear the download cache
        \\  config              Get or set configuration values
        \\  bucket list|known   List buckets or known bucket names
        \\  alias list|add|rm   Manage scoop aliases
        \\  shim list|info      Inspect Scoop shims
        \\  hold / unhold       Hold or unhold installed apps
        \\  home <app>          Open the app homepage
        \\  help [command]      Show help for a command
        \\  cat <app>           Show the manifest JSON of an app
        \\
        \\Options:
        \\  --json              Always print JSON envelope
        \\  --hook              Print the PowerShell hook to load in $PROFILE
        \\  --debug             Print debug info to stderr
        \\  -v, --version       Print version
        \\  -h, --help          Print this help
        \\
    );
}

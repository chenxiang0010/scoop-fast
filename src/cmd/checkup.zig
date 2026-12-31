//! scoop checkup，对齐 libexec/scoop-checkup.ps1 与 lib/diagnostic.ps1。
const std = @import("std");
const utils = @import("../utils.zig");
const env = @import("../env.zig");
const paths_mod = @import("../paths.zig");
const console = @import("../console.zig");
const buckets = @import("../buckets.zig");
const win32 = @import("../win32.zig");

/// 检查 7zip / innounp / dark 助手是否已安装。
fn helperInstalled(allocator: std.mem.Allocator, io: std.Io, p: paths_mod.Paths, helper: []const u8) bool {
    const pairs = if (std.mem.eql(u8, helper, "7zip"))
        &[_][2][]const u8{.{ "7zip", "7z.exe" }}
    else if (std.mem.eql(u8, helper, "innounp"))
        &[_][2][]const u8{ .{ "innounp-unicode", "innounp.exe" }, .{ "innounp", "innounp.exe" } }
    else if (std.mem.eql(u8, helper, "dark"))
        &[_][2][]const u8{ .{ "dark", "dark.exe" }, .{ "wixtoolset", "wix.exe" } }
    else if (std.mem.eql(u8, helper, "aria2"))
        &[_][2][]const u8{.{ "aria2", "aria2c.exe" }}
    else
        return false;
    for (pairs) |pair| {
        const path = std.fs.path.join(allocator, &[_][]const u8{ p.apps, pair[0], "current", pair[1] }) catch continue;
        defer allocator.free(path);
        if (utils.pathExists(io, path)) return true;
    }
    return false;
}

/// 检查 Windows Defender 实时扫描是否可能拖慢安装，对齐 check_windows_defender。
fn checkWindowsDefender(
    allocator: std.mem.Allocator,
    io: std.Io,
    install_path: []const u8,
    out: *std.Io.Writer,
) !bool {
    const script =
        "$ErrorActionPreference='SilentlyContinue';" ++
        "if(!(Get-Command Get-MpPreference -ErrorAction SilentlyContinue)){ 'OK'; exit };" ++
        "$p=Get-MpPreference;" ++
        "if($p.DisableRealtimeMonitoring){ 'OK'; exit };" ++
        "$s=Get-Service -Name WinDefend -ErrorAction SilentlyContinue;" ++
        "if($s -and $s.Status -eq 'Running'){" ++
        "  $paths=@($p.ExclusionPath);" ++
        "  if($paths -contains $args[0]){ 'OK'; exit };" ++
        "  'NOT_EXCLUDED'; exit };" ++
        "'OK'";
    const res = std.process.run(allocator, io, .{
        .argv = &[_][]const u8{ "powershell.exe", "-NoProfile", "-NonInteractive", "-Command", script, install_path },
        .cwd = .{ .path = "." },
        .stdout_limit = .limited(1 << 16),
        .stderr_limit = .limited(1 << 16),
        .create_no_window = true,
    }) catch return true;
    defer {
        allocator.free(res.stdout);
        allocator.free(res.stderr);
    }
    const text = std.mem.trim(u8, res.stdout, " \r\n");
    if (!std.mem.eql(u8, text, "NOT_EXCLUDED")) return true;
    try console.info(out, "Windows Defender may slow down or disrupt installs with realtime scanning.", .{});
    try out.writeAll("  Consider running:\r\n");
    try out.print("    sudo Add-MpPreference -ExclusionPath '{s}'\r\n", .{install_path});
    try out.writeAll("  (Requires 'sudo' command. Run 'scoop install sudo' if you don't have it.)\r\n");
    return false;
}

/// 主入口。
pub fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const utils.Environ,
    rest: []const []const u8,
    out: *std.Io.Writer,
) !u8 {
    _ = rest;
    const debug = utils.DebugLogger.init(io, false);
    var root = try env.resolveRoot(allocator, io, environ, debug);
    defer root.deinit();
    var p = try paths_mod.Paths.init(allocator, root);
    defer p.deinit();

    var issues: usize = 0;
    var defender_issues: usize = 0;

    // 管理员且非 WDAG 账户时检查 Defender 实时扫描排除项
    const username_opt = win32.getProcessEnv(allocator, "USERNAME");
    defer if (username_opt) |u| allocator.free(u);
    const username = username_opt orelse "";
    if (win32.isAdmin() and !std.mem.eql(u8, username, "WDAGUtilityAccount")) {
        if (!try checkWindowsDefender(allocator, io, p.apps, out)) defender_issues += 1;
        if (!try checkWindowsDefender(allocator, io, p.apps_global, out)) defender_issues += 1;
    }

    // 主 bucket
    var has_main = false;
    const bl = try buckets.listBuckets(allocator, io, p);
    defer {
        for (bl) |b| allocator.free(b);
        allocator.free(bl);
    }
    for (bl) |b| if (std.ascii.eqlIgnoreCase(b, "main")) {
        has_main = true;
    };
    if (!has_main) {
        try console.warn(out, "Main bucket is not added.", .{});
        try out.writeAll("  run 'scoop bucket add main'\r\n");
        issues += 1;
    }

    // LongPaths
    const long_paths = win32.regGetDwordHklm("SYSTEM\\CurrentControlSet\\Control\\FileSystem", "LongPathsEnabled") orelse 0;
    if (long_paths == 0) {
        try console.warn(out, "LongPaths support is not enabled.", .{});
        try out.writeAll("  You can enable it by running:\r\n");
        try out.writeAll("    sudo Set-ItemProperty 'HKLM:\\SYSTEM\\CurrentControlSet\\Control\\FileSystem' -Name 'LongPathsEnabled' -Value 1\r\n");
        try out.writeAll("  (Requires 'sudo' command. Run 'scoop install sudo' if you don't have it.)\r\n");
        issues += 1;
    }

    // Developer Mode
    const dev_mode = win32.regGetDwordHklm("SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\AppModelUnlock", "AllowDevelopmentWithoutDevLicense") orelse 0;
    if (dev_mode != 1) {
        try console.warn(out, "Windows Developer Mode is not enabled. Operations relevant to symlinks may fail without proper rights.", .{});
        try out.writeAll("  You may read more about the symlinks support here:\r\n");
        try out.writeAll("  https://blogs.windows.com/windowsdeveloper/2016/12/02/symlinks-windows-10/\r\n");
        issues += 1;
    }

    if (!helperInstalled(allocator, io, p, "7zip") and !env.configGetBool(allocator, root, "use_external_7zip")) {
        try console.warn(out, "'7-Zip' is not installed! It's required for unpacking most programs. Please Run 'scoop install 7zip'.", .{});
        issues += 1;
    }
    if (!helperInstalled(allocator, io, p, "innounp")) {
        try console.warn(out, "'Inno Setup Unpacker' is not installed! It's required for unpacking InnoSetup files. Please run 'scoop install innounp'.", .{});
        issues += 1;
    }
    if (!helperInstalled(allocator, io, p, "dark")) {
        try console.warn(out, "'dark' is not installed! It's required for unpacking installers created with the WiX Toolset. Please run 'scoop install dark' or 'scoop install wixtoolset'.", .{});
        issues += 1;
    }

    // 卷格式必须 NTFS
    if (win32.volumeFormat(allocator, p.apps_global)) |fmt| {
        defer allocator.free(fmt);
        if (!std.ascii.eqlIgnoreCase(fmt, "NTFS")) {
            try console.err(out, "Scoop requires an NTFS volume to work! Please point $env:SCOOP_GLOBAL or 'global_path' variable in '~/.config/scoop/config.json' to another Drive.", .{});
            issues += 1;
        }
    }
    if (win32.volumeFormat(allocator, p.apps)) |fmt| {
        defer allocator.free(fmt);
        if (!std.ascii.eqlIgnoreCase(fmt, "NTFS")) {
            try console.err(out, "Scoop requires an NTFS volume to work! Please point $env:SCOOP or 'root_path' variable in '~/.config/scoop/config.json' to another Drive.", .{});
            issues += 1;
        }
    }

    if (issues > 0) {
        try console.warn(out, "Found {d} potential {s}.", .{ issues, if (issues == 1) "problem" else "problems" });
    } else if (defender_issues > 0) {
        try console.info(out, "Found {d} performance {s}.", .{ defender_issues, if (defender_issues == 1) "problem" else "problems" });
        try console.warn(out, "Security is more important than performance, in most cases.", .{});
    } else {
        try console.success(out, "No problems identified!", .{});
    }
    return 0;
}

//! scoop virustotal，对齐 libexec/scoop-virustotal.ps1 的基础查询。
const std = @import("std");
const utils = @import("../utils.zig");
const env = @import("../env.zig");
const paths_mod = @import("../paths.zig");
const manifest_lookup = @import("../manifest_lookup.zig");
const manifest_ext = @import("../manifest_ext.zig");
const download = @import("../download.zig");
const getopt = @import("../getopt.zig");
const console = @import("../console.zig");
const arch_mod = @import("../arch.zig");
const win32 = @import("../win32.zig");
const install_cmd = @import("install.zig");

/// 列出已安装 app 名。
fn installedApps(allocator: std.mem.Allocator, io: std.Io, p: paths_mod.Paths, global: bool) !std.array_list.Managed([]u8) {
    var out = std.array_list.Managed([]u8).init(allocator);
    const dir_path = p.appsDir(global);
    if (!utils.pathExists(io, dir_path)) return out;
    var d = std.Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true }) catch return out;
    defer d.close(io);
    var it = d.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .directory) continue;
        const cur = try std.fs.path.join(allocator, &[_][]const u8{ dir_path, entry.name, "current" });
        defer allocator.free(cur);
        if (utils.pathExists(io, cur)) try out.append(try allocator.dupe(u8, entry.name));
    }
    return out;
}

/// 查询一个 hash 并输出结果，返回退出码位。
fn queryHash(
    allocator: std.mem.Allocator,
    io: std.Io,
    api_key: []const u8,
    hash_in: []const u8,
    app: []const u8,
    out: *std.Io.Writer,
) !u8 {
    // 转小写
    const hash = try std.ascii.allocLowerString(allocator, hash_in);
    defer allocator.free(hash);
    const url = try std.fmt.allocPrint(allocator, "https://www.virustotal.com/api/v3/files/{s}", .{hash});
    defer allocator.free(url);
    const tmp_dir = win32.getProcessEnv(allocator, "TEMP") orelse ".";
    const tmp = try std.fmt.allocPrint(allocator, "{s}\\vt-{s}.json", .{ tmp_dir, hash });
    defer allocator.free(tmp);
    const header = try std.fmt.allocPrint(allocator, "x-apikey: {s}", .{api_key});
    defer allocator.free(header);
    const argv = [_][]const u8{ "curl.exe", "-sS", "-L", "-f", "-H", header, "-o", tmp, url };
    const r = try download.runCommand(allocator, io, &argv);
    defer allocator.free(r.out);
    if (r.code != 0) {
        try out.print("Error: {s}: VirusTotal request failed.\r\n", .{app});
        return 4;
    }
    const text = utils.readFileOwned(allocator, io, tmp, 16 << 20) catch {
        return 4;
    };
    defer allocator.free(text);
    std.Io.Dir.deleteFileAbsolute(io, tmp) catch {};
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, text, .{}) catch return 4;
    defer parsed.deinit();
    if (parsed.value != .object) return 4;
    const data = parsed.value.object.get("data") orelse return 4;
    if (data != .object) return 4;
    const attrs = data.object.get("attributes") orelse return 4;
    if (attrs != .object) return 4;
    const stats = attrs.object.get("last_analysis_stats") orelse return 4;
    if (stats != .object) return 4;
    const malicious = jsonInt(stats.object, "malicious");
    const suspicious = jsonInt(stats.object, "suspicious");
    const undetected = jsonInt(stats.object, "undetected");
    const unsafe = malicious + suspicious;
    const total = unsafe + undetected;
    const sha256 = if (attrs.object.get("sha256")) |v| (if (v == .string) v.string else hash) else hash;
    const report_url = try std.fmt.allocPrint(allocator, "https://www.virustotal.com/gui/file/{s}", .{sha256});
    defer allocator.free(report_url);
    if (total == 0) {
        try console.info(out, "{s}: Analysis in progress.", .{app});
        return 0;
    }
    if (unsafe == 0) {
        try console.success(out, "{s}: {d}/{d}, see {s}", .{ app, unsafe, total, report_url });
        return 0;
    }
    try console.warn(out, "{s}: {d}/{d}, see {s}", .{ app, unsafe, total, report_url });
    return 2;
}

/// 从 object 里取整数。
fn jsonInt(obj: std.json.ObjectMap, key: []const u8) i64 {
    const v = obj.get(key) orelse return 0;
    return switch (v) {
        .integer => |n| n,
        .float => |f| @intFromFloat(f),
        else => 0,
    };
}

/// 主入口。
pub fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const utils.Environ,
    rest: []const []const u8,
    out: *std.Io.Writer,
) !u8 {
    var g = try getopt.parse(allocator, rest, .{ .short = "asnup", .long = &.{ "all", "scan", "no-depends", "no-update-scoop", "passthru" } });
    defer g.deinit(allocator);
    if (g.err) |e| {
        try console.err(out, "scoop virustotal: {s}", .{e});
        return 1;
    }
    const all = (g.rem.len > 0 and std.mem.eql(u8, g.rem[0], "*")) or g.has("a") or g.has("all");
    if (g.rem.len == 0 and !all) {
        try out.writeAll("Usage: scoop virustotal [* | app1 app2 ...] [options]\r\n");
        return 1;
    }
    const debug = utils.DebugLogger.init(io, false);
    var root = try env.resolveRoot(allocator, io, environ, debug);
    defer root.deinit();
    var p = try paths_mod.Paths.init(allocator, root);
    defer p.deinit();
    const api_key_owned = env.configGetString(allocator, root, "virustotal_api_key");
    defer if (api_key_owned) |k| allocator.free(k);
    if (api_key_owned == null or api_key_owned.?.len == 0) {
        try console.abort(out, "VirusTotal API key is not configured\n  You could get one from https://www.virustotal.com/gui/my-apikey and set with\n  scoop config virustotal_api_key <API key>", .{});
        return 16;
    }
    const api_key = api_key_owned.?;
    const arch = arch_mod.defaultArchitecture(allocator, root, environ);
    var apps = std.array_list.Managed([]u8).init(allocator);
    defer {
        for (apps.items) |a| allocator.free(a);
        apps.deinit();
    }
    if (all) {
        var local = try installedApps(allocator, io, p, false);
        defer local.deinit();
        for (local.items) |a| try apps.append(try allocator.dupe(u8, a));
        var glob = try installedApps(allocator, io, p, true);
        defer glob.deinit();
        for (glob.items) |a| try apps.append(try allocator.dupe(u8, a));
    } else {
        for (g.rem) |a| try apps.append(try allocator.dupe(u8, a));
    }
    var exit_code: u8 = 0;
    for (apps.items) |app_spec| {
        var res = try manifest_lookup.resolve(allocator, io, environ, p, app_spec);
        defer res.deinit();
        const m_opt = res.manifest;
        if (m_opt == null) {
            try console.err(out, "Couldn't find manifest for '{s}'.", .{res.app});
            exit_code |= 8;
            continue;
        }
        const m = m_opt.?;
        const version = m.str("version") orelse "";
        const arch_s = (try manifest_ext.supportedArchitecture(allocator, m, arch.name())) orelse arch.name();
        const hashes = try manifest_ext.archList(allocator, m, "hash", arch_s);
        defer manifest_ext.freeStrings(allocator, hashes);
        for (hashes) |h| {
            const parsed = download.parseHash(h);
            if (std.mem.startsWith(u8, parsed.expected, "RELEASES") or parsed.expected.len == 0) continue;
            const code = try queryHash(allocator, io, api_key, parsed.expected, res.app, out);
            exit_code |= code;
        }
        _ = version;
    }
    return exit_code;
}

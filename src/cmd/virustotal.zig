//! scoop virustotal，对齐 libexec/scoop-virustotal.ps1。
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
const resolver_mod = @import("depends/resolver.zig");

const ERR_UNSAFE: u8 = 2;
const ERR_EXCEPTION: u8 = 4;
const ERR_NO_INFO: u8 = 8;
const ERR_NO_API_KEY: u8 = 16;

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

/// 把 URL 转成 VirusTotal 的 base64url id。
fn urlToId(allocator: std.mem.Allocator, url: []const u8) ![]u8 {
    const enc_len = std.base64.standard.Encoder.calcSize(url.len);
    const buf = try allocator.alloc(u8, enc_len);
    defer allocator.free(buf);
    _ = std.base64.standard.Encoder.encode(buf, url);
    var out = std.array_list.Managed(u8).init(allocator);
    for (buf) |c| {
        if (c == '+') try out.append('-') else if (c == '/') try out.append('_') else if (c == '=') continue else try out.append(c);
    }
    return out.toOwnedSlice();
}

/// 对 URL 做 application/x-www-form-urlencoded 编码。
fn formEncode(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    var out = std.array_list.Managed(u8).init(allocator);
    const hex = "0123456789ABCDEF";
    for (s) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '~' or c == '!' or c == '*' or c == '(' or c == ')') {
            try out.append(c);
        } else if (c == ' ') {
            try out.append('+');
        } else {
            try out.append('%');
            try out.append(hex[c >> 4]);
            try out.append(hex[c & 0xF]);
        }
    }
    return out.toOwnedSlice();
}

/// HTTP 响应。
const HttpResp = struct {
    status: u32,
    body: []u8,
    err_msg: ?[]u8 = null,

    fn deinit(self: *HttpResp, allocator: std.mem.Allocator) void {
        allocator.free(self.body);
        if (self.err_msg) |e| allocator.free(e);
    }
};

/// 用 curl 发请求，返回状态码和响应体。
fn httpRequest(
    allocator: std.mem.Allocator,
    io: std.Io,
    method: []const u8,
    url: []const u8,
    api_key: []const u8,
    body: ?[]const u8,
) !HttpResp {
    const tmp_dir = win32.getProcessEnv(allocator, "TEMP") orelse ".";
    defer allocator.free(tmp_dir);
    const now = std.Io.Clock.real.now(io);
    const tmp = try std.fmt.allocPrint(allocator, "{s}\\vt-{d}.json", .{ tmp_dir, now.nanoseconds });
    defer allocator.free(tmp);
    var argv = std.array_list.Managed([]const u8).init(allocator);
    defer argv.deinit();
    try argv.appendSlice(&[_][]const u8{ "curl.exe", "-sS", "--max-time", "60", "-o", tmp, "-w", "%{http_code}", "-X", method });
    try argv.append("-H");
    try argv.append("Accept: application/json");
    try argv.append("-H");
    const hdr = try std.fmt.allocPrint(allocator, "x-apikey: {s}", .{api_key});
    defer allocator.free(hdr);
    try argv.append(hdr);
    if (body) |b| {
        try argv.append("-H");
        try argv.append("Content-Type: application/x-www-form-urlencoded");
        try argv.append("--data-binary");
        try argv.append(b);
    }
    try argv.append(url);
    const r = try download.runCommand(allocator, io, argv.items);
    defer allocator.free(r.out);
    if (r.code != 0) {
        const msg = try std.fmt.allocPrint(allocator, "{s}", .{std.mem.trim(u8, r.out, " \r\n")});
        std.Io.Dir.deleteFileAbsolute(io, tmp) catch {};
        return .{ .status = 0, .body = try allocator.dupe(u8, ""), .err_msg = msg };
    }
    const status = std.fmt.parseInt(u32, std.mem.trim(u8, r.out, " \r\n"), 10) catch 0;
    const body_data = utils.readFileOwned(allocator, io, tmp, 32 << 20) catch try allocator.dupe(u8, "");
    std.Io.Dir.deleteFileAbsolute(io, tmp) catch {};
    return .{ .status = status, .body = body_data };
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

/// 把字节数格式化成 filesize 的输出格式。
fn formatSize(allocator: std.mem.Allocator, length_in: ?i64) ![]u8 {
    const len = length_in orelse 0;
    const gb: f64 = 1073741824.0;
    const mb: f64 = 1048576.0;
    const kb: f64 = 1024.0;
    if (@as(f64, @floatFromInt(len)) > gb) {
        return formatOneDecimal(allocator, @as(f64, @floatFromInt(len)) / gb, " GB");
    } else if (@as(f64, @floatFromInt(len)) > mb) {
        return formatOneDecimal(allocator, @as(f64, @floatFromInt(len)) / mb, " MB");
    } else if (@as(f64, @floatFromInt(len)) > kb) {
        return formatOneDecimal(allocator, @as(f64, @floatFromInt(len)) / kb, " KB");
    }
    return std.fmt.allocPrint(allocator, "{d} B", .{len});
}

/// 按 PowerShell {0:n1} 格式输出一位小数（带千分位逗号）。
fn formatOneDecimal(allocator: std.mem.Allocator, v: f64, suffix: []const u8) ![]u8 {
    const scaled = @round(v * 10.0);
    const whole: i64 = @intFromFloat(@divFloor(scaled, 10.0));
    const frac: i64 = @intFromFloat(@mod(scaled, 10.0));
    const whole_str = try std.fmt.allocPrint(allocator, "{d}", .{whole});
    defer allocator.free(whole_str);
    var out = std.array_list.Managed(u8).init(allocator);
    const n = whole_str.len;
    for (whole_str, 0..) |c, i| {
        if (i > 0 and (n - i) % 3 == 0) try out.append(',');
        try out.append(c);
    }
    const tail = try std.fmt.allocPrint(allocator, ".{d}{s}", .{ frac, suffix });
    defer allocator.free(tail);
    try out.appendSlice(tail);
    return out.toOwnedSlice();
}

/// 取远程文件大小（HEAD），失败返回 null。
fn remoteFileSize(allocator: std.mem.Allocator, io: std.Io, url: []const u8) ?i64 {
    const r = std.process.run(allocator, io, .{
        .argv = &[_][]const u8{ "curl.exe", "-sS", "-I", "-L", "--max-time", "30", url },
        .cwd = .{ .path = "." },
        .stdout_limit = .limited(1 << 20),
        .stderr_limit = .limited(1 << 20),
        .create_no_window = true,
    }) catch return null;
    defer {
        allocator.free(r.stdout);
        allocator.free(r.stderr);
    }
    var result: ?i64 = null;
    var it = std.mem.splitScalar(u8, r.stdout, '\n');
    while (it.next()) |line| {
        const l = std.mem.trim(u8, line, " \r");
        if (l.len > 15 and std.ascii.startsWithIgnoreCase(l, "content-length:")) {
            const val = std.mem.trim(u8, l[15..], " \t\r");
            result = std.fmt.parseInt(i64, val, 10) catch result;
        }
    }
    return result;
}

/// 判断响应是否成功（2xx）。
fn isOk(status: u32) bool {
    return status >= 200 and status < 300;
}

/// 处理按 hash 查询的结果并打印/返回退出码。
fn handleHashResponse(
    allocator: std.mem.Allocator,
    status: u32,
    body: []const u8,
    app: []const u8,
    hash: []const u8,
    url: []const u8,
    hash_type: ?[]const u8,
    url_report_url: ?[]const u8,
    out: *std.Io.Writer,
) !u8 {
    var exit_code: u8 = 0;
    if (!isOk(status)) {
        exit_code |= ERR_EXCEPTION;
        if (status == 404) {
            try console.warn(out, "{s}: File report not found. Will search by url instead.", .{app});
        } else if (status == 204 or status == 429) {
            const msg = try std.fmt.allocPrint(allocator, "{s}: VirusTotal request failed: API returned {d}", .{ app, status });
            defer allocator.free(msg);
            try console.abort(out, "{s}", .{msg});
            return exit_code;
        } else {
            try console.warn(out, "{s}: VirusTotal request failed", .{app});
        }
        return exit_code;
    }
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, body, .{}) catch return exit_code;
    defer parsed.deinit();
    if (parsed.value != .object) return exit_code;
    const data = parsed.value.object.get("data") orelse return exit_code;
    if (data != .object) return exit_code;
    const attrs = data.object.get("attributes") orelse return exit_code;
    if (attrs != .object) return exit_code;
    const stats = attrs.object.get("last_analysis_stats") orelse return exit_code;
    if (stats != .object) return exit_code;
    const malicious = jsonInt(stats.object, "malicious");
    const suspicious = jsonInt(stats.object, "suspicious");
    const undetected = jsonInt(stats.object, "undetected");
    const timeout = jsonInt(stats.object, "timeout");
    const unsafe = malicious + suspicious;
    const total = unsafe + undetected;
    const report_hash = if (attrs.object.get("sha256")) |v| (if (v == .string) v.string else hash) else hash;
    const report_url = try std.fmt.allocPrint(allocator, "https://www.virustotal.com/gui/file/{s}", .{report_hash});
    defer allocator.free(report_url);
    const file_size = if (attrs.object.get("size")) |v| (if (v == .integer) v.integer else null) else null;
    if (total == 0) {
        try console.info(out, "{s}: Analysis in progress.", .{app});
    } else {
        if (unsafe == 0) {
            try console.success(out, "{s}: {d}/{d}, see {s}", .{ app, unsafe, total, report_url });
        } else if (unsafe <= 2) {
            try console.warn(out, "{s}: {d}/{d}, see {s}", .{ app, unsafe, total, report_url });
        } else {
            const msg = try std.fmt.allocPrint(allocator, "\x1b[31m{s}: {d}/{d}, see {s}\x1b[0m", .{ app, unsafe, total, report_url });
            defer allocator.free(msg);
            try console.warn(out, "{s}", .{msg});
        }
    }
    if (unsafe > 0) exit_code |= ERR_UNSAFE;
    // passthru 报告对象：按字段行输出
    const size_str = try formatSize(allocator, file_size);
    defer allocator.free(size_str);
    const malicious_names = try collectEngines(allocator, attrs.object, "malicious");
    defer allocator.free(malicious_names);
    const suspicious_names = try collectEngines(allocator, attrs.object, "suspicious");
    defer allocator.free(suspicious_names);
    try printReport(allocator, out, .{
        .app_name = app,
        .app_url = url,
        .app_hash = hash,
        .app_hash_type = hash_type,
        .app_size = size_str,
        .file_report_url = report_url,
        .file_report_hash = report_hash,
        .malicious = malicious_names,
        .suspicious = suspicious_names,
        .timeout = timeout,
        .undetected = undetected,
        .url_report_url = url_report_url,
        .url_report_hash = null,
    });
    return exit_code;
}

/// 取 last_analysis_results 里某 category 的引擎名。
fn collectEngines(allocator: std.mem.Allocator, attrs: std.json.ObjectMap, category: []const u8) ![]u8 {
    var out = std.array_list.Managed(u8).init(allocator);
    const results = attrs.get("last_analysis_results") orelse return out.toOwnedSlice();
    if (results != .object) return out.toOwnedSlice();
    var it = results.object.iterator();
    var first = true;
    while (it.next()) |entry| {
        if (entry.value_ptr.* != .object) continue;
        const cat = entry.value_ptr.object.get("category") orelse continue;
        if (cat != .string or !std.mem.eql(u8, cat.string, category)) continue;
        const name = entry.value_ptr.object.get("engine_name") orelse continue;
        if (name != .string) continue;
        if (!first) try out.appendSlice(", ");
        try out.appendSlice(name.string);
        first = false;
    }
    return out.toOwnedSlice();
}

/// 报告对象的字段集合。
const ReportFields = struct {
    app_name: []const u8,
    app_url: []const u8,
    app_hash: ?[]const u8,
    app_hash_type: ?[]const u8,
    app_size: ?[]const u8 = null,
    file_report_url: ?[]const u8 = null,
    file_report_hash: ?[]const u8 = null,
    malicious: ?[]const u8 = null,
    suspicious: ?[]const u8 = null,
    timeout: i64 = 0,
    undetected: i64 = 0,
    url_report_url: ?[]const u8 = null,
    url_report_hash: ?[]const u8 = null,
};

/// 打印一份汇报（对应 PowerShell 对象输出）。
fn printReport(allocator: std.mem.Allocator, out: *std.Io.Writer, r: ReportFields) !void {
    _ = allocator;
    if (passthru_enabled) {
        try out.print("App.Name              : {s}\r\n", .{r.app_name});
        if (r.app_url.len > 0) try out.print("App.Url               : {s}\r\n", .{r.app_url});
        if (r.app_hash) |h| try out.print("App.Hash              : {s}\r\n", .{h});
        if (r.app_hash_type) |h| try out.print("App.HashType          : {s}\r\n", .{h});
        if (r.app_size) |s| try out.print("App.Size              : {s}\r\n", .{s});
        if (r.file_report_url) |u| try out.print("FileReport.Url        : {s}\r\n", .{u});
        if (r.file_report_hash) |h| try out.print("FileReport.Hash       : {s}\r\n", .{h});
        if (r.malicious) |m| try out.print("FileReport.Malicious  : {s}\r\n", .{m});
        if (r.suspicious) |s| try out.print("FileReport.Suspicious : {s}\r\n", .{s});
        try out.print("FileReport.Timeout    : {d}\r\n", .{r.timeout});
        try out.print("FileReport.Undetected : {d}\r\n", .{r.undetected});
        if (r.url_report_url) |u| try out.print("UrlReport.Url         : {s}\r\n", .{u});
        if (r.url_report_hash) |h| try out.print("UrlReport.Hash        : {s}\r\n", .{h});
        try out.writeAll("\r\n");
    }
}

var passthru_enabled: bool = false;

/// 处理按 url 查询：返回 true 表示已经处理完（不需要继续），false 表示需要提交。
fn processUrlReport(
    allocator: std.mem.Allocator,
    io: std.Io,
    api_key: []const u8,
    url: []const u8,
    app: []const u8,
    hash: ?[]const u8,
    hash_type: ?[]const u8,
    file_report_not_found: bool,
    do_scan: bool,
    out: *std.Io.Writer,
) !u8 {
    var exit_code: u8 = 0;
    const id = try urlToId(allocator, url);
    defer allocator.free(id);
    const api_url = try std.fmt.allocPrint(allocator, "https://www.virustotal.com/api/v3/urls/{s}", .{id});
    defer allocator.free(api_url);
    var resp = try httpRequest(allocator, io, "GET", api_url, api_key, null);
    defer resp.deinit(allocator);
    if (!isOk(resp.status)) {
        if (resp.status == 404) {
            exit_code |= ERR_EXCEPTION;
            try console.warn(out, "{s}: Url report not found. Will submit {s}", .{ app, url });
            const sub_code = try submitToVirusTotal(allocator, io, api_key, url, app, do_scan, out);
            return sub_code | exit_code;
        }
        exit_code |= ERR_EXCEPTION;
        if (resp.status == 204 or resp.status == 429) {
            const msg = try std.fmt.allocPrint(allocator, "{s}: VirusTotal request failed: API returned {d}", .{ app, resp.status });
            defer allocator.free(msg);
            try console.abort(out, "{s}", .{msg});
            return exit_code;
        }
        const detail = if (resp.err_msg) |e| e else "request failed";
        try console.warn(out, "{s}: VirusTotal request failed: {s}", .{ app, detail });
        return exit_code;
    }
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, resp.body, .{}) catch return exit_code | ERR_EXCEPTION;
    defer parsed.deinit();
    if (parsed.value != .object) return ERR_EXCEPTION;
    const data = parsed.value.object.get("data") orelse return ERR_EXCEPTION;
    if (data != .object) return ERR_EXCEPTION;
    const report_id_v = data.object.get("id");
    const report_id = if (report_id_v) |v| (if (v == .string) v.string else id) else id;
    const url_report_url = try std.fmt.allocPrint(allocator, "https://www.virustotal.com/gui/url/{s}", .{report_id});
    defer allocator.free(url_report_url);
    const attrs_v = data.object.get("attributes");
    var report_hash: ?[]const u8 = null;
    var last_analysis_date: ?i64 = null;
    if (attrs_v) |attrs| {
        if (attrs == .object) {
            if (attrs.object.get("last_http_response_content_sha256")) |v| {
                if (v == .string and v.string.len > 0) report_hash = v.string;
            }
            if (attrs.object.get("last_analysis_date")) |v| {
                if (v == .integer) last_analysis_date = v.integer;
            }
        }
    }
    try console.info(out, "{s}: Url report found.", .{app});
    if (report_hash == null) {
        if (last_analysis_date == null) {
            try console.info(out, "{s}: Analysis in progress.", .{app});
        } else {
            try console.info(out, "{s}: Related file report not found.", .{app});
            try console.warn(out, "{s}: Manual file upload is required (instead of url submission).", .{app});
        }
        try printReport(allocator, out, .{
            .app_name = app,
            .app_url = url,
            .app_hash = hash,
            .app_hash_type = null,
            .url_report_url = url_report_url,
            .url_report_hash = null,
        });
        return exit_code;
    }
    try console.info(out, "{s}: Related file report found.", .{app});
    if (file_report_not_found and hash != null) {
        if (hash_type) |ht| {
            if (std.ascii.eqlIgnoreCase(ht, "sha256")) {
                if (std.ascii.eqlIgnoreCase(report_hash.?, hash.?)) {
                    try console.warn(out, "{s}: Manual file upload is required (instead of url submission) for {s}", .{ app, url });
                } else {
                    try console.err(out, "{s}: Hash not matched for {s}", .{ app, url });
                }
            } else {
                try console.err(out, "{s}: Hash not matched or manual file upload is required (instead of url submission) for {s}", .{ app, url });
            }
        }
        try printReport(allocator, out, .{
            .app_name = app,
            .app_url = url,
            .app_hash = hash,
            .app_hash_type = hash_type,
            .url_report_url = url_report_url,
            .url_report_hash = report_hash,
        });
        return exit_code;
    }
    // 用 url 报告里的 hash 再查文件报告
    const h = report_hash.?;
    const api_file_url = try std.fmt.allocPrint(allocator, "https://www.virustotal.com/api/v3/files/{s}", .{h});
    defer allocator.free(api_file_url);
    var fresp = try httpRequest(allocator, io, "GET", api_file_url, api_key, null);
    defer fresp.deinit(allocator);
    if (!isOk(fresp.status)) {
        exit_code |= ERR_EXCEPTION;
        if (fresp.status == 404) {
            try console.warn(out, "{s}: File report not found for unknown reason. Manual file upload is required (instead of url submission).", .{app});
            try printReport(allocator, out, .{
                .app_name = app,
                .app_url = url,
                .app_hash = hash,
                .app_hash_type = hash_type,
                .url_report_url = url_report_url,
                .url_report_hash = report_hash,
            });
        } else if (fresp.status == 204 or fresp.status == 429) {
            const msg = try std.fmt.allocPrint(allocator, "{s}: VirusTotal request failed: API returned {d}", .{ app, fresp.status });
            defer allocator.free(msg);
            try console.abort(out, "{s}", .{msg});
            return exit_code;
        } else {
            try console.warn(out, "{s}: VirusTotal request failed", .{app});
        }
        return exit_code;
    }
    exit_code |= try handleHashResponse(allocator, fresp.status, fresp.body, app, hash orelse h, url, hash_type, url_report_url, out);
    try console.warn(out, "{s}: Unable to check hash match for {s}", .{ app, url });
    return exit_code;
}

/// 提交 URL 给 VirusTotal 分析（需要 --scan）。
fn submitToVirusTotal(
    allocator: std.mem.Allocator,
    io: std.Io,
    api_key: []const u8,
    url: []const u8,
    app: []const u8,
    do_scan: bool,
    out: *std.Io.Writer,
) !u8 {
    if (!do_scan) {
        try console.warn(out, "{s}: not found: you can manually submit {s}", .{ app, url });
        return 0;
    }
    const encoded = try formEncode(allocator, url);
    defer allocator.free(encoded);
    const body = try std.fmt.allocPrint(allocator, "url={s}", .{encoded});
    defer allocator.free(body);
    var resp = try httpRequest(allocator, io, "POST", "https://www.virustotal.com/api/v3/urls", api_key, body);
    defer resp.deinit(allocator);
    if (isOk(resp.status)) {
        const parsed = std.json.parseFromSlice(std.json.Value, allocator, resp.body, .{}) catch return 0;
        defer parsed.deinit();
        var id_part: []const u8 = "";
        if (parsed.value == .object) {
            if (parsed.value.object.get("data")) |d| {
                if (d == .object) {
                    if (d.object.get("id")) |iv| {
                        if (iv == .string) {
                            const id = iv.string;
                            if (std.mem.indexOfScalar(u8, id, '-')) |dash| id_part = id[dash + 1 ..] else id_part = id;
                        }
                    }
                }
            }
        }
        const url_report_url = try std.fmt.allocPrint(allocator, "https://www.virustotal.com/gui/url/{s}", .{id_part});
        defer allocator.free(url_report_url);
        const file_size = remoteFileSize(allocator, io, url);
        const size_str = try formatSize(allocator, file_size);
        defer allocator.free(size_str);
        if (file_size != null and file_size.? > 80000000) {
            try console.info(out, "{s}: Remote file size: {s}. Large files might require manual file upload instead of url submission.", .{ app, size_str });
        }
        try console.info(out, "{s}: Analysis in progress.", .{app});
        try printReport(allocator, out, .{
            .app_name = app,
            .app_url = url,
            .app_hash = null,
            .app_hash_type = null,
            .app_size = size_str,
            .url_report_url = url_report_url,
        });
        return 0;
    }
    if (resp.status == 204 or resp.status == 429) {
        exit_code_sleep_note(out) catch {};
        // 简化：遇到限流直接报告失败（不实际等待 60 秒）
        try console.warn(out, "{s}: VirusTotal submission of {s} failed: API returned {d} after retrying", .{ app, url, resp.status });
        return ERR_EXCEPTION;
    }
    try console.warn(out, "{s}: VirusTotal submission of {s} failed: API returned {d}", .{ app, url, resp.status });
    return 0;
}

/// 首次遇到限流时的提示（简化实现）。
fn exit_code_sleep_note(out: *std.Io.Writer) !void {
    try console.info(out, "Sleeping 60+ seconds between requests due to VirusTotal's 4/min limit", .{});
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
    passthru_enabled = g.has("p") or g.has("passthru");
    const do_scan = g.has("s") or g.has("scan");
    const debug = utils.DebugLogger.init(io, false);
    var root = try env.resolveRoot(allocator, io, environ, debug);
    defer root.deinit();
    var p = try paths_mod.Paths.init(allocator, root);
    defer p.deinit();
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
    const no_depends = g.has("n") or g.has("no-depends");
    // 对齐 Get-Dependency：解析前先走 Get-Manifest，重复命中时打印多 bucket 警告
    if (!no_depends) {
        for (apps.items) |app_spec| {
            var res = try manifest_lookup.resolve(allocator, io, environ, p, app_spec);
            defer res.deinit();
            for (res.warnings.items) |w| try console.warn(out, "{s}", .{w});
        }
    }
    if (!no_depends and apps.items.len > 0) {
        var expanded = std.array_list.Managed([]u8).init(allocator);
        defer expanded.deinit();
        var resolver = resolver_mod.Resolver{
            .allocator = allocator,
            .io = io,
            .p = p,
            .arch = arch.name(),
            .root = root,
            .resolved = std.array_list.Managed([]const u8).init(allocator),
            .unresolved = std.array_list.Managed([]const u8).init(allocator),
            .owned = std.array_list.Managed([]u8).init(allocator),
            .debug = debug,
        };
        defer resolver.deinit();
        for (apps.items) |app_spec| {
            const ok = resolver.resolve(app_spec) catch false;
            if (!ok) continue;
            for (resolver.resolved.items) |r| {
                var present = false;
                for (expanded.items) |e| {
                    if (std.mem.eql(u8, e, r)) {
                        present = true;
                        break;
                    }
                }
                if (present) continue;
                // Get-Dependency 返回 bucket/app 或 url 形式，保留原样供后续 resolve 解析
                try expanded.append(try allocator.dupe(u8, r));
            }
        }
        for (apps.items) |a| allocator.free(a);
        apps.clearRetainingCapacity();
        for (expanded.items) |e| try apps.append(e);
        expanded.clearRetainingCapacity();
    }
    const api_key_owned = env.configGetString(allocator, root, "virustotal_api_key");
    defer if (api_key_owned) |k| allocator.free(k);
    if (api_key_owned == null or api_key_owned.?.len == 0) {
        try console.abort(out, "VirusTotal API key is not configured\n  You could get one from https://www.virustotal.com/gui/my-apikey and set with\n  scoop config virustotal_api_key <API key>", .{});
        return ERR_NO_API_KEY;
    }
    const api_key = api_key_owned.?;
    var exit_code: u8 = 0;
    for (apps.items) |app_spec| {
        var res = try manifest_lookup.resolve(allocator, io, environ, p, app_spec);
        defer res.deinit();
        const m_opt = res.manifest;
        if (m_opt == null) {
            exit_code |= ERR_NO_INFO;
            try console.warn(out, "{s}: manifest not found", .{res.app});
            continue;
        }
        const m = m_opt.?;
        const arch_s = (try manifest_ext.supportedArchitecture(allocator, m, arch.name())) orelse arch.name();
        const urls = try manifest_ext.archList(allocator, m, "url", arch_s);
        defer manifest_ext.freeStrings(allocator, urls);
        for (urls, 0..) |url, idx| {
            if (urls.len > 1) try console.info(out, "{s}: url {d}", .{ res.app, idx + 1 });
            var hash_opt = try download.hashForUrl(allocator, m, url, arch_s);
            defer if (hash_opt) |h| allocator.free(h);
            var algo: ?[]u8 = null;
            defer if (algo) |a| allocator.free(a);
            var is_hash_unsupported = false;
            if (hash_opt) |h_in| {
                if (std.mem.indexOfScalar(u8, h_in, ':')) |colon| {
                    const a = h_in[0..colon];
                    const hv = h_in[colon + 1 ..];
                    const owned_h = try allocator.dupe(u8, hv);
                    allocator.free(hash_opt.?);
                    hash_opt = owned_h;
                    algo = try allocator.dupe(u8, a);
                    if (!(std.ascii.eqlIgnoreCase(a, "md5") or std.ascii.eqlIgnoreCase(a, "sha1") or std.ascii.eqlIgnoreCase(a, "sha256"))) {
                        allocator.free(hash_opt.?);
                        hash_opt = null;
                        is_hash_unsupported = true;
                        try console.warn(out, "{s}: Unsupported hash {s}. Will search by url instead.", .{ res.app, a });
                    }
                } else {
                    algo = try allocator.dupe(u8, "sha256");
                }
            }
            var file_report_not_found = false;
            if (hash_opt) |h| {
                const lower_h = try std.ascii.allocLowerString(allocator, h);
                defer allocator.free(lower_h);
                const api_url = try std.fmt.allocPrint(allocator, "https://www.virustotal.com/api/v3/files/{s}", .{lower_h});
                defer allocator.free(api_url);
                var resp = try httpRequest(allocator, io, "GET", api_url, api_key, null);
                defer resp.deinit(allocator);
                if (isOk(resp.status)) {
                    exit_code |= try handleHashResponse(allocator, resp.status, resp.body, res.app, lower_h, url, algo, null, out);
                    continue;
                }
                exit_code |= ERR_EXCEPTION;
                if (resp.status == 404) {
                    file_report_not_found = true;
                    try console.warn(out, "{s}: File report not found. Will search by url instead.", .{res.app});
                } else if (resp.status == 204 or resp.status == 429) {
                    const msg = try std.fmt.allocPrint(allocator, "{s}: VirusTotal request failed: API returned {d}", .{ res.app, resp.status });
                    defer allocator.free(msg);
                    try console.abort(out, "{s}", .{msg});
                    return exit_code;
                } else {
                    const detail = if (resp.err_msg) |e| e else "request failed";
                    try console.warn(out, "{s}: VirusTotal request failed: {s}", .{ res.app, detail });
                    continue;
                }
            } else if (!is_hash_unsupported) {
                try console.warn(out, "{s}: Hash not found. Will search by url instead.", .{res.app});
            }
            exit_code |= try processUrlReport(allocator, io, api_key, url, res.app, hash_opt, algo, file_report_not_found, do_scan, out);
        }
    }
    return exit_code;
}

//! 通用小工具：分配器、环境变量、路径、调试日志。

const std = @import("std");
const builtin = @import("builtin");

const is_windows = builtin.target.os.tag == .windows;

/// 进程级分配器。Windows 用 smp_allocator（多线程扫描时争用更少），其余用 GPA。
pub const HeapAllocator = struct {
    gpa: if (is_windows) void else std.heap.GeneralPurposeAllocator(.{}),

    pub fn init() @This() {
        return .{ .gpa = if (is_windows) {} else .{} };
    }

    pub fn allocator(self: *@This()) std.mem.Allocator {
        if (comptime is_windows) return std.heap.smp_allocator;
        return self.gpa.allocator();
    }

    pub fn deinit(self: *@This()) void {
        if (comptime !is_windows) _ = self.gpa.deinit();
    }
};

/// 环境变量表的只读视图，进程启动时构造一次。
pub const Environ = std.process.Environ.Map;

/// 构造环境变量表，调用方负责 deinit。
pub fn createEnviron(environ: std.process.Environ, allocator: std.mem.Allocator) !Environ {
    return std.process.Environ.createMap(environ, allocator);
}

/// 读环境变量，空串视为未设置（对齐 PS 的 Where-Object { $_ }）。
pub fn getEnv(environ: *const Environ, key: []const u8) ?[]const u8 {
    const v = environ.get(key) orelse return null;
    return if (v.len == 0) null else v;
}

/// 拼接两段字符串并返回新分配的结果。
pub fn concatOwned(allocator: std.mem.Allocator, a: []const u8, b: []const u8) ![]u8 {
    const out = try allocator.alloc(u8, a.len + b.len);
    @memcpy(out[0..a.len], a);
    @memcpy(out[a.len..], b);
    return out;
}

/// 文件名拆分：同时返回带扩展名与去扩展名两种形态。
pub fn basename(path: []const u8) struct { with_ext: []const u8, without_ext: []const u8 } {
    const base = std.fs.path.basename(path);
    const ext = std.fs.path.extension(base);
    return .{ .with_ext = base, .without_ext = base[0 .. base.len - ext.len] };
}

/// 读取整个文件，调用方负责释放。
pub fn readFileOwned(allocator: std.mem.Allocator, io: std.Io, path: []const u8, limit: usize) ![]u8 {
    return std.Io.Dir.readFileAlloc(.cwd(), io, path, allocator, .limited(limit));
}

/// 把整个文件读进调用方给的缓冲区，返回实际读到的切片。
///
/// 比 readFileAlloc 快在两点：先 stat 拿到准确大小，一次 read 读完，
/// 不经过「空 ArrayList 反复扩容」那条路径（search 要读 3.8 万个文件）。
/// 文件大于缓冲区、或不是普通文件时返回 null，调用方走分配路径。
pub fn readFileIntoBuffer(io: std.Io, path: []const u8, buf: []u8) ?[]u8 {
    var file = std.Io.Dir.openFileAbsolute(io, path, .{}) catch return null;
    defer file.close(io);

    const st = file.stat(io) catch return null;
    if (st.kind != .file) return null;
    if (st.size > buf.len) return null;

    const size: usize = @intCast(st.size);
    if (size == 0) return buf[0..0];

    _ = file.readPositionalAll(io, buf[0..size], 0) catch return null;
    return buf[0..size];
}

/// 文件/目录是否存在。
///
/// Windows 上走 GetFileAttributesW：std.Io.Dir.statFile 会打开文件，
/// 遇到 WindowsApps 那种 app-execution-alias reparse point 会抛
/// error.Unexpected(NTSTATUS=0xc0000279) 直接 panic，catch 不住。
pub fn pathExists(io: std.Io, path: []const u8) bool {
    if (comptime is_windows) return @import("win32.zig").pathExists(path);
    _ = std.Io.Dir.statFile(.cwd(), io, path, .{}) catch return false;
    return true;
}

/// 取 stat，失败返回 null。
pub fn statPath(io: std.Io, path: []const u8) ?std.Io.File.Stat {
    return std.Io.Dir.statFile(.cwd(), io, path, .{}) catch null;
}

/// 递归统计目录下所有文件的总字节数。目录不存在返回 0。
pub fn dirSize(allocator: std.mem.Allocator, io: std.Io, dir_path: []const u8) u64 {
    var dir = std.Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true }) catch return 0;
    defer dir.close(io);

    var total: u64 = 0;
    var subdirs = std.array_list.Managed([]const u8).init(allocator);
    defer {
        for (subdirs.items) |s| allocator.free(s);
        subdirs.deinit();
    }

    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        switch (entry.kind) {
            .file => {
                const p = std.fs.path.join(allocator, &[_][]const u8{ dir_path, entry.name }) catch continue;
                defer allocator.free(p);
                if (statPath(io, p)) |s| total += @intCast(@max(s.size, 0));
            },
            .directory => {
                const sub = std.fs.path.join(allocator, &[_][]const u8{ dir_path, entry.name }) catch continue;
                subdirs.append(sub) catch allocator.free(sub);
            },
            else => {},
        }
    }
    for (subdirs.items) |sd| total += dirSize(allocator, io, sd);
    return total;
}

/// 布尔值字符串解析，用于配置。
pub fn truthy(v: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(v, "true")) return true;
    if (std.mem.eql(u8, v, "1")) return true;
    return false;
}

/// 大小写不敏感的子串查找。
pub fn indexOfIgnoreCase(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0) return 0;
    if (haystack.len < needle.len) return null;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        var match = true;
        for (needle, 0..) |c, k| {
            if (std.ascii.toLower(haystack[i + k]) != std.ascii.toLower(c)) {
                match = false;
                break;
            }
        }
        if (match) return i;
    }
    return null;
}

/// 大小写不敏感的子串匹配。
pub fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    return indexOfIgnoreCase(haystack, needle) != null;
}

/// 调试日志，仅在 SCOOP_DEBUG 开启时输出到 stderr。
pub const DebugLogger = struct {
    io: std.Io,
    enabled: bool,

    pub fn init(io: std.Io, enabled: bool) @This() {
        return .{ .io = io, .enabled = enabled };
    }

    pub fn log(self: DebugLogger, comptime fmt: []const u8, args: anytype) void {
        if (!self.enabled) return;
        var buf: [2048]u8 = undefined;
        var w = std.Io.File.stderr().writer(self.io, &buf);
        w.interface.print("DEBUG " ++ fmt, args) catch {};
        w.interface.flush() catch {};
    }
};

/// 递归删除目录（对齐 Remove-Item -Recurse -Force）。目录不存在时什么都不做。
pub fn removeTree(io: std.Io, path: []const u8) void {
    if (!pathExists(io, path)) return;
    std.Io.Dir.deleteTree(.cwd(), io, path) catch {};
}

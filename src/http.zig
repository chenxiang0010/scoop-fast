//! 极简 HTTP GET：只用于拉取 URL 形式的 manifest。
//!
//! scoop 的 install.json 里 url 可能指向远程 manifest，
//! status/info 需要读它才能判断最新版本。

const std = @import("std");

/// GET 一个 URL，返回响应体（调用方释放）。失败返回 null。
pub fn get(
    allocator: std.mem.Allocator,
    io: std.Io,
    url: []const u8,
    max_bytes: usize,
) ?[]u8 {
    var client: std.http.Client = .{ .allocator = allocator, .io = io };
    defer client.deinit();

    var allocating = std.Io.Writer.Allocating.init(allocator);
    defer allocating.deinit();

    const result = client.fetch(.{
        .location = .{ .url = url },
        .response_writer = &allocating.writer,
        .extra_headers = &[_]std.http.Header{
            .{ .name = "User-Agent", .value = "Scoop/1.0 (+https://scoop.sh)" },
        },
    }) catch return null;

    if (result.status.class() != .success) return null;
    if (allocating.written().len > max_bytes) return null;
    return allocating.toOwnedSlice() catch null;
}

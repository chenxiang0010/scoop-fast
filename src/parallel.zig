//! 极简并行 map：给 status 的并行 git fetch 用。
//! 用 std.Thread 起 N 个 worker，从共享下标里抢任务。

const std = @import("std");

/// 并行对 items 的每个下标执行 fn(ctx, index)。
/// ctx 必须是线程安全的（每个 index 只被一个线程处理）。
pub fn forEach(
    allocator: std.mem.Allocator,
    count: usize,
    ctx: anytype,
    comptime fn_impl: fn (@TypeOf(ctx), usize) void,
) !void {
    if (count == 0) return;

    const Worker = struct {
        ctx: @TypeOf(ctx),
        next: *std.atomic.Value(usize),
        count: usize,

        fn run(self: *@This()) void {
            while (true) {
                const i = self.next.fetchAdd(1, .monotonic);
                if (i >= self.count) return;
                fn_impl(self.ctx, i);
            }
        }
    };

    var next = std.atomic.Value(usize).init(0);
    const cpu = std.Thread.getCpuCount() catch 4;
    // 任务少时不浪费线程
    const n_threads = @min(@min(cpu, count), 16);
    if (n_threads <= 1) {
        var i: usize = 0;
        while (i < count) : (i += 1) fn_impl(ctx, i);
        return;
    }

    const threads = try allocator.alloc(std.Thread, n_threads);
    defer allocator.free(threads);

    var workers = try allocator.alloc(Worker, n_threads);
    defer allocator.free(workers);

    var spawned: usize = 0;
    for (0..n_threads) |k| {
        workers[k] = .{ .ctx = ctx, .next = &next, .count = count };
    }
    // 主线程也参与，少起一个线程
    for (0..n_threads - 1) |k| {
        threads[k] = std.Thread.spawn(.{}, Worker.run, .{&workers[k]}) catch break;
        spawned += 1;
    }
    workers[n_threads - 1].run();
    for (0..spawned) |k| threads[k].join();
}

//! scoop info 的 Suggestions 与 Notes 字段。
//! 对齐 libexec/scoop-info.ps1 结尾那两段。

const std = @import("std");
const fmt = @import("format.zig");
const InfoOut = @import("out.zig").InfoOut;
const Ctx = @import("ctx.zig").Ctx;

/// 写入 Suggestions 与 Notes。
pub fn add(ctx: Ctx, out: *InfoOut) !void {
    try addSuggestions(ctx, out);
    try addNotes(ctx, out);
}

/// Suggestions：`suggest` 对象的值可能是字符串或数组，多个用 " | " 连接。
fn addSuggestions(ctx: Ctx, out: *InfoOut) !void {
    const allocator = ctx.allocator;
    const suggest = ctx.m.field("suggest") orelse return;
    if (suggest != .object) return;

    var lines = std.array_list.Managed(u8).init(allocator);
    defer lines.deinit();
    var it = suggest.object.iterator();
    var first = true;
    while (it.next()) |entry| {
        const joined = try fmt.joinStringOrArray(allocator, entry.value_ptr.*);
        defer allocator.free(joined);
        if (!first) try lines.appendSlice(" | ");
        first = false;
        try lines.appendSlice(joined);
    }
    if (lines.items.len > 0) try out.add("Suggestions", lines.items);
}

/// Notes：可能是字符串或字符串数组，数组按换行连接，再替换三个路径变量。
fn addNotes(ctx: Ctx, out: *InfoOut) !void {
    const allocator = ctx.allocator;
    const notes_field = ctx.m.field("notes") orelse return;
    const joined = try fmt.joinStringOrArrayNewline(allocator, notes_field);
    defer allocator.free(joined);
    if (joined.len == 0) return;

    const subst = try fmt.substitute(allocator, joined, ctx.dir_current, ctx.dir_original, ctx.dir_persist);
    try out.addOwned("Notes", subst);
}

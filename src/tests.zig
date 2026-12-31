//! 测试聚合入口：导入所有模块，让 zig build test 能跑到各模块内的 test 块。

comptime {
    _ = @import("utils.zig");
    _ = @import("env.zig");
    _ = @import("paths.zig");
    _ = @import("version.zig");
    _ = @import("regex.zig");
    _ = @import("manifest.zig");
    _ = @import("install_info.zig");
    _ = @import("args.zig");
    _ = @import("arch.zig");
    _ = @import("ts.zig");
    _ = @import("buckets.zig");
    _ = @import("scan.zig");
    _ = @import("out/json.zig");
    _ = @import("cmd/list.zig");
    _ = @import("cmd/which.zig");
    _ = @import("cmd/export.zig");
    _ = @import("cmd/info/mod.zig");
    _ = @import("cmd/info/out.zig");
    _ = @import("cmd/info/ctx.zig");
    _ = @import("cmd/info/basic.zig");
    _ = @import("cmd/info/meta.zig");
    _ = @import("cmd/info/size.zig");
    _ = @import("cmd/info/links.zig");
    _ = @import("cmd/info/env.zig");
    _ = @import("cmd/info/misc.zig");
    _ = @import("cmd/info/format.zig");
    _ = @import("cmd/info/time.zig");
    _ = @import("cmd/search/mod.zig");
    _ = @import("cmd/search/bucket.zig");
    _ = @import("cmd/search/fields.zig");
    _ = @import("cmd/depends/mod.zig");
    _ = @import("cmd/depends/resolver.zig");
    _ = @import("cmd/depends/helpers.zig");
    _ = @import("cmd/status.zig");
    _ = @import("size.zig");
    _ = @import("out/pretty_json.zig");
    _ = @import("envvars.zig");
    _ = @import("shims.zig");
}

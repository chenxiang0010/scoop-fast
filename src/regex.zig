//! 极简正则引擎，只为 scoop search 的查询服务。
//!
//! 对齐 PowerShell 的 `New-Object Regex $query, 'IgnoreCase'`：
//! 支持 `. * + ? | ( ) [ ] ^ $ \\` 与字符类里的 `a-z`、`^` 取反。
//! 不追求完整 PCRE，够用且行为可预测即可。
//!
//! 实现：先解析成 AST，再编译成线性指令（Thompson 构造），
//! 最后用带回溯的虚拟机匹配。纯字面量模式走 substring 快路径。

const std = @import("std");

/// 指令类型。
const Op = enum { char, any, class, split, jump, begin, end, match };

/// 一条指令。x/y 是跳转目标，ch 是字符，x 也用作字符类下标。
const Inst = struct {
    op: Op,
    ch: u8 = 0,
    x: u32 = 0,
    y: u32 = 0,
};

/// 字符类里的一个区间。
const Range = struct { lo: u8, hi: u8 };

/// 字符类：[a-z0-9] 或 [^abc]。
const Class = struct {
    negate: bool,
    ranges: []const Range,
};

/// AST 节点。
const Node = union(enum) {
    lit: u8,
    any,
    class: Class,
    seq: []const *const Node,
    alt: []const *const Node,
    star: *const Node,
    plus: *const Node,
    opt: *const Node,
    begin,
    end,
};

/// 编译好的正则。
pub const Pattern = struct {
    arena: std.heap.ArenaAllocator,
    insts: []Inst,
    classes: []Class,
    /// 纯字面量模式（无元字符）时的快速路径
    literal: ?[]const u8,

    /// 释放整个 arena。
    pub fn deinit(self: *Pattern) void {
        self.arena.deinit();
    }

    /// 文本里任意位置是否存在匹配。
    ///
    /// 用 Thompson NFA 模拟：一次从左到右扫完整个文本，全程线性时间，
    /// 不需要回溯、也没有递归深度和步数预算的问题。
    /// （早期版本用回溯 VM，`.*` 在 2KB 的 manifest 上会撞预算直接失败。）
    pub fn match(self: Pattern, text: []const u8) bool {
        // 纯字面量：直接大小写不敏感搜索，避免 NFA 开销
        if (self.literal) |lit| return containsIgnoreCase(text, lit);

        const n = self.insts.len;
        // 两条状态集轮流用，避免每步分配。指令数通常只有几十条，
        // 栈上 512 字节够用；更大的模式才落到堆上。
        var stack_buf: [512]bool = undefined;
        var heap_buf: ?[]bool = null;
        defer if (heap_buf) |b| std.heap.page_allocator.free(b);

        const buf: []bool = if (n * 2 <= stack_buf.len)
            stack_buf[0 .. n * 2]
        else blk: {
            const b = std.heap.page_allocator.alloc(bool, n * 2) catch return self.matchSlow(text);
            heap_buf = b;
            break :blk b;
        };
        const cur_set = buf[0..n];
        const next_set = buf[n..];

        @memset(cur_set, false);
        @memset(next_set, false);

        // 初始闭包：从指令 0 出发，遇到 split 就两个分支都进
        self.addThread(cur_set, 0, 0, text.len);

        // 文本每个位置都可能是起点（非锚定匹配）
        var pos: usize = 0;
        while (true) {
            // 当前状态集里只要有一条走到 match，就算命中
            if (cur_set[self.insts.len - 1]) {
                // 最后一条指令固定是 .match，走到它就说明匹配成功
            }
            // 先检查是否已到接受态
            if (self.accepts(cur_set)) return true;

            if (pos >= text.len) return false;

            @memset(next_set, false);
            const c = text[pos];
            for (cur_set, 0..) |active, pc| {
                if (!active) continue;
                const inst = self.insts[pc];
                const advance = switch (inst.op) {
                    .char => eqIgnoreCase(c, inst.ch),
                    .any => true,
                    .class => self.classMatch(inst.x, c),
                    else => false,
                };
                if (advance) self.addThread(next_set, @intCast(pc + 1), pos + 1, text.len);
            }
            // 每个位置都可以作为新起点（实现非锚定的 "任意位置匹配"）
            self.addThread(next_set, 0, pos + 1, text.len);

            @memcpy(cur_set, next_set);
            pos += 1;
        }
    }

    /// 状态集里是否存在接受态（最后一条指令是 .match）。
    fn accepts(self: Pattern, set: []const bool) bool {
        return set[self.insts.len - 1];
    }

    /// 把 pc 及其 epsilon 闭包加入集合。pos 只用于 ^ / $ 判定。
    fn addThread(self: Pattern, set: []bool, pc_in: u32, pos: usize, text_len: usize) void {
        var stack: [64]u32 = undefined;
        var sp: usize = 0;
        stack[sp] = pc_in;
        sp += 1;

        while (sp > 0) {
            sp -= 1;
            const pc = stack[sp];
            if (set[pc]) continue;
            set[pc] = true;

            const inst = self.insts[pc];
            switch (inst.op) {
                .jump => {
                    if (sp < stack.len) {
                        stack[sp] = inst.x;
                        sp += 1;
                    }
                },
                .split => {
                    if (sp + 1 < stack.len) {
                        stack[sp] = inst.x;
                        stack[sp + 1] = inst.y;
                        sp += 2;
                    }
                },
                .begin => {
                    // ^ 只在文本开头成立
                    if (pos == 0 and sp < stack.len) {
                        stack[sp] = pc + 1;
                        sp += 1;
                    }
                },
                .end => {
                    // $ 只在文本结尾成立
                    if (pos == text_len and sp < stack.len) {
                        stack[sp] = pc + 1;
                        sp += 1;
                    }
                },
                else => {},
            }
        }
    }

    /// 分配失败时的兜底：逐位置尝试回溯匹配。
    fn matchSlow(self: Pattern, text: []const u8) bool {
        var start: usize = 0;
        while (start <= text.len) : (start += 1) {
            var budget: usize = 1_000_000;
            if (self.run(0, start, text, &budget)) |_| return true;
        }
        return false;
    }

    /// 回溯虚拟机（仅作兜底）：从 pc 开始、pos 处匹配，返回结束位置。
    fn run(self: Pattern, pc_in: u32, pos_in: usize, text: []const u8, budget: *usize) ?usize {
        var pc = pc_in;
        var pos = pos_in;
        while (true) {
            if (budget.* == 0) return null;
            budget.* -= 1;
            const inst = self.insts[pc];
            switch (inst.op) {
                .char => {
                    if (pos >= text.len) return null;
                    if (!eqIgnoreCase(text[pos], inst.ch)) return null;
                    pos += 1;
                    pc += 1;
                },
                .any => {
                    if (pos >= text.len) return null;
                    pos += 1;
                    pc += 1;
                },
                .class => {
                    if (pos >= text.len) return null;
                    if (!self.classMatch(inst.x, text[pos])) return null;
                    pos += 1;
                    pc += 1;
                },
                .begin => {
                    if (pos != 0) return null;
                    pc += 1;
                },
                .end => {
                    if (pos != text.len) return null;
                    pc += 1;
                },
                .jump => pc = inst.x,
                .split => {
                    if (self.run(inst.x, pos, text, budget)) |end| return end;
                    pc = inst.y;
                },
                .match => return pos,
            }
        }
    }

    /// 判断字符是否落在第 idx 个字符类里。
    fn classMatch(self: Pattern, idx: u32, c: u8) bool {
        const cl = self.classes[idx];
        var hit = false;
        for (cl.ranges) |r| {
            const lo = toLower(r.lo);
            const hi = toLower(r.hi);
            const x = toLower(c);
            if (x >= lo and x <= hi) {
                hit = true;
                break;
            }
        }
        return if (cl.negate) !hit else hit;
    }
};

/// 编译失败的原因。
pub const Error = error{ InvalidPattern, OutOfMemory };

/// 把模式串编译成 Pattern。
pub fn compile(allocator: std.mem.Allocator, pattern: []const u8) Error!Pattern {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();

    var parser = Parser{ .arena = a, .src = pattern };
    const root = try parser.parseAlt();
    // 允许结尾是 ')' 之外的残余？不允许，PS 会报 invalid regex
    if (parser.pos != pattern.len) return error.InvalidPattern;

    var c = Compiler{ .arena = a };
    try c.emitNode(root);
    _ = try c.emit(.{ .op = .match });

    return .{
        .arena = arena,
        .insts = try c.insts.toOwnedSlice(),
        .classes = try c.classes.toOwnedSlice(),
        .literal = if (parser.has_meta) null else try a.dupe(u8, pattern),
    };
}

/// 递归下降解析器。
const Parser = struct {
    arena: std.mem.Allocator,
    src: []const u8,
    pos: usize = 0,
    /// 出现过任何元字符就置真，用于判断能否走字面量快路径
    has_meta: bool = false,

    fn peek(self: Parser) ?u8 {
        if (self.pos >= self.src.len) return null;
        return self.src[self.pos];
    }

    /// alt := concat ('|' concat)*
    fn parseAlt(self: *Parser) Error!*const Node {
        var items = std.array_list.Managed(*const Node).init(self.arena);
        try items.append(try self.parseConcat());
        while (self.peek() == '|') {
            self.has_meta = true;
            self.pos += 1;
            try items.append(try self.parseConcat());
        }
        if (items.items.len == 1) return items.items[0];
        return self.newNode(.{ .alt = try items.toOwnedSlice() });
    }

    /// concat := repeat*
    fn parseConcat(self: *Parser) Error!*const Node {
        var items = std.array_list.Managed(*const Node).init(self.arena);
        while (self.peek()) |ch| {
            if (ch == '|' or ch == ')') break;
            try items.append(try self.parseRepeat());
        }
        if (items.items.len == 1) return items.items[0];
        return self.newNode(.{ .seq = try items.toOwnedSlice() });
    }

    /// repeat := atom ('*' | '+' | '?')?
    fn parseRepeat(self: *Parser) Error!*const Node {
        const atom = try self.parseAtom();
        const ch = self.peek() orelse return atom;
        return switch (ch) {
            '*' => blk: {
                self.has_meta = true;
                self.pos += 1;
                break :blk try self.newNode(.{ .star = atom });
            },
            '+' => blk: {
                self.has_meta = true;
                self.pos += 1;
                break :blk try self.newNode(.{ .plus = atom });
            },
            '?' => blk: {
                self.has_meta = true;
                self.pos += 1;
                break :blk try self.newNode(.{ .opt = atom });
            },
            else => atom,
        };
    }

    /// atom := '(' alt ')' | '.' | '[' class ']' | '^' | '$' | '\' char | char
    fn parseAtom(self: *Parser) Error!*const Node {
        const ch = self.peek() orelse return self.newNode(.{ .lit = 0 });
        switch (ch) {
            '(' => {
                self.has_meta = true;
                self.pos += 1;
                const inner = try self.parseAlt();
                if (self.peek() != ')') return error.InvalidPattern;
                self.pos += 1;
                return inner;
            },
            ')' => return error.InvalidPattern,
            '.' => {
                self.has_meta = true;
                self.pos += 1;
                return self.newNode(.any);
            },
            '^' => {
                self.has_meta = true;
                self.pos += 1;
                return self.newNode(.begin);
            },
            '$' => {
                self.has_meta = true;
                self.pos += 1;
                return self.newNode(.end);
            },
            '[' => {
                self.has_meta = true;
                self.pos += 1;
                return self.parseClass();
            },
            '\\' => {
                self.has_meta = true;
                self.pos += 1;
                const esc = self.peek() orelse return error.InvalidPattern;
                self.pos += 1;
                return self.newNode(.{ .lit = esc });
            },
            else => {
                self.pos += 1;
                return self.newNode(.{ .lit = ch });
            },
        }
    }

    /// 解析 [ ... ] 字符类。
    fn parseClass(self: *Parser) Error!*const Node {
        var ranges = std.array_list.Managed(Range).init(self.arena);
        var negate = false;
        if (self.peek() == '^') {
            negate = true;
            self.pos += 1;
        }
        var first = true;
        while (self.peek()) |ch| {
            if (ch == ']' and !first) {
                self.pos += 1;
                return self.newNode(.{ .class = .{
                    .negate = negate,
                    .ranges = try ranges.toOwnedSlice(),
                } });
            }
            first = false;
            var lo = ch;
            self.pos += 1;
            if (lo == '\\') {
                lo = self.peek() orelse return error.InvalidPattern;
                self.pos += 1;
            }
            // a-z 形式的区间
            if (self.peek() == '-' and self.pos + 1 < self.src.len and self.src[self.pos + 1] != ']') {
                self.pos += 1;
                var hi = self.src[self.pos];
                self.pos += 1;
                if (hi == '\\') {
                    hi = self.peek() orelse return error.InvalidPattern;
                    self.pos += 1;
                }
                try ranges.append(.{ .lo = lo, .hi = hi });
            } else {
                try ranges.append(.{ .lo = lo, .hi = lo });
            }
        }
        return error.InvalidPattern;
    }

    /// 在 arena 上分配一个节点。
    fn newNode(self: *Parser, node: Node) Error!*const Node {
        const p = try self.arena.create(Node);
        p.* = node;
        return p;
    }
};

/// 把 AST 编译成线性指令。
const Compiler = struct {
    arena: std.mem.Allocator,
    insts: std.array_list.Managed(Inst) = undefined,
    classes: std.array_list.Managed(Class) = undefined,
    inited: bool = false,

    fn ensure(self: *Compiler) void {
        if (self.inited) return;
        self.insts = std.array_list.Managed(Inst).init(self.arena);
        self.classes = std.array_list.Managed(Class).init(self.arena);
        self.inited = true;
    }

    fn emit(self: *Compiler, inst: Inst) Error!u32 {
        self.ensure();
        const idx: u32 = @intCast(self.insts.items.len);
        try self.insts.append(inst);
        return idx;
    }

    fn emitNode(self: *Compiler, n: *const Node) Error!void {
        self.ensure();
        switch (n.*) {
            .lit => |c| _ = try self.emit(.{ .op = .char, .ch = c }),
            .any => _ = try self.emit(.{ .op = .any }),
            .begin => _ = try self.emit(.{ .op = .begin }),
            .end => _ = try self.emit(.{ .op = .end }),
            .class => |cl| {
                const idx: u32 = @intCast(self.classes.items.len);
                try self.classes.append(cl);
                _ = try self.emit(.{ .op = .class, .x = idx });
            },
            .seq => |list| {
                for (list) |x| try self.emitNode(x);
            },
            .alt => |list| {
                var jumps = std.array_list.Managed(u32).init(self.arena);
                for (list, 0..) |br, i| {
                    if (i + 1 < list.len) {
                        const sp = try self.emit(.{ .op = .split });
                        self.insts.items[sp].x = @intCast(self.insts.items.len);
                        try self.emitNode(br);
                        try jumps.append(try self.emit(.{ .op = .jump }));
                        self.insts.items[sp].y = @intCast(self.insts.items.len);
                    } else {
                        try self.emitNode(br);
                    }
                }
                const end: u32 = @intCast(self.insts.items.len);
                for (jumps.items) |j| self.insts.items[j].x = end;
            },
            .star => |body| {
                const l1: u32 = @intCast(self.insts.items.len);
                const sp = try self.emit(.{ .op = .split });
                self.insts.items[sp].x = @intCast(self.insts.items.len);
                try self.emitNode(body);
                _ = try self.emit(.{ .op = .jump, .x = l1 });
                self.insts.items[sp].y = @intCast(self.insts.items.len);
            },
            .plus => |body| {
                const l1: u32 = @intCast(self.insts.items.len);
                try self.emitNode(body);
                const sp = try self.emit(.{ .op = .split });
                self.insts.items[sp].x = l1;
                self.insts.items[sp].y = @intCast(self.insts.items.len);
            },
            .opt => |body| {
                const sp = try self.emit(.{ .op = .split });
                self.insts.items[sp].x = @intCast(self.insts.items.len);
                try self.emitNode(body);
                self.insts.items[sp].y = @intCast(self.insts.items.len);
            },
        }
    }
};

/// ASCII 小写化。
fn toLower(c: u8) u8 {
    return std.ascii.toLower(c);
}

/// 大小写不敏感地比较两个字节。
fn eqIgnoreCase(a: u8, b: u8) bool {
    return toLower(a) == toLower(b);
}

/// 大小写不敏感的子串查找。
pub fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        var ok = true;
        for (needle, 0..) |n, j| {
            if (!eqIgnoreCase(haystack[i + j], n)) {
                ok = false;
                break;
            }
        }
        if (ok) return true;
    }
    return false;
}

// ===== 单元测试 =====
const testing = std.testing;

/// 便捷断言：编译后匹配。
fn expectMatch(pattern: []const u8, text: []const u8) !void {
    var p = try compile(testing.allocator, pattern);
    defer p.deinit();
    try testing.expect(p.match(text));
}

/// 便捷断言：编译后不匹配。
fn expectNoMatch(pattern: []const u8, text: []const u8) !void {
    var p = try compile(testing.allocator, pattern);
    defer p.deinit();
    try testing.expect(!p.match(text));
}

test "字面量大小写不敏感" {
    try expectMatch("python", "Python 3.15");
    try expectMatch("PYTHON", "python");
    try expectNoMatch("rust", "python");
}

test "点号匹配任意字符" {
    try expectMatch("py..on", "python");
    try expectMatch("p.th", "path");
    try expectNoMatch("py..on", "pyon"); // 点不够
}

test "星号与加号" {
    try expectMatch("py.*on", "python");
    try expectMatch("ab*c", "ac");
    try expectMatch("ab*c", "abbbc");
    try expectMatch("ab+c", "abc");
    try expectNoMatch("ab+c", "ac");
}

test "可选问号" {
    try expectMatch("colou?r", "color");
    try expectMatch("colou?r", "colour");
}

test "字符类" {
    try expectMatch("[0-9]+", "abc123");
    try expectMatch("[^0-9]", "abc");
    try expectNoMatch("[^0-9]", "12345");
    try expectMatch("[Pp]ython", "python");
    try expectMatch("[Pp]ython", "Python");
}

test "锚点" {
    try expectMatch("^git$", "git");
    try expectNoMatch("^git$", "github");
    try expectMatch("^git", "github");
    try expectMatch("hub$", "github");
}

test "分支" {
    try expectMatch("node|npm", "npm-cli");
    try expectMatch("node|npm", "nodejs");
    try expectNoMatch("node|npm", "python");
}

test "分组" {
    try expectMatch("(ab)+c", "ababc");
    try expectMatch("(ab)+c", "abc"); // 一组 ab 就够
    try expectNoMatch("(ab)+c", "ac");
}

test "转义" {
    try expectMatch("a\\.b", "a.b");
    try expectNoMatch("a\\.b", "axb");
}

test "非法模式报错" {
    try testing.expectError(error.InvalidPattern, compile(testing.allocator, "(abc"));
    try testing.expectError(error.InvalidPattern, compile(testing.allocator, "[abc"));
}

test "containsIgnoreCase" {
    try testing.expect(containsIgnoreCase("Python", "yth"));
    try testing.expect(containsIgnoreCase("Python", "ythoN"));
    try testing.expect(!containsIgnoreCase("Python", "rust"));
    try testing.expect(containsIgnoreCase("abc", ""));
}

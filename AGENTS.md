# AGENTS.md

给 AI 与协作者的约定。改代码前先读这一页。

## 构建与检查

```powershell
zig build                 # 构建 debug 版
zig build -Doptimize=ReleaseFast
zig build test            # 单元测试，全绿才算完
zig build check           # 只做语义分析，ZLS 保存即调用
zig fmt .                 # 提交前必须跑
```

提交前跑齐：`zig build`、`zig build test`、`zig fmt --check .`。

## 代码风格

- 文件名 `snake_case.zig`，一个子命令一个入口放 `src/cmd/`。
- **单文件超过 ~200 行就拆成同名目录**，`mod.zig` 作入口，其余按职责命名。
  纯逻辑模块（`version.zig`/`manifest.zig`/`regex.zig`）不受此限，它们没有子命令语义。
  不要出现 `info_basic.zig` / `info_meta.zig` 这种扁平前缀堆在 `cmd/` 里 ——
  它们是同一个命令的组成部分，就该待在 `cmd/info/` 下。
- 所有函数都要有中文注释，说明它对齐了 PowerShell 的哪个函数。
- 字符串与内存：谁分配谁释放。manifest 里的字符串指向 arena，**不能单独 free**。
- 目录内引用上层模块用 `"../../xxx.zig"`，同级用 `"xxx.zig"`。

## 兼容契约（最重要）

本项目的唯一目标是**输出与原生 scoop 完全一致**。改任何命令前先跑原生实现看真实输出。

- 版本比较必须逐字对齐 `lib/versions.ps1` 的 `Compare-Version`，
  包括 `1.0rc2 > 1.0rc10` 这种反直觉结果。基准值在 `src/version.zig` 的测试里。
- `arch_specific` 先查 `architecture.<arch>.<key>`，非空才用，否则回退顶层。
- `failed` 判定是「有 app 目录但没有 current」，`NO_JUNCTION` 时恒为 false。
- `Updated` 取 install.json 家族文件的 mtime，不是 app 目录的 mtime。
- `friendly_path` 用的是 `USERPROFILE`，不是 scoop 根目录。
- `Environment` 只替换 `$dir`，`$persist_dir` 原样保留；键按字母序输出。
- **`search` 的判定顺序不能改**：先在整份 JSON 文本上跑正则，不中就直接跳过；
  名字中 → `Binaries` 留空；否则只看**顶层** `bin`（不查 `architecture.<arch>.bin`）。
  `bin` 数组里的 `[exe, alias, ...]` 只取前两个，且是 elseif（exe 命中就不查 alias）。
- `search` 遍历 bucket 时**不能排序**，原生按文件枚举顺序输出。
- `search` 跳过 `deprecated` 目录、非 `.json`、`.` 开头的隐藏文件。

## 性能约定

- `search` 按**文件**并行（`parallel.forEach` 遍历扁平文件表），不是按 bucket ——
  cmontage + spc 占 84% 的文件，按 bucket 并行只用得上 2 个核。
  输出顺序靠「收集顺序 = bucket 顺序 + 枚举顺序」保证，**不要排序**。
- `search` 的耗时几乎全在「打开并读 3.8 万个文件」（55 MB），正则本身很便宜。
- `scan.buildInternal` 先 readdir 收集 app 名，再按 app 并行读 install.json / manifest。
- `export` 每个 bucket 一个任务并行写进各自缓冲区，再按原顺序拼回去。
- `status` 把本地扫描放在独立线程与网络 fetch 重叠（`git fetch` 只动 .git，不改工作区文件）。
- `install_info.readVersionOnly` 用 `std.json.Scanner` 只取顶层 version，别改回全量 parse。
- `git.currentBranch` 优先直接读 `.git/HEAD`，读不到才回退 `git branch --show-current`。

## 校验脚本

`scripts/benchmark.ps1` 计时对比，`scripts/diff-parity.ps1 -AllApps` 逐字段对比。

- 原生一列必须走 `scoop.ps1 -NoProfile`，不能用 `scoop` 命令 —— profile 里的钩子会拦截。
- 表格类命令（list/depends/status）在原生侧先 `ConvertTo-Json` 再比，
  避免 ps1xml 列宽截断与 `wraptext` 折行造成的假差异。
- `ConvertTo-Json`/`ConvertFrom-Json` 往返会把 `DateTime` 变成 `Kind=Utc`，
  而 ps1xml 按 Local 显示，比较前要 `ToLocalTime()`。
- `ConvertTo-Json` 序列化 `DateTime` 得到 WCF 的 `"\/Date(ms)\/"`（UTC 毫秒）。
- 单元素数组 `return` 会被展开成对象，用 `,$array` 保住数组形状。
- 原生前言（`Installed apps:`）是 `Write-Host` 打到 stdout 的，解析 JSON 前要先跳过。
- `search` 的原生输出带前言字符串，用 `Where-Object { $_ -isnot [string] }` 滤掉。
- 表格类命令原生侧要在**子进程里** `Out-String -Width 500`，
  否则默认 80 列会把 `list` 的 Updated 列截成 `...`。

## 钩子的两个坑（务必保持现状）

1. **抓原生命令时 CommandType 不能含 `Function`。**
   如果 `$PROFILE` 里先加载了 scoop-search 的钩子，那里的 `scoop` 是个函数，
   函数的 `.Source` 是函数名本身，`& $prev.ScriptBlock` 执行时 `$script:` 作用域会变，
   内部又落回我们的函数 → call depth overflow。只取 `Application, ExternalScript`
   锁定 `shims\scoop.cmd` / `shims\scoop.ps1`，永远是干净的进程入口。

2. **必须自己 `Update-FormatData` 加载 `ScoopTypes.Format.ps1xml`。**
   原生只在 `scoop-list.ps1` / `scoop-shim.ps1` / `scoop-status.ps1` 内部加载它。
   钩子直接返回对象时那些脚本没跑过，不补这一步 `ScoopApps`/`ScoopStatus`
   会退化成默认的列表视图（一行一个属性）。
   路径要从原生入口往上两级再拼，覆盖 `shims\` 和 `apps\scoop\current\bin\` 两种布局。

`search` 也由 scoop-fast 自己实现（`src/cmd/search/` + `src/regex.zig`），
不依赖 `scoop-search.exe`，两个钩子的加载顺序不再敏感。

## 输出机制

不要自己画表格。所有命令输出 JSON 信封：

```json
{"ok":true,"typename":"ScoopApps","preamble":[{"text":"...","color":"none"}],"items":[...]}
```

钩子把它还原成 PSObject 并打上 TypeName，交给 scoop 自带的 ps1xml 渲染。
`ok:false` 触发静默回退到原生 scoop。

## 踩过的坑

- **`std.process.exit` 不执行 defer**。非 0 退出前必须手动 `out.flush()`，否则输出丢失。
- **`std.Io.Dir.statFile` 遇到 reparse point 会 panic**（`NTSTATUS=0xc0000279`）。
  判断路径存在一律用 `win32.pathExists`（走 `GetFileAttributesW`）。
- **`std.process.Environ` 没有 `.get()`**。要先 `createMap` 得到 `Environ.Map`。
- **`std.array_list.Managed(u8)` 没有 `.writer()`**。用 `std.Io.Writer.Allocating`。
- **`std.Io.Timestamp` 只有 `.nanoseconds: i96`**，没有 `.raw`。
- 测试里不能用 `\\` 多行字符串写 JSON，会 `invalid token`。
- `std.fmt` 的 `{d:0>3}` 对 `i64` 会输出 `+0`，补零要自己写。
- **JSON 字符串里的反斜杠会让 `Scanner.next()` 返回 `.partial_string`**。
  Windows 路径 `"bin\\awk.exe"` 一定触发。直接读 `.string` 只能拿到半截，
  必须走 `nextAllocMax(alloc, .alloc_if_needed, max_len)`，它把分段拼成
  `.string`（借用输入缓冲）或 `.allocated_string`（新分配）。
  借用缓冲的切片生命周期比调用方短，要 `dupe` 出来。
- **`Scanner` 没有 `backUp()`**。想先看 token 再决定怎么读，用 `peekNextTokenType()`。
- **`std.json.Scanner` 的 `.string` 切片在下一次 `next()` 后失效**（内部缓冲复用）。
- **不能用 `parseFromTokenSource` 从流中途解析**，它内部断言
  `end_of_document == scanner.next()`。要局部解析就手写。

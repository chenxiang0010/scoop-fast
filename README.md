# scoop-fast

Scoop 热点命令的 Zig 实现。只替换慢的子命令，其余仍走原生 PowerShell 脚本。

本机实测（10 个 bucket、84 个已装应用、38000 个 manifest、ReleaseFast）：

| 命令 | 原生 | scoop-fast | 提速 |
| --- | --- | --- | --- |
| `scoop list` | 1965 ms | **23 ms** | 85x |
| `scoop status -l` | 3265 ms | **23 ms** | 142x |
| `scoop which <cmd>` | 1385 ms | **22 ms** | 63x |
| `scoop depends <app>` | 1550 ms | **21 ms** | 74x |
| `scoop info <app>` | 1909 ms | **~300 ms** | 6x |
| `scoop export` | 4031 ms | **169 ms** | 24x |
| `scoop status` | 5431 ms | **~fetch 时间** | 1.2–2x |
| `scoop search <query>` | 5933 ms | **520 ms** | 11x |

（`info` 的 300 ms 里约 250 ms 是 `git log -1 -- path` 在 8 万提交的仓库里找最后一次改动，git 本身的成本。）

`status` 的原生耗时随网络波动很大（5–16 s 都见过），
并行后基本等于最慢的那个 bucket，所以提速倍数不稳定。

`search` 单独测（10 个查询逐条与原生比对全部一致）：

| 查询 | 原生 | scoop-fast | scoop-search |
| --- | --- | --- | --- |
| `python` | 5933 ms | **520 ms** | 581 ms |
| `git` | 15154 ms | **~520 ms** | 533 ms |
| `py.*on` | 7034 ms | **~550 ms** | 518 ms |

`search` 的耗时几乎全在「打开并读 3.8 万个文件」（55 MB），正则在里面只占很小一块；
按文件并行（而不是按 bucket）之后才吃满 16 核——两个大 bucket 占了 84% 的文件，
按 bucket 并行时只有 2 个核在干活。

`status` 的加速来自把所有 bucket 的 `git fetch` 并行执行，剩下的时间基本等于最慢的那个 bucket；
本地扫描（含 URL manifest 的 HTTP 拉取）和 fetch 放在两个线程里重叠跑，总耗时 = max(fetch, scan)。
`export` 现在是每个 bucket 一个任务并行跑（每个 bucket 要两次 git 调用 + 递归数 manifest）。

## 安装

### 用 scoop 安装（推荐）

```powershell
scoop bucket add custom https://github.com/chenxiang0010/scoop-bucket
scoop install scoop-fast
```

然后把钩子写进 `$PROFILE`：

```powershell
if (Get-Command scoop-fast -CommandType Application -ErrorAction SilentlyContinue) {
    . ([ScriptBlock]::Create((& scoop-fast --hook | Out-String)))
}
```

### 从源码构建

需要 Zig 0.17.1 及以上。

```powershell
git clone https://github.com/chenxiang0010/scoop-fast
cd scoop-fast
zig build -Doptimize=ReleaseFast
# 产物在 zig-out/bin/scoop-fast.exe
```

构建出的 exe 放进 PATH 任意位置即可（用 scoop 装的话 shim 已经在 PATH 里），
钩子照样加进 `$PROFILE`。

### 钩子做了什么

钩子会定义同名 `scoop` 函数，拦截上表中的子命令，其余命令原样转给原生 scoop。
任何一步出错都静默回退到原生实现，不会破坏现有环境。

它抓回退目标时只认 `Application` / `ExternalScript`，不认 `Function` ——
这样和 scoop-search 的钩子共存也不会互相递归，两者加载顺序随意。

## 原理

`scoop` 的耗时大头是 PowerShell 启动（~760 ms）加载 `lib/core.ps1`（~1200 ms），
真正干活只要几十毫秒。scoop-fast 直接用 Zig 读文件系统，跳过这层开销。

为了保持输出 100% 一致，scoop-fast 不自己画表格，而是输出 JSON 信封：

```json
{
  "ok": true,
  "typename": "ScoopApps",
  "preamble": [{"text": "Installed apps:", "color": "none"}],
  "items": [{"Name": "git", "Version": "2.47.1", "Source": "main", "Updated": "2026-11-30T20:53:58.6484891Z", "Info": ""}]
}
```

钩子用 `ConvertFrom-Json` 还原成对象、打上 `TypeName`，交给 scoop 自带的
`supporting/formats/ScoopTypes.Format.ps1xml` 渲染。所以列宽、对齐、颜色、
管道行为全部与原生一致，无需复刻任何格式化逻辑。

`ok: false` 表示这条命令还没实现或遇到了意外，钩子会安静地回退到原生 scoop。

## 已实现的命令

- `list [query]` — 已安装应用列表
- `status [-l|--local]` — 更新状态，默认并行检查所有仓库
- `which <command>` — 定位 shim 或可执行文件
- `info <app> [-v]` — 应用详情
- `depends <app> [-a|--arch <arch>]` — 按安装顺序列出依赖
- `search <query>` — 在本地 bucket 里搜索，支持完整正则（`New-Object Regex` 的语义）

`export` 也已实现，但它输出的是纯 JSON 文本（scoopfile）而不是对象列表，
所以 hook 不拦截它 —— 直接调 `scoop-fast export`，或把下面这行加进 profile
让它接管原生 export：

```powershell
function scoop-export { & scoop-fast export @args }
```

## 与原生实现的已知差异

1. **`info` 不折行。** 原生按控制台宽度折行长字段（`wraptext`），
   scoop-fast 输出不折行的纯文本。需要折行时自行处理。
2. **`export` 的 `Updated` 是 `"\/Date(ms)\/"` 字符串。**
   原生输出 .NET 文化相关的 DateTime 对象（如「2026年12月13日, 星期日 0:26:55」），
   依赖系统区域设置，不复刻。`scoop import` 只读 Name/Source/Version/Info，往返不受影响。
3. **`which` 对 PowerShell 别名的处理更准确。**
   原生把 `ls` 当成内置别名而查不到，scoop-fast 会返回 shim 的真实目标。
4. **`search` 不复刻 `search_remotes`。**
   原生在本地 0 结果时会去 GitHub API 搜**未安装**的 known bucket
   （`buckets.json` 里 nirsoft / php / nonportable / games 之类），
   逐个拉 `git/trees/HEAD?recursive=1` 做文件名匹配。scoop-fast 只搜本地，
   直接报 `no matches found`。实测这一步能把一次空结果查询拖到 21 s，
   而结果只有名字没有版本和 bin，收益太低。
5. **`search` 与 `scoop-search` 速度相当。**
   `scoop-search` 只做大小写不敏感的子串匹配，scoop-fast 支持完整正则，
   走 Thompson NFA，每个 manifest 都要真跑一遍状态机；按文件并行之后两者互有胜负。

## 开发

```powershell
zig build              # 构建
zig build test         # 单元测试
zig build check        # 只做语义分析（ZLS 保存即检查用）
zig fmt .              # 格式化
```

两个校验脚本（原生一列都走 `scoop.ps1 -NoProfile`，绕开 profile 里的钩子）：

```powershell
.\scripts\benchmark.ps1              # 逐命令计时对比
.\scripts\diff-parity.ps1 -AllApps   # 逐字段对比，所有已装应用
```

`diff-parity.ps1` 的表格类命令在原生侧先 `ConvertTo-Json` 再比，
这样不受 ps1xml 列宽截断和 `wraptext` 折行干扰，比的是真实数据。

模块划分：

```
src/
  main.zig         入口与子命令分发
  args.zig         参数解析
  env.zig          Scoop 根目录与配置解析
  paths.zig        目录布局
  utils.zig        通用工具、分配器、调试日志
  win32.zig        Windows API 绑定（文件属性、时区转换）
  version.zig      版本比较（逐字对齐 Compare-Version）
  manifest.zig     manifest 解析与 arch_specific
  install_info.zig install.json 与当前版本判定
  buckets.zig      bucket 查找与 manifest 定位
  scan.zig         已安装应用索引
  arch.zig         架构判定
  git.zig          git 调用
  http.zig         拉取 URL 形式的 manifest
  parallel.zig     并行 forEach
  ts.zig           ISO 时间格式化
  size.zig         文件大小格式化
  hook.zig         PowerShell 钩子加载器（@embedFile）
  hook.ps1         钩子脚本源码
  regex.zig        极简正则引擎（Thompson NFA，支持 . * + ? | () [] ^ $ \\）
  out/json.zig     JSON 信封
  out/pretty_json.zig  4 空格缩进的 JSON 美化
  cmd/list.zig     简单的单文件命令
  cmd/status.zig
  cmd/which.zig
  cmd/export.zig
  cmd/info/        字段多，拆成一个目录
    mod.zig        主流程（参数、上下文、按序拼装）
    out.zig        输出容器（有序字段 -> JSON）
    ctx.zig        字段构建共用的上下文
    basic.zig      Name/Description/Version/Source/Website/License/Dependencies
    meta.zig       Updated at/by、Manifest、Installed
    size.zig       Installed size
    links.zig      Binaries/Shortcuts
    env.zig        Environment/Path Added
    misc.zig       Suggestions/Notes
    format.zig     字符串格式化工具
    time.zig       时间格式化
  cmd/search/     搜索也拆成一个目录
    mod.zig        主流程（编译正则、并行扫 bucket、拼结果）
    bucket.zig     单 bucket 遍历与 bin 匹配
    fields.zig     流式提取 version 与 bin
  cmd/depends/    依赖求解也拆成一个目录
    mod.zig        主流程（参数、驱动求解、渲染两列）
    resolver.zig   后序遍历、循环检测、manifest 查找
    helpers.zig    安装辅助包判定（7zip/lessmsi/innounp/dark）
  tests.zig        测试聚合入口
```

拆分原则：单文件超过 ~200 行就拆成同名目录，`mod.zig` 作入口，
其余按职责命名，不出现 `xxx_yyy.zig` 这种扁平前缀。

## 许可

MIT

# scoop-fast 的 PowerShell 集成钩子。
#
# 加载方式（写进 $PROFILE）：
#   . ([ScriptBlock]::Create((& scoop-fast --hook | Out-String)))
#
# 原理：拦截 scoop 的热点子命令，改用 scoop-fast 拿 JSON，
# 还原成带 TypeName 的 PSObject，交给 scoop 自带的 ps1xml 渲染，
# 所以列宽、对齐、管道行为与原生 scoop 完全一致。
# 任何一步失败都静默回退到原生 scoop，不会破坏用户环境。
#
# 状态一律放 $global: 而不是 $script:。
# 原因：scoop 的 alias 是 shims\scoop-ls.ps1 这样的脚本，内容就一行 "scoop list"，
# 原生 exec 用 & $cmd_path 在新脚本作用域里执行它。此时函数内的 $script:
# 指向的是那个 alias 脚本的作用域（空的），读不到 profile 里设的值，
# 于是所有 alias（ls/add/rm/i/s）都会静默什么都不输出。

# 在定义函数之前先抓取原生 scoop 的可执行入口。
# 关键：CommandType 只取 Application/ExternalScript，**不要 Function** ——
# 如果 $PROFILE 里已经加载了 scoop-search 的钩子，那里的 scoop 是个函数，
# 抓函数会导致 & 调用时作用域错乱而自我递归（call depth overflow）。
# 这里直接锁定 shims\scoop.ps1，永远是干净的进程入口。
$global:ScoopFastOrig = (Get-Command scoop -CommandType Application, ExternalScript -ErrorAction SilentlyContinue |
    Select-Object -First 1).Source
$global:ScoopFastExe = (Get-Command scoop-fast -CommandType Application -ErrorAction SilentlyContinue |
    Select-Object -First 1).Source

# 加载 scoop 自带的格式定义（ScoopApps / ScoopStatus 的表格列宽都靠它）。
# 原生只在 scoop-list.ps1 / scoop-shim.ps1 / scoop-status.ps1 内部 Update-FormatData，
# 我们直接返回对象时那些脚本没跑过，不补这一步就会退化成默认的列表视图。
$global:ScoopFastFormat = $null
# 原生入口可能是 shims\scoop.ps1（转发脚本）或 apps\scoop\current\bin\scoop.ps1。
# 取它往上两级作为 base：前者得到 scoop 根，后者得到 apps\scoop\current。
# 两条候选覆盖这两种布局，谁先存在用谁。
if ($global:ScoopFastOrig) {
    $base = Split-Path (Split-Path $global:ScoopFastOrig -Parent) -Parent
    $candidates = @(
        (Join-Path $base 'supporting\formats\ScoopTypes.Format.ps1xml'),
        (Join-Path $base 'apps\scoop\current\supporting\formats\ScoopTypes.Format.ps1xml')
    )
    foreach ($fmt in $candidates) {
        if ($fmt -and (Test-Path $fmt)) {
            try {
                Update-FormatData $fmt
                $global:ScoopFastFormat = $fmt
                break
            } catch { }
        }
    }
}

# 回退到原生 scoop。
function Invoke-ScoopFastOrig {
    param([object[]]$Arguments)
    if (-not $global:ScoopFastOrig) { return }
    return & $global:ScoopFastOrig @Arguments
}

function scoop {
    $orig = $global:ScoopFastOrig
    $fast = $global:ScoopFastExe

    # 没有 scoop-fast 或没有参数时，原样交给原生 scoop
    if (-not $fast -or -not $orig -or $args.Count -eq 0) {
        return Invoke-ScoopFastOrig $args
    }

    $cmd = [string]$args[0]
    $rest = @()
    if ($args.Count -gt 1) { $rest = $args[1..($args.Count - 1)] }

    # export 不在此列：它的输出是纯 JSON 文本（scoopfile），
    # 交给 hook 的 PSObject 还原逻辑会被当成对象数组，破坏 JSON 结构。
    # 带副作用的命令直接交给 scoop-fast 自己输出（边执行边打印，退出码透传）
    $sub = if ($rest.Count -gt 0) { [string]$rest[0] } else { '' }
    $isDirect = $false
    if ($cmd -eq 'bucket' -and ($sub -eq 'add' -or $sub -eq 'rm')) { $isDirect = $true }
    if ($cmd -eq 'shim' -and ($sub -eq 'add' -or $sub -eq 'rm' -or $sub -eq 'alter')) { $isDirect = $true }
    if (@('create', 'checkup', 'cleanup', 'reset', 'install', 'uninstall', 'update', 'download', 'import', 'virustotal') -contains $cmd) { $isDirect = $true }
    if ($isDirect) {
        & $fast @args
        return
    }

    $hooked = @('list', 'status', 'which', 'info', 'depends', 'search', 'prefix', 'cache', 'config', 'bucket', 'alias', 'shim', 'hold', 'unhold', 'home', 'help', 'cat')
    if ($hooked -notcontains $cmd) {
        return Invoke-ScoopFastOrig $args
    }

    try {
        $raw = & $fast --json $cmd @rest 2>$null | Out-String
        $payload = $raw | ConvertFrom-Json -ErrorAction Stop
    } catch {
        return Invoke-ScoopFastOrig $args
    }

    if (-not $payload -or -not $payload.ok) {
        return Invoke-ScoopFastOrig $args
    }

    if ($payload.PSObject.Properties['exitCode']) { $global:LASTEXITCODE = [int]$payload.exitCode }

    foreach ($line in $payload.preamble) {
        $noNewline = $false
        if ($line.PSObject.Properties['noNewline']) { $noNewline = [bool]$line.noNewline }
        $hasColor = $line.color -and $line.color -ne 'none'
        if ($hasColor -and $noNewline) {
            Write-Host $line.text -ForegroundColor $line.color -NoNewline
        } elseif ($hasColor) {
            Write-Host $line.text -ForegroundColor $line.color
        } elseif ($noNewline) {
            Write-Host $line.text -NoNewline
        } else {
            Write-Host $line.text
        }
    }

    # 纯文本结果（which/cat）
    if ($payload.PSObject.Properties['text']) {
        if ($payload.text) { return [string]$payload.text }
        return
    }

    if ($null -eq $payload.items) { return }

    $out = @($payload.items | ForEach-Object {
        $o = $_
        # ConvertFrom-Json 已把 ISO 时间串转成 DateTime；若没有则手动转
        if ($o.PSObject.Properties['Updated'] -and $o.Updated -is [string]) {
            try { $o.Updated = [datetime]$o.Updated } catch { }
        }
        if ($payload.typename) { $o.PSObject.TypeNames.Insert(0, $payload.typename) }
        $o
    })

    if ($out.Length -gt 0) { return $out }
}

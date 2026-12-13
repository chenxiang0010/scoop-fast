<#
.SYNOPSIS
    对比 scoop 与 scoop-fast 各命令的耗时。
.DESCRIPTION
    每个命令跑 -Rounds 次取中位数，避免首次冷启动和系统抖动影响结论。

    原生一列直接调用 scoop.ps1 而不是 `scoop` 命令 —— 如果你的 $PROFILE
    里已经加载了 scoop-fast 的钩子，`scoop` 会被拦截，测出来的是 scoop-fast 自己。
.EXAMPLE
    .\scripts\benchmark.ps1
    .\scripts\benchmark.ps1 -Rounds 5 -FastExe D:\code\scoop-fast\zig-out\bin\scoop-fast.exe
#>
[CmdletBinding()]
param(
    [int]$Rounds = 3,
    [string]$FastExe = 'scoop-fast',
    [string]$TestApp = 'git'
)

$ErrorActionPreference = 'Stop'

# 测量一段脚本的中位耗时（毫秒）
function Measure-Median {
    param([scriptblock]$Action, [int]$Count)
    $samples = @()
    for ($i = 0; $i -lt $Count; $i++) {
        $t = Measure-Command { & $Action 2>&1 | Out-Null }
        $samples += [int]$t.TotalMilliseconds
    }
    $sorted = $samples | Sort-Object
    return $sorted[[int][Math]::Floor($sorted.Count / 2)]
}

# 定位原生 scoop.ps1，绕开 $PROFILE 里的钩子
$origScoop = (Get-Command scoop -CommandType ExternalScript -ErrorAction SilentlyContinue |
    Select-Object -First 1).Source
if (-not $origScoop) {
    $origScoop = Join-Path $env:USERPROFILE 'scoop\apps\scoop\current\bin\scoop.ps1'
}
if (-not (Test-Path $origScoop)) {
    throw "找不到原生 scoop.ps1（$origScoop）"
}

# 没显式指定 -FastExe 时，优先用仓库里刚构建出来的产物
if (-not $PSBoundParameters.ContainsKey('FastExe')) {
    $localBuild = Join-Path $PSScriptRoot '..\zig-out\bin\scoop-fast.exe'
    if (Test-Path $localBuild) {
        $FastExe = (Resolve-Path $localBuild).Path
    }
}
if (-not (Get-Command $FastExe -ErrorAction SilentlyContinue) -and -not (Test-Path $FastExe)) {
    throw "找不到 scoop-fast（$FastExe），请先 zig build 或指定 -FastExe"
}

# 用 -NoProfile 起干净的 powershell 跑原生命令，排除 profile 加载时间
$native = { param($a) & powershell -NoProfile -File $origScoop @a }

# 每个用例：名称 + 原生参数 + scoop-fast 参数
$cases = @(
    @{ Name = 'list';      Args = @('list') }
    @{ Name = 'status -l'; Args = @('status', '-l') }
    @{ Name = 'which';     Args = @('which', $TestApp) }
    @{ Name = 'info';      Args = @('info', $TestApp) }
    @{ Name = 'export';    Args = @('export') }
    @{ Name = 'depends';   Args = @('depends', $TestApp) }
    @{ Name = 'status';    Args = @('status') }
)

$results = @()
foreach ($case in $cases) {
    Write-Host "测量 $($case.Name) ..." -ForegroundColor Cyan
    $a = $case.Args
    $nativeMs = Measure-Median -Action { & $native $a } -Count $Rounds
    $fastMs = Measure-Median -Action { & $FastExe --json @a } -Count $Rounds
    $speedup = if ($fastMs -gt 0) { [Math]::Round($nativeMs / $fastMs, 1) } else { 0 }
    $results += [PSCustomObject]@{
        Command = $case.Name
        Native  = "$nativeMs ms"
        Fast    = "$fastMs ms"
        Speedup = "${speedup}x"
        SavedMs = $nativeMs - $fastMs
    }
}

$results | Format-Table -AutoSize
Write-Host ""
Write-Host "总节省：$(($results | Measure-Object -Property SavedMs -Sum).Sum) ms" -ForegroundColor Green
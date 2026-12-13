<#
.SYNOPSIS
    逐字段对比 scoop 与 scoop-fast 的输出，验证兼容性。
.DESCRIPTION
    原生一列直接调用 scoop.ps1（-NoProfile 干净环境），绕开 $PROFILE 里的钩子。
    表格类命令（list/depends/status）在原生侧先 ConvertTo-Json 再比，
    这样不受 ps1xml 列宽截断和 wraptext 折行影响，比的是真实数据。
.EXAMPLE
    .\scripts\diff-parity.ps1
    .\scripts\diff-parity.ps1 -AllApps
#>
[CmdletBinding()]
param(
    [string]$FastExe = 'scoop-fast',
    [string[]]$Apps = @(),
    [switch]$AllApps
)

$ErrorActionPreference = 'Stop'
$script:failures = 0

# 定位原生 scoop.ps1，绕开 profile 里的钩子
$script:origScoop = (Get-Command scoop -CommandType ExternalScript -ErrorAction SilentlyContinue |
    Select-Object -First 1).Source
if (-not $script:origScoop) {
    $script:origScoop = Join-Path $env:USERPROFILE 'scoop\apps\scoop\current\bin\scoop.ps1'
}
if (-not (Test-Path $script:origScoop)) { throw "找不到原生 scoop.ps1（$script:origScoop）" }

# 没显式指定 -FastExe 时，优先用仓库里刚构建出来的产物
if (-not $PSBoundParameters.ContainsKey('FastExe')) {
    $localBuild = Join-Path $PSScriptRoot '..\zig-out\bin\scoop-fast.exe'
    if (Test-Path $localBuild) { $FastExe = (Resolve-Path $localBuild).Path }
}
if (-not (Get-Command $FastExe -ErrorAction SilentlyContinue) -and -not (Test-Path $FastExe)) {
    throw "找不到 scoop-fast（$FastExe）"
}

# 跑原生 scoop，返回纯文本输出（宽给足，避免 Out-String 按 80 列截断）
function Invoke-Native {
    param([string[]]$Arguments)
    $quoted = ($Arguments | ForEach-Object { "'" + ($_ -replace "'", "''") + "'" }) -join ' '
    $cmd = "& '$script:origScoop' $quoted | Out-String -Width 500"
    return & powershell -NoProfile -Command $cmd 2>$null | Out-String
}

# 跑原生 scoop 并转成 JSON 数组，绕过 ps1xml 的列宽截断与折行
function Invoke-NativeJson {
    param([string[]]$Arguments)
    $quoted = ($Arguments | ForEach-Object { "'" + ($_ -replace "'", "''") + "'" }) -join ' '
    $cmd = "& '$script:origScoop' $quoted | ConvertTo-Json -Depth 6 -Compress"
    $raw = & powershell -NoProfile -Command $cmd 2>$null | Out-String
    if ($raw.Trim() -eq '') { return @() }
    # 原生前言（"Installed apps:" 之类）是 Write-Host 直接打到 stdout 的，
    # 会混在 JSON 前面，这里从第一行以 [ 或 { 开头的位置开始截取。
    $lines = $raw -split "`r?`n"
    $start = -1
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match '^\s*[\[\{]') { $start = $i; break }
    }
    if ($start -lt 0) { return @() }
    $json = ($lines[$start..($lines.Count - 1)] -join "`n")
    $parsed = $json | ConvertFrom-Json -ErrorAction SilentlyContinue
    if ($null -eq $parsed) { return @() }
    # 单条结果 ConvertTo-Json 会输出对象而不是数组。
    # 注意 return 会把单元素数组展开成对象，必须用逗号运算符保住数组形状。
    if ($parsed -is [System.Array]) { return ,$parsed }
    return ,@($parsed)
}

# 把值统一成字符串，DateTime 归一成秒级，便于跨格式比较
function Normalize-Value {
    param($Value)
    if ($null -eq $Value) { return '' }
    # ConvertTo-Json/ConvertFrom-Json 往返会把 DateTime 变成 Kind=Utc，
    # 而原生 ps1xml 是按 Local 直接格式化显示的，所以这里要转回本地。
    # 原生 export 的 Updated 是 { value, DisplayHint, DateTime } 包装对象
    if ($Value -is [pscustomobject] -and $Value.PSObject.Properties.Name -contains 'value') {
        return (Normalize-Value $Value.value)
    }
    if ($Value -is [datetime]) {
        $d = if ($Value.Kind -eq [System.DateTimeKind]::Utc) { $Value.ToLocalTime() } else { $Value }
        return $d.ToString('yyyy-MM-dd HH:mm:ss')
    }
    $s = [string]$Value
    # fast 侧输出 ISO 串（UTC），转成秒级本地时间
    if ($s -match '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?Z$') {
        try { return ([datetime]$s).ToLocalTime().ToString('yyyy-MM-dd HH:mm:ss') } catch { return $s }
    }
    # 原生 ConvertTo-Json 把 DateTime 序列化成 WCF 的 "/Date(ms)/"，ms 是 UTC 毫秒
    if ($s -match '^\\?/Date\((-?\d+)\)\\?/$') {
        try {
            $epoch = [datetime]::new(1970, 1, 1, 0, 0, 0, [System.DateTimeKind]::Utc)
            return $epoch.AddMilliseconds([double]$matches[1]).ToLocalTime().ToString('yyyy-MM-dd HH:mm:ss')
        } catch { return $s }
    }
    return ($s -replace "`r?`n", ' ').Trim()
}

# 把 scoop 的 info 表格拆成 字段名 -> 值。
#
# 原生输出会被 wraptext 按控制台宽度折行，续行的缩进等于「冒号所在列 + 1」。
# 折行可能在单词中间断开，所以把续行去掉前导空白后直接接回去（不加分隔符），
# 这样多行字段和 fast 版的不折行输出才能对上。
function ConvertFrom-ScoopTable {
    param([string]$Text)
    $result = [ordered]@{}
    $lines = $Text -split "`r?`n"
    $currentKey = $null
    $col = 0
    foreach ($line in $lines) {
        if ($line -match '^(\S[^:]*?)\s*:\s?(.*)$') {
            $currentKey = $matches[1].Trim()
            $col = $matches[1].Length
            $result[$currentKey] = $matches[2]
        } elseif ($currentKey -and $line.Length -gt $col -and
                  $line.Substring(0, $col).Trim() -eq '') {
            $result[$currentKey] += $line.Trim()
        }
    }
    return $result
}

# 比对单对象输出（info / which）
function Compare-Command {
    param([string]$Name, [string[]]$Arguments)
    $nativeText = Invoke-Native -Arguments $Arguments
    $fastRaw = & $FastExe --json @Arguments 2>$null | Out-String
    $fastEnv = $fastRaw | ConvertFrom-Json -ErrorAction SilentlyContinue

    if (-not $fastEnv -or -not $fastEnv.ok) {
        Write-Host "[FAIL] $Name : scoop-fast 未返回有效结果" -ForegroundColor Red
        $script:failures++
        return
    }

    # which 是纯文本信封
    if ($fastEnv.PSObject.Properties.Name -contains 'text') {
        $nativeLine = ($nativeText -split "`r?`n" | Where-Object { $_.Trim() -ne '' } | Select-Object -First 1)
        $fastLine = [string]$fastEnv.text
        if ($nativeLine -eq $fastLine) {
            Write-Host "[OK]   $Name" -ForegroundColor Green
        } else {
            Write-Host "[DIFF] $Name" -ForegroundColor Yellow
            Write-Host "  native=[$nativeLine]" -ForegroundColor DarkYellow
            Write-Host "  fast  =[$fastLine]" -ForegroundColor DarkYellow
            $script:failures++
        }
        return
    }

    $native = ConvertFrom-ScoopTable -Text $nativeText
    $diffs = @()
    foreach ($prop in $fastEnv.items.PSObject.Properties) {
        $key = $prop.Name
        # fast 版多行字段里的换行，在原生折行输出里是不存在的，去掉后比
        $fastVal = ([string]$prop.Value) -replace "`r?`n", ''
        if (-not $native.Contains($key)) {
            $diffs += "$key : 原生输出缺少该字段"
            continue
        }
        $nativeVal = $native[$key]
        if ($nativeVal -eq $fastVal) { continue }
        # 原生折行会把断行处的空格吃掉（"and then" 折成 "and" + "then"），
        # 所以空白差异不算差异，只比去掉全部空白后的内容。
        if (($nativeVal -replace '\s', '') -eq ($fastVal -replace '\s', '')) { continue }
        $diffs += "$key :`n    native=[$nativeVal]`n    fast  =[$fastVal]"
    }

    if ($diffs.Count -eq 0) {
        Write-Host "[OK]   $Name" -ForegroundColor Green
    } else {
        Write-Host "[DIFF] $Name ($($diffs.Count) 处)" -ForegroundColor Yellow
        $diffs | ForEach-Object { Write-Host "  $_" -ForegroundColor DarkYellow }
        $script:failures += $diffs.Count
    }
}

# 比对多行表格输出（list / depends / status）。
# 原生侧走 ConvertTo-Json，比的是字段值而不是被截断的表格文本。
function Compare-Rows {
    param([string]$Name, [string[]]$Arguments)
    $nativeRows = Invoke-NativeJson -Arguments $Arguments
    $fastRaw = & $FastExe --json @Arguments 2>$null | Out-String
    $fastEnv = $fastRaw | ConvertFrom-Json -ErrorAction SilentlyContinue

    if (-not $fastEnv -or -not $fastEnv.ok) {
        Write-Host "[FAIL] $Name : scoop-fast 未返回有效结果" -ForegroundColor Red
        $script:failures++
        return
    }
    $fastRows = @($fastEnv.items)

    $diffs = @()
    if ($nativeRows.Count -ne $fastRows.Count) {
        $diffs += "行数不同：native=$($nativeRows.Count) fast=$($fastRows.Count)"
    }
    $max = [Math]::Min($nativeRows.Count, $fastRows.Count)
    for ($i = 0; $i -lt $max; $i++) {
        $n = $nativeRows[$i]
        $f = $fastRows[$i]
        # 以 fast 侧的字段名为主逐个比，缺失即报
        foreach ($prop in $f.PSObject.Properties) {
            $key = $prop.Name
            $nv = if ($n.PSObject.Properties.Name -contains $key) { Normalize-Value $n.$key } else { '<缺失>' }
            $fv = Normalize-Value $prop.Value
            if ($nv -ne $fv) {
                $diffs += "第 $($i+1) 行 $key ：native=[$nv] fast=[$fv]"
            }
        }
    }

    if ($diffs.Count -eq 0) {
        Write-Host "[OK]   $Name" -ForegroundColor Green
    } else {
        Write-Host "[DIFF] $Name ($($diffs.Count) 处)" -ForegroundColor Yellow
        $diffs | Select-Object -First 15 | ForEach-Object { Write-Host "  $_" -ForegroundColor DarkYellow }
        $script:failures += $diffs.Count
    }
}


# 比对 export 的 scoopfile JSON（buckets 与 apps 两块，逐字段）
function Compare-Export {
    # scoop export 本身就输出 JSON 文本，不能再套 ConvertTo-Json（会变成字符串）
    $raw = Invoke-Native -Arguments @('export')
    $lines = $raw -split "`r?`n"
    $start = -1
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match '^\s*[\[\{]') { $start = $i; break }
    }
    if ($start -lt 0) {
        Write-Host "[FAIL] export : 原生输出无法解析" -ForegroundColor Red
        $script:failures++
        return
    }
    $native = ($lines[$start..($lines.Count - 1)] -join "`n") | ConvertFrom-Json
    $fast = & $FastExe export 2>$null | Out-String | ConvertFrom-Json

    $diffs = @()
    foreach ($section in @('buckets', 'apps')) {
        $nv = @($native.$section)
        $fv = @($fast.$section)
        if ($nv.Count -ne $fv.Count) {
            $diffs += "$section 数量不同：native=$($nv.Count) fast=$($fv.Count)"
        }
        $max = [Math]::Min($nv.Count, $fv.Count)
        for ($i = 0; $i -lt $max; $i++) {
            foreach ($prop in $fv[$i].PSObject.Properties) {
                $key = $prop.Name
                $a = if ($nv[$i].PSObject.Properties.Name -contains $key) { Normalize-Value $nv[$i].$key } else { '<缺失>' }
                $b = Normalize-Value $prop.Value
                if ($a -ne $b) { $diffs += "$section[$i].$key ：native=[$a] fast=[$b]" }
            }
        }
    }

    if ($diffs.Count -eq 0) {
        Write-Host "[OK]   export" -ForegroundColor Green
    } else {
        Write-Host "[DIFF] export ($($diffs.Count) 处)" -ForegroundColor Yellow
        $diffs | Select-Object -First 15 | ForEach-Object { Write-Host "  $_" -ForegroundColor DarkYellow }
        $script:failures += $diffs.Count
    }
}

# 比对 status -l（本地模式，无网络）的前言与表格内容
function Compare-Status {
    $nativeText = Invoke-Native -Arguments @('status', '-l')
    $fastRaw = & $FastExe --json status -l 2>$null | Out-String
    $fastEnv = $fastRaw | ConvertFrom-Json -ErrorAction SilentlyContinue
    if (-not $fastEnv -or -not $fastEnv.ok) {
        Write-Host "[FAIL] status -l : scoop-fast 未返回有效结果" -ForegroundColor Red
        $script:failures++
        return
    }
    $diffs = @()
    # 前言文本逐条对齐（原生在前言后可能还有 "Everything is ok!"）
    $fastPre = @($fastEnv.preamble | ForEach-Object { $_.text })
    foreach ($line in $fastPre) {
        if ($nativeText -notmatch [regex]::Escape($line)) {
            $diffs += "前言缺少：$line"
        }
    }
    $nativeItems = @(Invoke-NativeJson -Arguments @('status', '-l'))
    $fastItems = @($fastEnv.items)
    if ($nativeItems.Count -ne $fastItems.Count) {
        $diffs += "条目数不同：native=$($nativeItems.Count) fast=$($fastItems.Count)"
    }
    if ($diffs.Count -eq 0) {
        Write-Host "[OK]   status -l" -ForegroundColor Green
    } else {
        Write-Host "[DIFF] status -l ($($diffs.Count) 处)" -ForegroundColor Yellow
        $diffs | ForEach-Object { Write-Host "  $_" -ForegroundColor DarkYellow }
        $script:failures += $diffs.Count
    }
}

# 确定要测的 app 列表
if ($AllApps) {
    $Apps = (Get-ChildItem "$env:USERPROFILE\scoop\apps" -Directory |
        Where-Object { $_.Name -ne 'scoop' }).Name
} elseif ($Apps.Count -eq 0) {
    $Apps = @('git', '7zip', 'aria2')
}

Write-Host "== which 对比 ==" -ForegroundColor Cyan
Compare-Command -Name 'which git' -Arguments @('which', 'git')

Write-Host ""
Write-Host "== info 对比（$($Apps.Count) 个 app）==" -ForegroundColor Cyan
foreach ($app in $Apps) {
    Compare-Command -Name "info $app" -Arguments @('info', $app)
}

Write-Host ""
Write-Host "== list 对比 ==" -ForegroundColor Cyan
Compare-Rows -Name 'list' -Arguments @('list')

Write-Host ""
Write-Host "== list <query> 对比 ==" -ForegroundColor Cyan
Compare-Rows -Name 'list git' -Arguments @('list', 'git')

Write-Host ""
Write-Host "== depends 对比（$($Apps.Count) 个 app）==" -ForegroundColor Cyan
foreach ($app in $Apps) {
    Compare-Rows -Name "depends $app" -Arguments @('depends', $app)
}

Write-Host ""
Write-Host "== export 对比 ==" -ForegroundColor Cyan
Compare-Export

Write-Host ""
Write-Host "== status -l 对比 ==" -ForegroundColor Cyan
Compare-Status

Write-Host ""
if ($script:failures -eq 0) {
    Write-Host "全部一致" -ForegroundColor Green
    exit 0
} else {
    Write-Host "共 $($script:failures) 处差异" -ForegroundColor Red
    exit $script:failures
}

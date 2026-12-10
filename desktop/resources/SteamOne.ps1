<#
.SYNOPSIS
  Steam 统一入口：一条命令同时管理「社区直连 / CM 中继 / 下载通道」，并把结果合并成
  一份 KEY=VALUE 交给桌面端。

.DESCRIPTION
  契约见 docs/spec-steam-unified.md §4.2（字段与顺序逐字）、§6.3（单次 UAC 路径）、
  §7（可测试性）、§8（降级矩阵）。本脚本只做编排，不做任何通道自身的实现：

    SteamProxy.ps1   -Action enable|disable|status|test   社区（Caddy 域前置）
    cm-splitter.ps1  -Action enable|disable|status|test   CM 中继
    steam-download.ps1 -Action enable|disable|status|test 下载通道

  不变量：
    I-4  每次 enable / disable 最多一次 UAC —— 本脚本自己提权一次，三个子脚本一律
         `-NoElevate`；`-AsChild` 存在时永不再提权（防进程炸弹）。
    I-7  未就绪通道绝不写 hosts —— 由各子脚本自行判定（中继未监听 / Caddy 未起）。
    I-8  单通道失败不阻塞其余 —— 每个子脚本独立 try，失败只写该通道的 ERR。

  输出：纯文本 KEY=VALUE；status 恒退出码 0；enable / disable 在 CODE=error 时退出 1，
  CODE=partial 时退出 0（前端按字段渲染，不看退出码）。

.PARAMETER Action
  status | enable | disable | test（默认 status）

.EXAMPLE
  # 离线自检（不弹 UAC、不碰真实 hosts）
  pwsh -File SteamOne.ps1 -Action status -HostsFile .\tmp\hosts -NoElevate -DryRun

.EXAMPLE
  pwsh -File SteamOne.ps1 -Action enable
  pwsh -File SteamOne.ps1 -Action disable
#>
[CmdletBinding()]
param(
    [ValidateSet('status', 'enable', 'disable', 'test')][string]$Action = 'status',

    # --- 通用 ---
    [string]$HostsFile = '',
    [string]$StateDir = '',
    # S13：日志目录可单独覆盖；默认跟随 StateDir（最终落在 %LOCALAPPDATA%\SteamUnified）
    [string]$LogDir = '',
    [switch]$DryRun,
    [switch]$NoElevate,

    # --- 内部：提权子进程 ---
    [switch]$AsChild,
    [string]$ResultFile = '',

    # --- 通道开关 ---
    [switch]$NoCommunity,
    [switch]$NoCm,
    [switch]$NoDownload,

    [int]$TimeoutSec = 120
)

$ErrorActionPreference = 'Continue'

# 输出被管道抓走时（桌面端 / 自测），统一按 UTF-8 写；否则 PS 5.1 会按 OEM 代码页
# 输出，父进程按 UTF-8 解码就把中文全解成 U+FFFD（CH_*_ERR 变成乱码）。
if ([Console]::IsOutputRedirected) {
    try { [Console]::OutputEncoding = New-Object Text.UTF8Encoding($false) } catch { }
}

# ==================== 全局 ====================

$script:Root = $PSScriptRoot
# S13：运行期产物（汇总日志 / 子进程 state）默认落 %LOCALAPPDATA%\SteamUnified，
# 取不到回退 %TEMP%\SteamUnified；不再写进随包资源目录。
$script:DefaultRuntimeDir = if ($env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA 'SteamUnified' } else { Join-Path ([IO.Path]::GetTempPath()) 'SteamUnified' }
$StateDirExplicit = [bool]$StateDir
$LogDirExplicit   = [bool]$LogDir
if (-not $StateDir) { $StateDir = $script:DefaultRuntimeDir }
if (-not $LogDir) { $LogDir = $StateDir }
$script:StateDir = $StateDir
$script:LogDir = $LogDir
foreach ($d in @($script:StateDir, $script:LogDir)) {
    if (-not (Test-Path -LiteralPath $d)) { try { New-Item -ItemType Directory -Path $d -Force | Out-Null } catch { } }
}
$script:LogPath = Join-Path $script:LogDir 'steam-one.log'
$script:SystemHosts = Join-Path $env:SystemRoot 'System32\drivers\etc\hosts'
$script:HostsPath = if ($HostsFile) { $HostsFile } else { $script:SystemHosts }
$script:IsAdmin = $false
try {
    $principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    $script:IsAdmin = [bool]$principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
} catch { $script:IsAdmin = $false }

$script:StartTime = Get-Date
$script:CommunityMarker = '# === SteamCommunity BEGIN ==='
$script:CommunityEnd = '# === SteamCommunity END ==='
$script:CmMarker = '# === SteamCM BEGIN ==='
$script:CmEnd = '# === SteamCM END ==='
$script:DlMarker = '# === SteamDownload BEGIN ==='
$script:DlEnd = '# === SteamDownload END ==='

# ==================== 基础工具 ====================

function Format-Err($e) {
    if ($null -eq $e) { return '未知错误' }
    $msg = ''
    try { $msg = $e.Exception.Message } catch { }
    if (-not $msg) { try { $msg = [string]$e } catch { $msg = '未知错误' } }
    $msg = ($msg -replace "`r", ' ') -replace "`n", ' '
    $msg = $msg.Trim()
    if ($msg.Length -gt 240) { $msg = $msg.Substring(0, 240) + '…' }
    if (-not $msg) { $msg = '未知错误' }
    return $msg
}

function Write-Log([string]$Message) {
    $line = '[' + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + '] ' + $Message
    try { Add-Content -LiteralPath $script:LogPath -Value $line -Encoding UTF8 -ErrorAction SilentlyContinue } catch { }
}

# F6①：子进程状态采集失败时，失败原因必须能落到 CH_*_ERR；stderr 为空就带退出码。
function Format-ChildProbeErr($o, [string]$Label) {
    if ($o -and $o.Err) { return $Label + '：' + ([string]$o.Err).Trim() }
    $code = 0
    if ($o) { $code = [int]$o.Code }
    return $Label + '（退出码 ' + $code + '，无 stderr）'
}

# 参数里可能带空格（例如临时 hosts 路径），拼命令行时逐项加引号
function Join-ArgLine([string[]]$Argv) {
    $parts = @()
    foreach ($a in $Argv) {
        if ($null -eq $a) { continue }
        if ($a -match '[\s"]' -and -not $a.StartsWith('"')) {
            $parts += ('"' + ($a -replace '"', '\"') + '"')
        } else {
            $parts += $a
        }
    }
    return ($parts -join ' ')
}

# 调一个同级脚本，返回 @{ Ok; Code; Out; Err }；elevated=true 时走 runas（只用于 self）
function Invoke-Child([string]$Name, [string[]]$Argv, [bool]$Elevated) {
    $res = @{ Ok = $false; Code = -1; Out = ''; Err = '' }
    $path = Join-Path $script:Root $Name
    if (-not (Test-Path -LiteralPath $path)) {
        $res.Err = '脚本缺失：' + $Name
        return $res
    }
    $argLine = Join-ArgLine $Argv

    if (-not $Elevated) {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = 'powershell.exe'
        $psi.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "' + $path + '" ' + $argLine
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.CreateNoWindow = $true
        # 子脚本在管道下会写 UTF-8（见各脚本头部），这里显式按 UTF-8 解码，
        # 不能依赖父进程的 OEM 代码页，否则 CH_*_ERR 会是 U+FFFD 乱码。
        $psi.StandardOutputEncoding = New-Object Text.UTF8Encoding($false)
        $psi.StandardErrorEncoding = New-Object Text.UTF8Encoding($false)
        $psi.WorkingDirectory = $script:Root
        foreach ($k in @('HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY', 'http_proxy', 'https_proxy', 'all_proxy')) {
            try { [void]$psi.EnvironmentVariables.Remove($k) } catch { }
        }
        try {
            $p = [System.Diagnostics.Process]::Start($psi)
        } catch {
            $res.Err = Format-Err $_
            return $res
        }
        $outTask = $p.StandardOutput.ReadToEndAsync()
        $errTask = $p.StandardError.ReadToEndAsync()
        Write-Log ('child ' + $Name + ' start pid=' + $p.Id)
        $ms = [Math]::Max(5000, $TimeoutSec * 1000)
        if (-not $p.WaitForExit($ms)) {
            try { $p.Kill() } catch { }
            $res.Code = 124
            $res.Err = '超时（' + $TimeoutSec + 's）：' + $Name
            return $res
        }
        # 中继 daemon 可能继承了子进程的 stdout 管道：子进程退出后 EOF 不会来，
        # 直接 .Result 会把父进程永久卡住。这里限时收流，取不到就关流降级。
        Write-Log ('child ' + $Name + ' exited code=' + $p.ExitCode)
        try { [void]$outTask.Wait(4000) } catch { }
        try { [void]$errTask.Wait(4000) } catch { }
        Write-Log ('child ' + $Name + ' streams outDone=' + $outTask.IsCompleted + ' errDone=' + $errTask.IsCompleted)
        if (-not $outTask.IsCompleted) { try { $p.StandardOutput.Close() } catch { } }
        if (-not $errTask.IsCompleted) { try { $p.StandardError.Close() } catch { } }
        try { [void]$outTask.Wait(1500) } catch { }
        try { [void]$errTask.Wait(1500) } catch { }
        try { $res.Out = $outTask.Result } catch { $res.Out = '' }
        try { $res.Err = $errTask.Result } catch { $res.Err = '' }
        $res.Code = $p.ExitCode
        $res.Ok = ($p.ExitCode -eq 0)
        return $res
    }

    # 提权：不能重定向 stdout（UseShellExecute=true），走 -ResultFile 回传
    $rf = Join-Path $env:TEMP ('steam-one-' + [guid]::NewGuid().ToString('N') + '.txt')
    $full = $argLine
    if ($Name -ne 'SteamProxy.ps1') { $full = ($full + ' -ResultFile "' + $rf + '"').Trim() }
    try {
        $sp = Start-Process -FilePath 'powershell.exe' `
            -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File "' + $path + '" ' + $full) `
            -Verb RunAs -WindowStyle Hidden -PassThru -ErrorAction Stop
    } catch {
        $ex = $_.Exception
        $native = 0
        try { $native = [int]$ex.InnerException.NativeErrorCode } catch { }
        if (-not $native) { try { $native = [int]$ex.NativeErrorCode } catch { } }
        $res.Code = $native
        $res.Err = Format-Err $_
        return $res
    }
    $ms = [Math]::Max(5000, $TimeoutSec * 1000)
    if (-not $sp.WaitForExit($ms)) {
        $res.Code = 124
        $res.Err = '提权子进程超时（' + $TimeoutSec + 's）'
    } else {
        $res.Code = $sp.ExitCode
        $res.Ok = ($sp.ExitCode -eq 0)
    }
    if (Test-Path -LiteralPath $rf) {
        try { $res.Out = [IO.File]::ReadAllText($rf, [Text.Encoding]::UTF8) } catch { }
        Remove-Item -LiteralPath $rf -Force -ErrorAction SilentlyContinue
    }
    return $res
}

function ConvertFrom-Kv([string]$Text) {
    $h = @{}
    if (-not $Text) { return $h }
    foreach ($line in ($Text -split "`r?`n")) {
        $m = [regex]::Match($line, '^([A-Z][A-Z0-9_]*)=(.*)$')
        if ($m.Success) { $h[$m.Groups[1].Value] = $m.Groups[2].Value.Trim() }
    }
    return $h
}

function Get-KvInt($Table, [string]$Key) {
    if (-not $Table.ContainsKey($Key)) { return 0 }
    $v = 0
    if ([int]::TryParse([string]$Table[$Key], [ref]$v)) { return $v }
    return 0
}

function Get-KvStr($Table, [string]$Key) {
    if ($Table.ContainsKey($Key)) { return [string]$Table[$Key] }
    return ''
}

function Get-KvNum($Table, [string]$Key) {
    if (-not $Table.ContainsKey($Key)) { return 0.0 }
    $d = 0.0
    $styles = [Globalization.NumberStyles]::Float
    $ci = [Globalization.CultureInfo]::InvariantCulture
    if ([double]::TryParse([string]$Table[$Key], $styles, $ci, [ref]$d)) { return $d }
    return 0.0
}

function Format-Num([double]$Value, [string]$Fmt) {
    return $Value.ToString($Fmt, [Globalization.CultureInfo]::InvariantCulture)
}

# ==================== hosts 读取（只读不写，写由子脚本负责） ====================

function Get-AnsiEncoding {
    try {
        $acp = [int][Globalization.CultureInfo]::CurrentCulture.TextInfo.ANSICodePage
        if ($acp -gt 0) { return [Text.Encoding]::GetEncoding($acp) }
    } catch { }
    return [Text.Encoding]::UTF8
}

function Read-HostsText {
    $r = @{ Ok = $false; Text = ''; Err = '' }
    try {
        if (-not (Test-Path -LiteralPath $script:HostsPath)) {
            $r.Err = 'hosts 文件不存在：' + $script:HostsPath
            return $r
        }
        $bytes = [IO.File]::ReadAllBytes($script:HostsPath)
        $enc = Get-AnsiEncoding
        $offset = 0
        if ($bytes.Length -ge 3 -and $bytes[0] -eq 239 -and $bytes[1] -eq 187 -and $bytes[2] -eq 191) {
            $enc = New-Object Text.UTF8Encoding($true); $offset = 3
        } elseif ($bytes.Length -ge 2 -and $bytes[0] -eq 255 -and $bytes[1] -eq 254) {
            $enc = [Text.Encoding]::Unicode; $offset = 2
        } elseif ($bytes.Length -ge 2 -and $bytes[0] -eq 254 -and $bytes[1] -eq 255) {
            $enc = [Text.Encoding]::BigEndianUnicode; $offset = 2
        }
        $r.Text = $enc.GetString($bytes, $offset, $bytes.Length - $offset)
        $r.Ok = $true
    } catch {
        $r.Err = Format-Err $_
    }
    return $r
}

# 块存在 → 0/1/2 里 0 不存在；expectLines 为空时只判存在性（返回 2 表示存在）
function Get-BlockTri([string]$Text, [string]$Begin, [string]$End, [string[]]$ExpectLines) {
    if (-not $Text) { return 0 }
    $m = [regex]::Match($Text, '(?s)' + [regex]::Escape($Begin) + '.*?' + [regex]::Escape($End))
    if (-not $m.Success) { return 0 }
    if (-not $ExpectLines -or $ExpectLines.Count -eq 0) { return 2 }
    $inner = @()
    foreach ($l in ($m.Value -split "`r?`n")) {
        $t = $l.Trim()
        if (-not $t) { continue }
        if ($t -eq $Begin -or $t -eq $End) { continue }
        $inner += $t
    }
    $want = @($ExpectLines | ForEach-Object { $_.Trim() })
    if ($inner.Count -ne $want.Count) { return 2 }
    for ($i = 0; $i -lt $want.Count; $i++) {
        if ($inner[$i] -ne $want[$i]) { return 2 }
    }
    return 1
}

function Get-CommunityHostsTri($Table) {
    $v = Get-KvInt $Table 'SP_HOSTS'
    if (-not $script:ForceLiveHosts -and $Table.ContainsKey('SP_HOSTS')) { return $v }
    $h = Read-HostsText
    if (-not $h.Ok) { return 0 }
    return (Get-BlockTri $h.Text $script:CommunityMarker $script:CommunityEnd @(
        '127.0.0.1 steamcommunity.com', '127.0.0.1 www.steamcommunity.com'))
}

function Get-CmHostsTri($Table) {
    if (-not $script:ForceLiveHosts -and $Table.ContainsKey('CM_HOSTS')) {
        if ((Get-KvInt $Table 'CM_HOSTS_STALE') -eq 1) { return 2 }
        return (Get-KvInt $Table 'CM_HOSTS')
    }
    $h = Read-HostsText
    if (-not $h.Ok) { return 0 }
    return (Get-BlockTri $h.Text $script:CmMarker $script:CmEnd @())
}

function Get-DlHostsTri($Table) {
    if (-not $script:ForceLiveHosts -and $Table.ContainsKey('DL_HOSTS')) { return (Get-KvInt $Table 'DL_HOSTS') }
    $h = Read-HostsText
    if (-not $h.Ok) { return 0 }
    return (Get-BlockTri $h.Text $script:DlMarker $script:DlEnd @())
}

function Get-HostsErrorText($Table) {
    foreach ($k in @('SP_HOSTS_ERR', 'CM_HOSTS_ERR', 'DL_HOSTS_ERR')) {
        if ($Table.ContainsKey($k) -and $Table[$k]) { return [string]$Table[$k] }
    }
    return ''
}

# ==================== 单通道采集 ====================

$script:LastKv = @{}
# F29：disable 的结算以 hosts 现场为准：并发/异步时子进程可能报 SP_HOSTS=1 而文件已清干净，
# 前端照 KV 落终态就会永远停在「部分可用」。
$script:ForceLiveHosts = $false

function New-ChannelInfo {
    return @{ Enabled = 0; Detail = ''; Err = ''; Pid = 0; Extra = @{}; Raw = @{} }
}

function Convert-CommunityKv($kv) {
    $c = New-ChannelInfo
    $c.Raw = $kv
    if (-not $kv.ContainsKey('SP_CADDY')) { return $null }
    $running = ((Get-KvInt $kv 'SP_CADDY') -eq 1)
    $listen = ((Get-KvInt $kv 'SP_PORT443') -eq 1)
    $hosts = Get-CommunityHostsTri $kv
    if ($running -and $listen -and $hosts -eq 1) {
        $c.Enabled = 1
        $c.Detail = 'Caddy 运行中，443 已监听，hosts 已指向 127.0.0.1'
    } elseif (-not $running -and $hosts -eq 0) {
        $c.Detail = '未启用（Caddy 未运行，hosts 无社区块）'
    } else {
        $c.Detail = '状态不完整：Caddy=' + (Get-KvInt $kv 'SP_CADDY') + ' 443=' + (Get-KvInt $kv 'SP_PORT443') + ' hosts=' + $hosts
    }
    $c.Err = Get-KvStr $kv 'SP_ERR'
    if (-not $c.Err) { $c.Err = Get-KvStr $kv 'SP_HOSTS_ERR' }
    # F6①：子进程没给 SP_ERR 时，至少把「哪里不齐」变成机器可读的一行，
    # 否则 UI 只能看到 CH_COMMUNITY_ERR= 空、原因埋在 DETAIL 里。
    if (-not $c.Err -and $c.Enabled -ne 1 -and ($running -or $listen -or $hosts -ne 0)) {
        $c.Err = '社区未就绪：Caddy=' + (Get-KvInt $kv 'SP_CADDY') + ' 443=' + (Get-KvInt $kv 'SP_PORT443') + ' hosts=' + $hosts
    }
    # spec v1.1.2：CH_COMMUNITY_DETAIL 必须带上游原文，面板上能直接看到「为什么」。
    if ($c.Err) { $c.Detail = $c.Detail + '；' + $c.Err }
    $spHint = Get-KvStr $kv 'SP_HINT'
    if ($spHint) { $c.Detail = $c.Detail + '；' + $spHint }
    return $c
}

function Convert-CmKv($kv) {
    $c = New-ChannelInfo
    $c.Raw = $kv
    if (-not $kv.ContainsKey('CM_ENABLED')) { return $null }
    $c.Enabled = Get-KvInt $kv 'CM_ENABLED'
    $c.Pid = Get-KvInt $kv 'CM_PID'
    $c.Extra['Listeners'] = Get-KvInt $kv 'CM_LISTENERS'
    $c.Extra['Dc'] = Get-KvInt $kv 'CM_DC'
    $c.Extra['Hosts'] = Get-CmHostsTri $kv
    if ($c.Enabled -eq 1) { $c.Detail = '中继运行中，' + $c.Extra['Listeners'] + ' 个监听' }
    elseif ($c.Extra['Hosts'] -eq 0) { $c.Detail = '未启用（无监听，hosts 无 CM 块）' }
    else { $c.Detail = '状态不完整：监听 ' + $c.Extra['Listeners'] + ' 个，hosts=' + $c.Extra['Hosts'] }
    $c.Err = Get-KvStr $kv 'CM_ERR'
    if (-not $c.Err) { $c.Err = Get-KvStr $kv 'CM_HOSTS_ERR' }
    if (-not $c.Err -and $c.Enabled -ne 1 -and ($c.Extra['Listeners'] -gt 0 -or $c.Extra['Hosts'] -ne 0)) {
        $c.Err = 'CM 未就绪：监听 ' + $c.Extra['Listeners'] + ' 个，hosts=' + $c.Extra['Hosts']
    }
    return $c
}

function Convert-DlKv($kv) {
    $c = New-ChannelInfo
    $c.Raw = $kv
    if (-not $kv.ContainsKey('DL_ENABLED')) { return $null }
    # F9：ENABLED 只有三个条件同时成立才算：中继在有监听 ∧ hosts 下载段就位 ∧ state 齐备
    $rawEnabled = Get-KvInt $kv 'DL_ENABLED'
    $c.Pid = Get-KvInt $kv 'DL_PID'
    $c.Extra['Listeners'] = Get-KvInt $kv 'DL_LISTENERS'
    $c.Extra['Mapped'] = Get-KvInt $kv 'DL_MAPPED'
    $c.Extra['Hosts'] = Get-DlHostsTri $kv
    $c.Extra['StateOk'] = Get-KvInt $kv 'DL_STATE_OK'
    $listenOk = ($rawEnabled -eq 1) -and ($c.Extra['Listeners'] -gt 0)
    $hostsOk = ($c.Extra['Hosts'] -eq 1)
    $stateOk = ($c.Extra['StateOk'] -eq 1)
    $c.Enabled = if ($listenOk -and $hostsOk -and $stateOk) { 1 } else { 0 }
    $why = @()
    if (-not $listenOk) { $why += ('中继未运行/无监听（listeners=' + $c.Extra['Listeners'] + '）') }
    if (-not $hostsOk) { $why += ('hosts 下载段未就位（state=' + $c.Extra['Hosts'] + '）') }
    if (-not $stateOk) { $why += 'state 文件缺失或不可解析' }
    if ($c.Enabled -eq 1) { $c.Detail = '中继运行中，' + $c.Extra['Listeners'] + ' 个监听 / ' + $c.Extra['Mapped'] + ' 个映射' }
    elseif ($rawEnabled -ne 1 -and $c.Extra['Hosts'] -eq 0 -and $c.Extra['Listeners'] -eq 0) { $c.Detail = '未启用（无监听，hosts 无下载块）' }
    else { $c.Detail = '状态不完整：' + ($why -join '；') }
    $c.Err = Get-KvStr $kv 'DL_ERR'
    if (-not $c.Err) { $c.Err = Get-KvStr $kv 'DL_HOSTS_ERR' }
    # F23：state 文件缺不等于故障——从没启用过的机器本来就没有 state。
    # 只有「这条通道确实有动作」（raw enabled / 有监听 / 有映射 / hosts 段存在）才合成 Err。
    if (-not $c.Err -and $c.Enabled -ne 1 -and ($rawEnabled -eq 1 -or $c.Extra['Listeners'] -gt 0 -or $c.Extra['Hosts'] -ne 0 -or $c.Extra['Mapped'] -gt 0)) {
        $c.Err = '下载未就绪：' + ($why -join '；')
    }
    return $c
}

function Get-CommunityChannel {
    $c = New-ChannelInfo
    if ($NoCommunity) { $c.Detail = '已按 -NoCommunity 跳过'; return $c }
    if (-not (Test-Path -LiteralPath (Join-Path $script:Root 'SteamProxy.ps1'))) {
        $c.Err = '脚本缺失：SteamProxy.ps1'
        $c.Detail = '社区直连不可用'
        return $c
    }
    $argv = @('-Action', 'status', '-NoElevate', '-NoGui')
    if ($HostsFile) { $argv += @('-HostsFile', $HostsFile) }
    if ($DryRun) { $argv += '-DryRun' }
    $o = Invoke-Child 'SteamProxy.ps1' $argv $false
    $kv = ConvertFrom-Kv $o.Out
    $x = Convert-CommunityKv $kv
    if ($null -eq $x) {
        $c.Err = Format-ChildProbeErr $o '状态采集失败'
        $c.Detail = '社区直连状态未知'
        $c.Raw = $kv
        return $c
    }
    return $x
}

function Get-CmChannel {
    $c = New-ChannelInfo
    if ($NoCm) { $c.Detail = '已按 -NoCm 跳过'; return $c }
    if (-not (Test-Path -LiteralPath (Join-Path $script:Root 'cm-splitter.ps1'))) {
        $c.Err = '脚本缺失：cm-splitter.ps1'
        $c.Detail = 'CM 中继不可用'
        return $c
    }
    $argv = @('-Action', 'status')
    if ($HostsFile) { $argv += @('-HostsFile', $HostsFile) }
    if ($NoElevate) { $argv += '-NoElevate' }
    if ($DryRun) { $argv += '-DryRun' }
    $o = Invoke-Child 'cm-splitter.ps1' $argv $false
    $kv = ConvertFrom-Kv $o.Out
    $x = Convert-CmKv $kv
    if ($null -eq $x) {
        $c.Err = Format-ChildProbeErr $o '状态采集失败'
        $c.Detail = 'CM 中继状态未知'
        $c.Raw = $kv
        return $c
    }
    return $x
}

function Get-DlChannel {
    $c = New-ChannelInfo
    if ($NoDownload) { $c.Detail = '已按 -NoDownload 跳过'; return $c }
    if (-not (Test-Path -LiteralPath (Join-Path $script:Root 'steam-download.ps1'))) {
        $c.Err = '脚本缺失：steam-download.ps1'
        $c.Detail = '下载通道不可用'
        return $c
    }
    $argv = @('-Action', 'status', '-NoProbe')
    if ($HostsFile) { $argv += @('-HostsFile', $HostsFile) }
    if ($StateDir -and $StateDir -ne $script:Root) { $argv += @('-StateDir', $StateDir) }
    if ($NoElevate) { $argv += '-NoElevate' }
    if ($DryRun) { $argv += '-DryRun' }
    $o = Invoke-Child 'steam-download.ps1' $argv $false
    $kv = ConvertFrom-Kv $o.Out
    $x = Convert-DlKv $kv
    if ($null -eq $x) {
        $c.Err = Format-ChildProbeErr $o '状态采集失败'
        $c.Detail = '下载通道状态未知'
        $c.Raw = $kv
        return $c
    }
    return $x
}

function Get-BondChannel {
    $c = New-ChannelInfo
    $links = 0
    $names = ''
    try {
        $up = @(Get-NetAdapter -Physical -ErrorAction Stop | Where-Object { $_.Status -eq 'Up' })
        $links = $up.Count
        $names = (@($up | Select-Object -First 3 | ForEach-Object { $_.Name }) -join ',')
    } catch { }
    $c.Enabled = 0
    $c.Extra['Links'] = $links
    $c.Extra['Names'] = $names
    $c.Detail = '未启用（分流由独立通道管理）'
    return $c
}

# enable/disable 收尾时优先复用子进程自己吐的状态，省掉三次进程启动
function Get-ChannelOrKv([string]$Kind) {
    $kv = $script:LastKv[$Kind]
    if ($kv -and $kv.Count -gt 0) {
        $x = $null
        if ($Kind -eq 'community') { $x = Convert-CommunityKv $kv }
        elseif ($Kind -eq 'cm') { $x = Convert-CmKv $kv }
        elseif ($Kind -eq 'download') { $x = Convert-DlKv $kv }
        if ($null -ne $x) { return $x }
    }
    if ($Kind -eq 'community') { return (Get-CommunityChannel) }
    if ($Kind -eq 'cm') { return (Get-CmChannel) }
    return (Get-DlChannel)
}
# ==================== 汇总输出 ====================

function Get-AllHostsOn($Community, $Cm, $Dl) {
    return ((Get-CommunityHostsTri $Community.Raw) -eq 1) -and ((Get-CmHostsTri $Cm.Raw) -eq 1) -and ((Get-DlHostsTri $Dl.Raw) -eq 1)
}

function Get-AllChannelsOn($Community, $Cm, $Dl) {
    return (($Community.Enabled -eq 1) -and ($Cm.Enabled -eq 1) -and ($Dl.Enabled -eq 1))
}

# F7：完成判定只看「本次请求的通道」。-NoCm -NoDownload 只请求社区时，
# 社区全绿就应该是 ok，不能因为没请求的两路没开而降级成 partial。
function Get-RequestedKinds {
    $r = New-Object 'System.Collections.Generic.List[string]'
    if (-not $NoCommunity) { $r.Add('community') }
    if (-not $NoCm) { $r.Add('cm') }
    if (-not $NoDownload) { $r.Add('download') }
    return $r
}

function Test-KindReady([string]$Kind, $Community, $Cm, $Dl) {
    if ($Kind -eq 'community') { return (($Community.Enabled -eq 1) -and ((Get-CommunityHostsTri $Community.Raw) -eq 1)) }
    if ($Kind -eq 'cm') { return (($Cm.Enabled -eq 1) -and ((Get-CmHostsTri $Cm.Raw) -eq 1)) }
    if ($Kind -eq 'download') { return (($Dl.Enabled -eq 1) -and ((Get-DlHostsTri $Dl.Raw) -eq 1)) }
    return $false
}

function Emit-Summary($Community, $Cm, $Dl, $Bond, [string]$Action2, [string]$Code, $ExtraErrors, $Tail, [string]$HintExtra) {
    $lines = New-Object 'System.Collections.Generic.List[string]'
    $hostsC = Get-CommunityHostsTri $Community.Raw
    $hostsM = Get-CmHostsTri $Cm.Raw
    $hostsD = Get-DlHostsTri $Dl.Raw
    $req = Get-RequestedKinds
    $reqCount = $req.Count
    $readyCount = 0
    $enabledCount = 0
    $errCount = 0
    foreach ($k in $req) {
        if (Test-KindReady $k $Community $Cm $Dl) { $readyCount++ }
        # F23：区分「没人开过」（空闲）和「开了但没成」（故障）。
        $ch = $null
        if ($k -eq 'community') { $ch = $Community }
        elseif ($k -eq 'cm') { $ch = $Cm }
        elseif ($k -eq 'download') { $ch = $Dl }
        if ($ch) {
            if ($ch.Enabled -eq 1) { $enabledCount++ }
            # F23：只有「这条通道真的有动作」时的 Err 才算故障。
            # 三通道都没开过时 Convert-*Kv 会为「未就绪」合成 Err，那是描述不是故障。
            if ($ch.Err) {
                $active = ($ch.Enabled -eq 1)
                $hk = 0
                if ($k -eq 'community') {
                    $hk = $hostsC
                    if ((Get-KvInt $ch.Raw 'SP_CADDY') -eq 1 -or (Get-KvInt $ch.Raw 'SP_PORT443') -eq 1) { $active = $true }
                } elseif ($k -eq 'cm') {
                    $hk = $hostsM
                    if ((Get-KvInt $ch.Raw 'CM_LISTENERS') -gt 0 -or (Get-KvInt $ch.Raw 'CM_PID') -gt 0) { $active = $true }
                } elseif ($k -eq 'download') {
                    $hk = $hostsD
                    if ((Get-KvInt $ch.Raw 'DL_LISTENERS') -gt 0 -or (Get-KvInt $ch.Raw 'DL_PID') -gt 0 -or (Get-KvInt $ch.Raw 'DL_MAPPED') -gt 0) { $active = $true }
                }
                if ($hk -ne 0) { $active = $true }
                if ($active) { $errCount++ }
            }
        }
    }
    $enabled = if ($reqCount -gt 0 -and $readyCount -eq $reqCount) { 1 } else { 0 }
    $anyEnabled = ($readyCount -gt 0)
    if (-not $Code) {
        # DryRun（F4）：没写 hosts、没起进程是设计行为，不能因此报 error；
        # 但只看 enable/disable/test，status -DryRun 仍按真实状态判定。
        if ($DryRun -and $Action2 -ne 'status') { $Code = 'ok' }
        elseif ($reqCount -eq 0) { $Code = 'ok' }
        elseif ($readyCount -eq $reqCount) { $Code = 'ok' }
        # F23：三通道都没开过、也没有任何错误文本 = 空闲，不是 error。
        elseif ($readyCount -eq 0 -and $enabledCount -eq 0 -and $errCount -eq 0) { $Code = 'ok' }
        # 部分通道就绪 → partial（即便另有通道报错，也靠 STEAM_ERR 说明）。
        elseif ($readyCount -gt 0) { $Code = 'partial' }
        # 一个都没就绪，但有人开过或有错误文本 → 故障。
        else { $Code = 'error' }
    }

    $lines.Add('STEAM_ACTION=' + $Action2)
    $lines.Add('STEAM_CODE=' + $Code)
    $lines.Add('STEAM_ENABLED=' + $enabled)
    $lines.Add('STEAM_REQ=' + $reqCount)
    $lines.Add('STEAM_READY=' + $readyCount)
    $lines.Add('STEAM_REQ_NAMES=' + ($req -join ','))
    $lines.Add('STEAM_PARTIAL=' + $(if ($Code -eq 'partial' -or ($readyCount -gt 0 -and $readyCount -lt $reqCount)) { 1 } else { 0 }))
    $lines.Add('STEAM_ADMIN=' + $(if ($script:IsAdmin) { 1 } else { 0 }))
    $lines.Add('STEAM_ELEVATED=' + $(if ($script:ElevatedUsed) { 1 } else { 0 }))
    $lines.Add('STEAM_DRYRUN=' + $(if ($DryRun) { 1 } else { 0 }))
    $lines.Add('STEAM_HOSTS_PATH=' + $script:HostsPath)
    $lines.Add('STEAM_HOSTS_COMMUNITY=' + $hostsC)
    $lines.Add('STEAM_HOSTS_CM=' + $hostsM)
    $lines.Add('STEAM_HOSTS_DOWNLOAD=' + $hostsD)
    $herrs = @()
    foreach ($e in @($ExtraErrors)) { if ($e) { $herrs += $e } }
    if ($herrs.Count -gt 0) { $lines.Add('STEAM_HOSTS_ERR=' + ($herrs -join '；')) }

    $lines.Add('CH_COMMUNITY_ENABLED=' + $Community.Enabled)
    $lines.Add('CH_COMMUNITY_DETAIL=' + $Community.Detail)
    $lines.Add('CH_COMMUNITY_ERR=' + $Community.Err)

    $lines.Add('CH_CM_ENABLED=' + $Cm.Enabled)
    $lines.Add('CH_CM_PID=' + $Cm.Pid)
    $lines.Add('CH_CM_LISTENERS=' + [int]$Cm.Extra['Listeners'])
    $lines.Add('CH_CM_DC=' + [int]$Cm.Extra['Dc'])
    $lines.Add('CH_CM_DETAIL=' + $Cm.Detail)
    $lines.Add('CH_CM_ERR=' + $Cm.Err)

    $lines.Add('CH_DL_ENABLED=' + $Dl.Enabled)
    $lines.Add('CH_DL_PID=' + $Dl.Pid)
    $lines.Add('CH_DL_LISTENERS=' + [int]$Dl.Extra['Listeners'])
    $lines.Add('CH_DL_MAPPED=' + [int]$Dl.Extra['Mapped'])
    $lines.Add('CH_DL_DETAIL=' + $Dl.Detail)
    $lines.Add('CH_DL_ERR=' + $Dl.Err)

    $lines.Add('CH_BOND_ENABLED=' + $Bond.Enabled)
    $lines.Add('CH_BOND_LINKS=' + [int]$Bond.Extra['Links'])
    $lines.Add('CH_BOND_LINK_NAMES=' + [string]$Bond.Extra['Names'])
    $lines.Add('CH_BOND_DETAIL=' + $Bond.Detail)
    $lines.Add('CH_BOND_ERR=' + $Bond.Err)

    foreach ($line in @($Tail)) { if ($line) { $lines.Add([string]$line) } }

    $errs = @()
    if ($Community.Err) { $errs += ('社区：' + $Community.Err) }
    if ($Cm.Err) { $errs += ('CM：' + $Cm.Err) }
    if ($Dl.Err) { $errs += ('下载：' + $Dl.Err) }
    foreach ($e in @($ExtraErrors)) { if ($e -and ($errs -notcontains $e)) { $errs += $e } }
    if ($errs.Count -gt 0) { $lines.Add('STEAM_ERR=' + ($errs -join '；')) }

    $hint = ''
    if ($Dl.Enabled -eq 1) { $hint = '下载通道生效需彻底退出 Steam 再启动' }
    elseif (($hostsC -eq 2) -or ($hostsM -eq 2) -or ($hostsD -eq 2)) { $hint = 'hosts 存在过期段：重新点一次「一键直连」自动修复' }
    elseif ($Code -eq 'error') { $hint = '看 steam-one.log 与各通道日志（community/cm/download）' }
    if ($HintExtra) { if ($hint) { $hint = $HintExtra + '；' + $hint } else { $hint = $HintExtra } }
    if ($hint) { $lines.Add('STEAM_HINT=' + $hint) }

    $text = ($lines -join "`r`n")
    Write-Output $text
    if ($ResultFile) {
        try {
            [IO.File]::WriteAllText($ResultFile, $text + "`r`n", (New-Object Text.UTF8Encoding($false)))
        } catch { }
    }
    Write-Log ('RESULT code=' + $Code + ' enabled=' + $enabled + ' hosts=' + $hostsC + '/' + $hostsM + '/' + $hostsD)
    $script:ExitCode = $(if ($Action2 -eq 'status' -or $Action2 -eq 'test') { 0 } elseif ($Code -eq 'ok') { 0 } else { 1 })
}

function Get-BondChannel($Dl) {
    $c = New-ChannelInfo
    $links = 0
    $names = ''
    if ($Dl -and $Dl.Raw -and $Dl.Raw.ContainsKey('DL_IFACES')) {
        $links = Get-KvInt $Dl.Raw 'DL_IFACES'
        $names = Get-KvStr $Dl.Raw 'DL_IFACE_NAMES'
    }
    if ($links -eq 0) {
        try {
            $up = @(Get-NetAdapter -Physical -ErrorAction Stop | Where-Object { $_.Status -eq 'Up' })
            $links = $up.Count
            $names = (@($up | Select-Object -First 3 | ForEach-Object { $_.Name }) -join ',')
        } catch { }
    }
    $hits = 0
    if ($Dl -and $Dl.Raw -and $Dl.Raw.ContainsKey('DL_EGRESS_HITS')) {
        foreach ($seg in ((Get-KvStr $Dl.Raw 'DL_EGRESS_HITS') -split '[;,]')) {
            $m = [regex]::Match($seg, '=\s*(\d+)')
            if ($m.Success -and [int64]$m.Groups[1].Value -gt 0) { $hits++ }
        }
    }
    $c.Extra['Links'] = $links
    $c.Extra['Names'] = $names
    if ($Dl -and $Dl.Enabled -eq 1 -and $links -ge 2 -and $hits -ge 2) {
        $c.Enabled = 1
        $c.Detail = ('' + $links + ' 条链路，按连接轮换（累计出口命中 ' + $hits + ' 条）')
    } elseif ($Dl -and $Dl.Enabled -eq 1 -and $links -ge 2) {
        $c.Detail = ('' + $links + ' 条链路已就绪，尚未观测到双出口流量')
    } elseif ($links -lt 2) {
        $c.Detail = ('' + $links + ' 条链路，单连接不能叠加')
    } else {
        $c.Detail = '未启用（下载中继未运行）'
    }
    return $c
}
# ==================== 提权 ====================

# 「本次调用是否为提权子进程」——只有 -AsChild 才是
$script:ElevatedUsed = [bool]$AsChild

function Test-ElevationNeeded {
    if ($script:IsAdmin) { return $false }
    if ($NoElevate -or $DryRun -or $AsChild) { return $false }
    if ($script:HostsPath -ne $script:SystemHosts) { return $false }
    return $true
}

function Invoke-SelfElevated {
    $rf = Join-Path $env:TEMP ('steam-one-' + [guid]::NewGuid().ToString('N') + '.txt')
    $cliArgs = '-NoProfile -ExecutionPolicy Bypass -File "' + $PSCommandPath + '" -Action ' + $Action +
            ' -AsChild -ResultFile "' + $rf + '" -TimeoutSec ' + $TimeoutSec
    if ($NoCommunity) { $cliArgs += ' -NoCommunity' }
    if ($NoCm) { $cliArgs += ' -NoCm' }
    if ($NoDownload) { $cliArgs += ' -NoDownload' }
    if ($HostsFile) { $cliArgs += ' -HostsFile "' + $HostsFile + '"' }
    if ($StateDir) { $cliArgs += ' -StateDir "' + $StateDir + '"' }

    $res = @{ Ok = $false; Code = -1; Out = ''; Err = '' }
    try {
        $sp = Start-Process -FilePath 'powershell.exe' -ArgumentList $cliArgs -Verb RunAs `
            -WindowStyle Hidden -PassThru -ErrorAction Stop
    } catch {
        $ex = $_.Exception
        $native = 0
        try { $native = [int]$ex.InnerException.NativeErrorCode } catch { }
        if (-not $native) { try { $native = [int]$ex.NativeErrorCode } catch { } }
        $res.Code = $native
        $res.Err = Format-Err $_
        return $res
    }
    $ms = [Math]::Max(30000, $TimeoutSec * 1000)
    if (-not $sp.WaitForExit($ms)) {
        $res.Code = 124
        $res.Err = '提权子进程超时（' + $TimeoutSec + 's）'
    } else {
        $res.Code = $sp.ExitCode
        $res.Ok = ($sp.ExitCode -eq 0)
    }
    if (Test-Path -LiteralPath $rf) {
        try { $res.Out = [IO.File]::ReadAllText($rf, [Text.Encoding]::UTF8) } catch { }
        Remove-Item -LiteralPath $rf -Force -ErrorAction SilentlyContinue
    }
    return $res
}

function Get-ElevationMessage($e) {
    if ($e.Code -eq 1223) { return 'UAC 授权被取消（1223）：写入 hosts 需要管理员权限' }
    if ($e.Code -eq 740) { return 'UAC 无法弹出（740）：当前不在交互桌面' }
    if ($e.Err) { return '提权失败：' + $e.Err }
    return '提权子进程没有返回结果（退出码 ' + $e.Code + '）'
}

# ==================== 动作 ====================

# 参数按目标脚本裁剪（F1）：-NoGui 只有 SteamProxy.ps1 声明过。给没声明的脚本
# 传它会以「A parameter cannot be found」整条命令失败，通道 enable/disable 双向全挂
# （t5 实测：下载通道因此 disable 留下 relay + hosts 残留）。新增脚本要单独登记。
$script:NoGuiScripts = @{ 'SteamProxy.ps1' = $true }
function New-ChildArgs([string]$ScriptName) {
    $a = @('-NoElevate')
    if ($HostsFile) { $a += @('-HostsFile', $HostsFile) }
    if ($DryRun) { $a += '-DryRun' }
    if ($script:NoGuiScripts[$ScriptName]) { $a += '-NoGui' }
    if ($StateDirExplicit) { $a += @('-StateDir', $StateDir) }
    if ($LogDirExplicit) { $a += @('-LogDir', $LogDir) }
    return $a
}

function New-DlArgs {
    $a = @()
    if ($StateDirExplicit) { $a += @('-StateDir', $StateDir) }
    if ($LogDirExplicit) { $a += @('-LogDir', $LogDir) }
    return $a
}

function Invoke-OneStatus {
    $c = Get-CommunityChannel
    $m = Get-CmChannel
    $d = Get-DlChannel
    $b = Get-BondChannel $d
    $extra = @()
    $h = Read-HostsText
    if (-not $h.Ok) { $extra += $h.Err }
    Emit-Summary $c $m $d $b 'status' '' $extra @() ''
}

function Invoke-ChannelEnable([string]$Name, [string]$Script, [string[]]$Argv) {
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    Write-Log ('enable ' + $Name + ' begin: ' + $Script)
    $r = Invoke-Child $Script $Argv $false
    Write-Log ('enable ' + $Name + ': code=' + $r.Code + ' ms=' + [int]$sw.Elapsed.TotalMilliseconds)
    if ($r.Err) {
        $t = $r.Err
        if ($t.Length -gt 4000) { $t = $t.Substring(0, 4000) }
        Write-Log ('enable ' + $Name + ' stderr: ' + $t)
    }
    return $r
}

# 子进程失败原因要回填到对应 CH_*_ERR（F1）：只写日志的话 UI 只能看到「状态未知」，
# 看不到「找不到参数 NoGui」这类真实原因。
$script:ChildErr = @{}
function Set-ChildFailure([string]$Kind, $r) {
    if (-not $r) { return }
    if ([int]$r.Code -eq 0) { return }
    $t = ''
    if ($r.Err) { $t = ([string]$r.Err).Trim() }
    if (-not $t) { $t = '退出码 ' + $r.Code }
    if ($t.Length -gt 500) { $t = $t.Substring(0, 500) }
    $script:ChildErr[$Kind] = $t
}
function Add-ChildFailure($info, [string]$Kind) {
    if ($info -and (-not $info.Err) -and $script:ChildErr.ContainsKey($Kind)) {
        $info.Err = '子进程失败：' + $script:ChildErr[$Kind]
    }
}

function Invoke-OneEnable {
    $script:LastKv = @{}
    if (Test-ElevationNeeded) {
        $e = Invoke-SelfElevated
        if ($e.Out) {
            Write-Output $e.Out.TrimEnd()
            $script:ExitCode = $(if ($e.Code -eq 0) { 0 } else { $e.Code }); return
        }
        $msg = Get-ElevationMessage $e
        Write-Output 'STEAM_ACTION=enable'
        Write-Output 'STEAM_CODE=error'
        Write-Output 'STEAM_ENABLED=0'
        Write-Output 'STEAM_PARTIAL=0'
        Write-Output ('STEAM_ADMIN=' + $(if ($script:IsAdmin) { 1 } else { 0 }))
        Write-Output ('STEAM_ERR=' + $msg)
        Write-Output 'STEAM_HINT=在 UAC 弹窗里点「是」；或把本程序设为「以管理员身份运行」'
        Write-Log ('elevation failed: ' + $msg)
        $script:ExitCode = 1
        return
    }
    if ($AsChild -and -not $script:IsAdmin) {
        Write-Output 'STEAM_ACTION=enable'
        Write-Output 'STEAM_CODE=error'
        Write-Output 'STEAM_ENABLED=0'
        Write-Output ('STEAM_ERR=提权未生效：子进程仍不是管理员（' + $script:HostsPath + '）')
        Write-Output 'STEAM_HINT=请在 UAC 弹窗里点「是」，或把程序设为以管理员身份运行'
        $script:ExitCode = 1
        return
    }

    $script:ChildErr = @{}

    if (-not $NoCommunity) {
        $r = Invoke-ChannelEnable 'community' 'SteamProxy.ps1' (@('-Action', 'enable') + (New-ChildArgs 'SteamProxy.ps1'))
        $script:LastKv['community'] = ConvertFrom-Kv $r.Out
        Set-ChildFailure 'community' $r
    }
    if (-not $NoCm) {
        $r = Invoke-ChannelEnable 'cm' 'cm-splitter.ps1' (@('-Action', 'enable') + (New-ChildArgs 'cm-splitter.ps1'))
        $script:LastKv['cm'] = ConvertFrom-Kv $r.Out
        Set-ChildFailure 'cm' $r
    }
    if (-not $NoDownload) {
        # F28：New-ChildArgs 已带 -StateDir/-LogDir，不能再叠 New-DlArgs（重复绑定=
        # ParameterAlreadyBound，整条下载通道退出码 1，hosts 段原样留存）。
        $r = Invoke-ChannelEnable 'download' 'steam-download.ps1' (@('-Action', 'enable') + (New-ChildArgs 'steam-download.ps1'))
        $script:LastKv['download'] = ConvertFrom-Kv $r.Out
        Set-ChildFailure 'download' $r
    }

    $c = Get-ChannelOrKv 'community'
    $m = Get-ChannelOrKv 'cm'
    $d = Get-ChannelOrKv 'download'
    Add-ChildFailure $c 'community'
    Add-ChildFailure $m 'cm'
    Add-ChildFailure $d 'download'
    $b = Get-BondChannel $d
    $note = ''
    if ($DryRun) { $note = 'DryRun：未写 hosts、未起进程、未提权' }
    # K3：enable 也回传三值（spec §4.5：WAS_PRESENT/REMOVED/AFTER 只在 enable/disable 输出）
    $caTail = @()
    $kvCa = $script:LastKv['community']
    if ($kvCa -and $kvCa.ContainsKey('SP_CA_WAS_PRESENT')) {
        $caTail += ('SP_CA_WAS_PRESENT=' + (Get-KvInt $kvCa 'SP_CA_WAS_PRESENT'))
        if ($kvCa.ContainsKey('SP_CA_REMOVED')) { $caTail += ('SP_CA_REMOVED=' + (Get-KvInt $kvCa 'SP_CA_REMOVED')) }
        if ($kvCa.ContainsKey('SP_CA_AFTER')) { $caTail += ('SP_CA_AFTER=' + (Get-KvInt $kvCa 'SP_CA_AFTER')) }
    }
    if ($kvCa -and $kvCa.ContainsKey('SP_ROLLBACK') -and (Get-KvInt $kvCa 'SP_ROLLBACK') -eq 1) {
        $caTail += 'SP_ROLLBACK=1'
    }
    Emit-Summary $c $m $d $b 'enable' '' @() $caTail $note
}

function Invoke-OneDisable {
    $script:LastKv = @{}
    $degraded = ''
    if (Test-ElevationNeeded) {
        $e = Invoke-SelfElevated
        if ($e.Out) {
            Write-Output $e.Out.TrimEnd()
            $script:ExitCode = $(if ($e.Code -eq 0) { 0 } else { $e.Code }); return
        }
        $degraded = Get-ElevationMessage $e
        if ($e.Code -eq 1223) { $degraded = 'UAC 授权被取消（1223），hosts 三段未清除' }
        elseif ($e.Code -eq 740) { $degraded = 'UAC 无法弹出（740），hosts 三段未清除' }
        Write-Log ('elevation failed: ' + $degraded + '；继续尽力停进程')
    }

    $script:ChildErr = @{}

    if (-not $NoDownload) {
        # F28：同上，参数只由 New-ChildArgs 提供一次。
        $r = Invoke-Child 'steam-download.ps1' (@('-Action', 'disable') + (New-ChildArgs 'steam-download.ps1')) $false
        $script:LastKv['download'] = ConvertFrom-Kv $r.Out
        Set-ChildFailure 'download' $r
    }
    if (-not $NoCm) {
        $r = Invoke-Child 'cm-splitter.ps1' (@('-Action', 'disable') + (New-ChildArgs 'cm-splitter.ps1')) $false
        $script:LastKv['cm'] = ConvertFrom-Kv $r.Out
        Set-ChildFailure 'cm' $r
    }
    if (-not $NoCommunity) {
        $r = Invoke-Child 'SteamProxy.ps1' (@('-Action', 'disable') + (New-ChildArgs 'SteamProxy.ps1')) $false
        $script:LastKv['community'] = ConvertFrom-Kv $r.Out
        Set-ChildFailure 'community' $r
    }

    $c = Get-ChannelOrKv 'community'
    $m = Get-ChannelOrKv 'cm'
    $d = Get-ChannelOrKv 'download'
    Add-ChildFailure $c 'community'
    Add-ChildFailure $m 'cm'
    Add-ChildFailure $d 'download'
    $b = Get-BondChannel $d
    # F29：三个子进程都退出后以 hosts 现场结算（忽略各自 KV 里的 SP_HOSTS/CM_HOSTS/DL_HOSTS）；
    # 再等 200ms 收尾，给并发的清理/杀毒软件释放句柄留一点余量。
    $script:ForceLiveHosts = $true
    if (-not $DryRun) { Start-Sleep -Milliseconds 200 }
    $hostsC = Get-CommunityHostsTri $c.Raw
    $hostsM = Get-CmHostsTri $m.Raw
    $hostsD = Get-DlHostsTri $d.Raw
    $left = @()
    if ($hostsC -ne 0) { $left += ('STEAM_HOSTS_COMMUNITY=' + $hostsC) }
    if ($hostsM -ne 0) { $left += ('STEAM_HOSTS_CM=' + $hostsM) }
    if ($hostsD -ne 0) { $left += ('STEAM_HOSTS_DOWNLOAD=' + $hostsD) }
    $extra = @()
    $code = 'ok'
    if ($degraded) {
        $code = 'partial'
        $extra += $degraded
    }
    if ($left.Count -gt 0) {
        $code = 'partial'
        $extra += ('hosts 未清干净：' + ($left -join '，'))
    }
    # spec v1.1.2：上游 SP_ERR（如根证书未撤销）非空 ⇒ STEAM_CODE 必须降为 partial。
    if ($c.Err) {
        $code = 'partial'
        $extra += ('社区：' + $c.Err)
    }
    $spCode = Get-KvStr $script:LastKv['community'] 'SP_CODE'
    if ($spCode -and $spCode -ne 'ok') {
        $code = 'partial'
        $extra += ('社区：SP_CODE=' + $spCode)
    }
    # F2：CA 是否随 disable 一起回滚必须可观测（SteamProxy 在 disable 里删证书并回传）
    $tail = @()
    $kvC = $script:LastKv['community']
    if ($kvC -and $kvC.ContainsKey('SP_CA_REMOVED')) {
        $tail += ('SP_CA_REMOVED=' + (Get-KvInt $kvC 'SP_CA_REMOVED'))
        if ($kvC.ContainsKey('SP_CA_WAS_PRESENT')) { $tail += ('SP_CA_WAS_PRESENT=' + (Get-KvInt $kvC 'SP_CA_WAS_PRESENT')) }
        if ($kvC.ContainsKey('SP_CA_AFTER')) { $tail += ('SP_CA_AFTER=' + (Get-KvInt $kvC 'SP_CA_AFTER')) }
    }
    $hint = ''
    if ($c.Err) { $hint = '根证书或 hosts 未清干净：看 CH_COMMUNITY_ERR / CH_COMMUNITY_DETAIL' }
    Emit-Summary $c $m $d $b 'disable' $code $extra $tail $hint
    $script:ForceLiveHosts = $false
}

function Invoke-OneTest {
    $c = Get-CommunityChannel
    $m = Get-CmChannel
    $d = Get-DlChannel

    # test 不得改状态：未启用的通道不探活，只标注跳过
    if ($c.Enabled -eq 0) { $c.Detail = '未启用，已跳过' }
    if ($m.Enabled -eq 0) { $m.Detail = '未启用，已跳过' }
    if ($d.Enabled -eq 0) { $d.Detail = '未启用，已跳过' }

    $cOk = 0; $http = 0; $ms = 0
    if ($c.Enabled -eq 1) {
        $argv = @('-Action', 'test', '-NoElevate')
        if ($HostsFile) { $argv += @('-HostsFile', $HostsFile) }
        $kv = ConvertFrom-Kv (Invoke-Child 'SteamProxy.ps1' $argv $false).Out
        $cOk = Get-KvInt $kv 'SP_TEST_OK'
        $http = Get-KvInt $kv 'SP_TEST_HTTP'
        $ms = Get-KvInt $kv 'SP_TEST_TLS_MS'
        if ((Get-KvStr $kv 'SP_TEST_SNI') -eq 'blocked') { $c.Err = 'SNI 仍被阻断' }
    }

    $cmOk = 0; $cmHit = 0; $cmTotal = 0
    if ($m.Enabled -eq 1) {
        $kv = ConvertFrom-Kv (Invoke-Child 'cm-splitter.ps1' @('-Action', 'test', '-NoElevate') $false).Out
        $cmHit = Get-KvInt $kv 'CM_TEST_OK'
        $cmTotal = Get-KvInt $kv 'CM_TEST_TOTAL'
        if ($cmHit -gt 0) { $cmOk = 1 }
    }

    $dlOk = 0; $direct = 0.0; $relay = 0.0
    if ($d.Enabled -eq 1) {
        $argv = @('-Action', 'test', '-NoElevate')
        if ($HostsFile) { $argv += @('-HostsFile', $HostsFile) }
        $argv += New-DlArgs
        $kv = ConvertFrom-Kv (Invoke-Child 'steam-download.ps1' $argv $false).Out
        $dlOk = Get-KvInt $kv 'DL_TEST_OK'
        $dSum = 0.0; $dCnt = 0; $rSum = 0.0; $rCnt = 0
        foreach ($k in $kv.Keys) {
            if ($k -match '^DL_TEST_.+_DIRECT_MBPS$') { $dSum += (Get-KvNum $kv $k); $dCnt++ }
            elseif ($k -match '^DL_TEST_.+_RELAY_MBPS$') { $rSum += (Get-KvNum $kv $k); $rCnt++ }
        }
        if ($dCnt -gt 0) { $direct = $dSum / $dCnt }
        if ($rCnt -gt 0) { $relay = $rSum / $rCnt }
    }

    $okCount = [int]([int]$cOk + [int]$cmOk + [int]$dlOk)
    $tail = @(
        ('TEST_COMMUNITY_OK=' + $cOk),
        ('TEST_COMMUNITY_HTTP=' + $http),
        ('TEST_COMMUNITY_MS=' + $ms),
        ('TEST_CM_OK=' + $cmOk),
        ('TEST_CM_HIT=' + $cmHit),
        ('TEST_CM_TOTAL=' + $cmTotal),
        ('TEST_DL_OK=' + $dlOk),
        ('TEST_DL_DIRECT_MBPS=' + (Format-Num $direct '0.00')),
        ('TEST_DL_RELAY_MBPS=' + (Format-Num $relay '0.00')),
        ('TEST_OK=' + $okCount),
        ('TEST_TOTAL=3')
    )
    $b = Get-BondChannel $d
    Emit-Summary $c $m $d $b 'test' 'ok' @() $tail ''
    Write-Log ('RESULT test ok=' + $okCount + '/3')
}
# ==================== 入口 ====================

$script:ExitCode = 0
$script:ExitCode = 0
Write-Log ('ACTION ' + $Action + ' dryrun=' + [int][bool]$DryRun + ' admin=' + [int]$script:IsAdmin + ' hosts=' + $script:HostsPath)

switch ($Action) {
    'status' { Invoke-OneStatus }
    'enable' { Invoke-OneEnable }
    'disable' { Invoke-OneDisable }
    'test' { Invoke-OneTest }
    default { Invoke-OneStatus }
}

Write-Log ('DONE code=' + $script:ExitCode)
exit ([int]$script:ExitCode)

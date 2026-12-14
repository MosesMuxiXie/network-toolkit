<#
.SYNOPSIS
  Steam 下载通道：CDN 发现/选优 + hosts 回环映射 + 端到端 TCP 透传中继（不终结 TLS）。

.DESCRIPTION
  契约见 docs/spec-steam-unified.md §4.3 / §4.4 / §5 / §6.1-6.2 / §7 / §8。

  关键不变量：
    I-1  中继不终结 TLS、不装证书、不读 SNI、不改载荷。
    I-2  中继只绑 127.0.0.10+（不绑 0.0.0.0 / 127.0.0.1）。
    I-6  IPv4-only，不添加 ::1 映射。
    I-7  中继未监听 / 无可用 CDN 时绝不写 hosts 块。
    I-9  中继与选优都不用系统 DNS 解析已映射主机名（只信状态文件 + DoH）。

  输出：纯文本 KEY=VALUE，字段与顺序见 spec §4.3；status/test 恒退出码 0。

.PARAMETER Action
  status | enable | disable | test | select | restore-config | run

.EXAMPLE
  # 离线自闭环（不碰真实 hosts、不需要管理员、不需要真实 CDN）
  # 先起一个本地 echo: 127.0.0.1:18443，然后
  pwsh -File steam-download.ps1 -Action enable -HostsFile $tmp -MapFile $map -NoElevate -StateDir $sd -ListenPort 8443
  pwsh -File steam-download.ps1 -Action disable -HostsFile $tmp -NoElevate -StateDir $sd

.EXAMPLE
  pwsh -File steam-download.ps1 -Action select
  pwsh -File steam-download.ps1 -Action enable -Unthrottle
  pwsh -File steam-download.ps1 -Action restore-config
#>
[CmdletBinding()]
param(
    [ValidateSet('status','enable','disable','test','select','restore-config','run')][string]$Action = 'status',

    # --- 通用（C7）---
    [string]$HostsFile = '',
    [string]$StateDir  = '',
    # S13：日志目录可单独覆盖；默认跟随 StateDir（最终落在 %LOCALAPPDATA%\SteamUnified）
    [string]$LogDir     = '',
    [switch]$DryRun,
    [switch]$NoElevate,
    [switch]$NoHosts,

    # --- 发现 / 选优 ---
    [string]$Hosts      = '',
    [string]$ContentLog = '',
    [string]$MapFile    = '',
    [switch]$NoProbe,
    [string]$ProbeUrl   = '',
    [int]$ProbeBytes    = 4194304,
    [int]$ProbeRounds   = 4,
    [int]$MaxHosts      = 8,
    [int]$BaseIndex     = 10,
    [int]$ListenPort    = 443,
    [int]$MaxConns      = 256,
    [int]$IdleSec       = 60,

    # --- Steam 侧 ---
    [switch]$Unthrottle,

    # --- 内部：中继子进程的目标计划（F9：让中继先起、state 后写）---
    [string]$PlanFile = '',

    # --- 提权子进程 ---
    [switch]$AsChild,
    [string]$ResultFile = '',

    # F1：统一入口会带 -NoGui 调本脚本；声明为兼容开关（本脚本无界面，
    # 绑定只为不让参数绑定失败），不改变任何行为。
    [switch]$NoGui,

    # --- 自测（F13：MapFile 形态解析；不写 hosts、不起中继、不进 GUI）---
    [switch]$SelfTest
)

$ErrorActionPreference = 'Continue'
# 输出被管道抓走时（SteamOne / 桌面端 / 自测），统一按 UTF-8 写，避免中文乱码。
if ([Console]::IsOutputRedirected) {
    try { [Console]::OutputEncoding = New-Object Text.UTF8Encoding($false) } catch { }
}
try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 -bor [Net.SecurityProtocolType]::Tls11 } catch { }

# ==================== 常量与参数归一化 ====================

$Root = $PSScriptRoot
if (-not $Root) { $Root = Split-Path -Parent $MyInvocation.MyCommand.Path }
$BeginMark   = '# === SteamDownload BEGIN ==='
$EndMark     = '# === SteamDownload END ==='
$RelayCs     = Join-Path $Root 'SteamDownloadRelay.cs'
$SystemHosts = Join-Path $env:SystemRoot 'System32\drivers\etc\hosts'
if (-not $HostsFile) { $HostsFile = $SystemHosts }
try { $HostsFile = [IO.Path]::GetFullPath($HostsFile) } catch { }
# S13：运行期产物（日志/备份/state/counters/pid）默认落 %LOCALAPPDATA%\SteamUnified，
# 取不到回退 %TEMP%\SteamUnified；绝不写进随包资源目录（bundle.resources 会把它们打进安装包）。
$DefaultRuntimeDir = if ($env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA 'SteamUnified' } else { Join-Path ([IO.Path]::GetTempPath()) 'SteamUnified' }
$StateDirExplicit = [bool]$StateDir
$LogDirExplicit   = [bool]$LogDir
if (-not $StateDir) { $StateDir = $DefaultRuntimeDir }
try { $StateDir = [IO.Path]::GetFullPath($StateDir) } catch { }
if (-not $LogDir) { $LogDir = $StateDir }
try { $LogDir = [IO.Path]::GetFullPath($LogDir) } catch { }
$StatePath   = Join-Path $StateDir 'steam-download.state.json'
$CounterPath = Join-Path $StateDir 'steam-download.counters.json'
$PidPath     = Join-Path $StateDir 'steam-download.pid'
$LogPath     = Join-Path $LogDir 'steam-download.log'
# F9：中继的目标计划先落到临时文件（不在 StateDir 下），这样 StateDir 不可写时
# 中继仍能先起、随后由 state 写盘失败触发回滚（qa 的后置失败口径）。
$script:PlanPath = ''
$script:RelayPid = 0
$script:HostsUtilPath = Join-Path $Root 'hosts-util.ps1'
# F14：hosts-util 是三通道共用的 H5 兄弟段断言来源，缺了它就没有「兄弟段没被动过」的
# 保证。绝不能像以前那样 catch 掉静默继续写 hosts —— 加载结果记在这里，由
# enable/disable 在写盘前 Assert-HostsUtil 抛出，再由顶层 catch 走 Invoke-DlRollback。
$script:HostsUtilOk = $false
$script:HostsUtilErr = ''
try {
    if (-not (Test-Path -LiteralPath $script:HostsUtilPath)) {
        throw ('hosts-util.ps1 不存在：' + $script:HostsUtilPath)
    }
    . $script:HostsUtilPath
    $fnSib = Get-Command -Name 'Test-HostsSiblingUnchanged' -CommandType Function -ErrorAction SilentlyContinue
    if (-not $fnSib) { throw 'hosts-util.ps1 未定义函数 Test-HostsSiblingUnchanged' }
    $script:HostsUtilOk = $true
} catch {
    $script:HostsUtilErr = '加载 hosts-util.ps1 失败：' + $_.Exception.Message
}

# 真实 content_log.txt 里出现最多的 Steam 下载主机（* .steamcontent.com）。
# 旧的 st.dl.eccdnx.com / dl.steam.clngaa.com 不在这份日志里，放回退位等于映射没做。
$FallbackHosts = @(
    'cache1-hkg1.steamcontent.com',
    'cache2-hkg1.steamcontent.com',
    'cache4-hkg1.steamcontent.com',
    'cache1-sgp1.steamcontent.com',
    'cache1-tyo3.steamcontent.com',
    'cache11-tyo3.steamcontent.com',
    'cache10-hkg1.steamcontent.com',
    'cache1-tpe-twds.steamcontent.com'
)
$KnownCdnDomains = @('st.dl.eccdnx.com', 'dl.steam.clngaa.com', 'steamcdn-a.akamaihd.net')

if ($MaxHosts -lt 1)  { $MaxHosts = 1 }
if ($MaxHosts -gt 16) { $MaxHosts = 16 }
if ($BaseIndex -lt 10)  { $BaseIndex = 10 }
if ($BaseIndex -gt 240) { $BaseIndex = 240 }
if ($ProbeBytes -lt 65536)     { $ProbeBytes = 65536 }
if ($ProbeBytes -gt 16777216)  { $ProbeBytes = 16777216 }
if ($ProbeRounds -lt 1) { $ProbeRounds = 1 }
if ($ProbeRounds -gt 8) { $ProbeRounds = 8 }
if ($MaxConns -lt 1)    { $MaxConns = 1 }
if ($MaxConns -gt 1024) { $MaxConns = 1024 }
if ($IdleSec -lt 1)   { $IdleSec = 1 }
if ($IdleSec -gt 600) { $IdleSec = 600 }
if ($ListenPort -lt 1 -or $ListenPort -gt 65535) { $ListenPort = 443 }

$IsWindowsHost = ($env:OS -eq 'Windows_NT')
$script:SdCompileError = ''
$script:ExitCode = 0
$script:OutLines = New-Object 'System.Collections.Generic.List[string]'

# ==================== 基础工具 ====================

function Format-Val([string]$v) {
    if ($null -eq $v) { return '' }
    $v = $v -replace "`r", ' '
    $v = $v -replace "`n", ' '
    $v = $v -replace '\s+', ' '
    $v = $v.Trim()
    if ($v.Length -gt 240) { $v = $v.Substring(0, 240) + '…' }
    return $v
}

function Format-Err($e) {
    if ($null -eq $e) { return '未知错误' }
    $msg = ''
    try { $msg = $e.Exception.Message } catch { }
    if (-not $msg) { try { $msg = [string]$e } catch { $msg = '未知错误' } }
    $msg = ([string]$msg) -replace "`r", ' '
    $msg = $msg -replace "`n", ' '
    $msg = $msg.Trim()
    if ($msg.Length -gt 240) { $msg = $msg.Substring(0, 240) + '…' }
    if (-not $msg) { $msg = '未知错误' }
    return $msg
}

function Format-Num([double]$d, [string]$fmt) {
    return $d.ToString($fmt, [Globalization.CultureInfo]::InvariantCulture)
}

function Test-Admin {
    try {
        $id = [Security.Principal.WindowsIdentity]::GetCurrent()
        $pr = New-Object Security.Principal.WindowsPrincipal($id)
        return [bool]$pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch { return $false }
}

$IsAdmin = Test-Admin

function Write-SdLog([string]$msg) {
    if ($DryRun) { return }
    try {
        if (-not (Test-Path -LiteralPath $LogDir)) { New-Item -ItemType Directory -Path $LogDir -Force | Out-Null }
        $line = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss.fff') + ' [ps] ' + $msg + "`r`n"
        [IO.File]::AppendAllText($LogPath, $line, (New-Object Text.UTF8Encoding($false)))
    } catch { }
}

function Get-Sha256([string]$path) {
    $sha = $null; $fs = $null
    try {
        $sha = [Security.Cryptography.SHA256]::Create()
        $fs = [IO.File]::OpenRead($path)
        $hash = $sha.ComputeHash($fs)
        return (($hash | ForEach-Object { $_.ToString('x2') }) -join '')
    } catch { return '' }
    finally {
        if ($fs) { try { $fs.Dispose() } catch { } }
        if ($sha) { try { $sha.Dispose() } catch { } }
    }
}

# F12：原子写盘。先写同目录临时文件（带/不带 BOM 明确指定），再 rename 覆盖。
# 直接 WriteAllText 会在窗口期留下半截文件；PS 5.1 若读到无 BOM 的 .ps1 会按 GBK 解析。
function Save-TextAtomic {
    param([string]$Path, [string]$Text, [bool]$WithBom = $false)
    $dir = [IO.Path]::GetDirectoryName($Path)
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $tmp = $Path + '.tmp-' + [guid]::NewGuid().ToString('N').Substring(0, 8)
    try {
        $enc = New-Object Text.UTF8Encoding($WithBom)
        [IO.File]::WriteAllText($tmp, $Text, $enc)
        Move-Item -LiteralPath $tmp -Destination $Path -Force
        return $true
    } catch {
        try { if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue } } catch { }
        return $false
    }
}

function Get-AnsiEncoding {
    try {
        $acp = [int][Globalization.CultureInfo]::CurrentCulture.TextInfo.ANSICodePage
        if ($acp -gt 0) { return [Text.Encoding]::GetEncoding($acp) }
    } catch { }
    return [Text.Encoding]::Default
}

# 编码保持：有 BOM 按 BOM，否则系统 ANSI（禁止 Encoding::Default 在 pwsh7 下写坏 ANSI hosts）
function Read-TextFileInfo([string]$path) {
    $info = @{ Text = ''; Enc = (Get-AnsiEncoding); Bom = $false; Ok = $true; Err = '' }
    try {
        if (-not (Test-Path -LiteralPath $path)) {
            $info.Ok = $false; $info.Err = '文件不存在'; return $info
        }
        $bytes = [IO.File]::ReadAllBytes($path)
        if ($bytes.Length -ge 3 -and $bytes[0] -eq 239 -and $bytes[1] -eq 187 -and $bytes[2] -eq 191) {
            $info.Enc = New-Object Text.UTF8Encoding($true)
            $info.Bom = $true
            $info.Text = $info.Enc.GetString($bytes, 3, $bytes.Length - 3)
        } elseif ($bytes.Length -ge 2 -and $bytes[0] -eq 255 -and $bytes[1] -eq 254) {
            $info.Enc = [Text.Encoding]::Unicode
            $info.Bom = $true
            $info.Text = $info.Enc.GetString($bytes, 2, $bytes.Length - 2)
        } elseif ($bytes.Length -ge 2 -and $bytes[0] -eq 254 -and $bytes[1] -eq 255) {
            $info.Enc = [Text.Encoding]::BigEndianUnicode
            $info.Bom = $true
            $info.Text = $info.Enc.GetString($bytes, 2, $bytes.Length - 2)
        } else {
            $info.Text = $info.Enc.GetString($bytes)
        }
    } catch {
        $info.Ok = $false
        $info.Err = Format-Err $_
    }
    return $info
}

function Get-NewlineFor([string]$text) {
    if ($text -and $text.Contains("`r`n")) { return "`r`n" }
    if ($text -and $text.Contains("`n")) { return "`n" }
    return "`r`n"
}

# ==================== 输出 ====================

function Add-Kv([string]$k, $v) {
    $script:OutLines.Add($k + '=' + (Format-Val ([string]$v)))
}

function New-SdContext([string]$act) {
    return @{
        Action = $act
        Code = 'ok'
        Enabled = 0
        Pid = 0
        Listeners = 0
        Ports = ''
        HostsState = 0
        HostsPath = $HostsFile
        HostsErr = ''
        Mapped = 0
        Targets = 0
        ProbeMode = 'handshake'
        Ifaces = 0
        IfaceNames = ''
        Conns = 0
        BytesIn = 0
        BytesOut = 0
        Egress = ''
        State = $StatePath
        Log = $LogPath
        Config = 'untouched'
        ConfigPath = ''
        DryRun = 0
        Ipv6 = 0
        StateOk = 0
        Rollback = 0
        Err = ''
        Hint = ''
        HostSource = ''
        Proxy = ''
        ProxyHosts = ''
        HostFields = @()
        TestFields = @()
    }
}

function Write-SdContext($ctx) {
    Add-Kv 'DL_ACTION'            $ctx.Action
    Add-Kv 'DL_CODE'              $ctx.Code
    Add-Kv 'DL_ENABLED'           $ctx.Enabled
    Add-Kv 'DL_PID'               $ctx.Pid
    Add-Kv 'DL_LISTENERS'         $ctx.Listeners
    Add-Kv 'DL_PORTS'             $ctx.Ports
    Add-Kv 'DL_HOSTS'             $ctx.HostsState
    Add-Kv 'DL_HOSTS_PATH'        $ctx.HostsPath
    if ($ctx.HostsErr) { Add-Kv 'DL_HOSTS_ERR' $ctx.HostsErr }
    Add-Kv 'DL_MAPPED'            $ctx.Mapped
    Add-Kv 'DL_TARGETS'           $ctx.Targets
    if ($ctx.HostSource) { Add-Kv 'DL_HOST_SOURCE' $ctx.HostSource }
    Add-Kv 'DL_PROXY'             ([string]$ctx.Proxy)
    Add-Kv 'DL_PROXY_HOSTS'       ([string]$ctx.ProxyHosts)
    Add-Kv 'DL_PROBE_MODE'        $ctx.ProbeMode
    Add-Kv 'DL_IFACES'            $ctx.Ifaces
    Add-Kv 'DL_IFACE_NAMES'       $ctx.IfaceNames
    Add-Kv 'DL_CONNS'             $ctx.Conns
    Add-Kv 'DL_BYTES_IN'          $ctx.BytesIn
    Add-Kv 'DL_BYTES_OUT'         $ctx.BytesOut
    Add-Kv 'DL_EGRESS_HITS'       $ctx.Egress
    Add-Kv 'DL_STATE'             $ctx.State
    Add-Kv 'DL_LOG'               $ctx.Log
    Add-Kv 'DL_CONFIG'            $ctx.Config
    if ($ctx.ConfigPath) { Add-Kv 'DL_CONFIG_PATH' $ctx.ConfigPath }
    Add-Kv 'DL_DRYRUN'            $ctx.DryRun
    Add-Kv 'DL_STATE_OK'          $ctx.StateOk
    if ([int]$ctx.Rollback -gt 0) { Add-Kv 'DL_ROLLBACK' ([int]$ctx.Rollback) }
    if ([int]$ctx.Ipv6 -gt 0) { Add-Kv 'DL_IPV6_SKIPPED' $ctx.Ipv6 }
    if ($ctx.Err)  { Add-Kv 'DL_ERR'  $ctx.Err }
    if ($ctx.Hint) { Add-Kv 'DL_HINT' $ctx.Hint }
    foreach ($line in @($ctx.HostFields)) { if ($line) { Add-Kv ($line[0]) ($line[1]) } }
    foreach ($line in @($ctx.TestFields)) { if ($line) { Add-Kv ($line[0]) ($line[1]) } }
}

# ==================== Steam 路径 / config.vdf ====================

function Get-SteamPath {
    $p = ''
    try { $p = [string](Get-ItemProperty -LiteralPath 'HKCU:\Software\Valve\Steam' -Name 'SteamPath' -ErrorAction Stop).SteamPath } catch { }
    if (-not $p) {
        try { $p = [string](Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\WOW6432Node\Valve\Steam' -Name 'InstallPath' -ErrorAction Stop).InstallPath } catch { }
    }
    if (-not $p) {
        $pf86 = ''
        try { $pf86 = [Environment]::GetEnvironmentVariable('ProgramFiles(x86)') } catch { }
        if (-not $pf86) { $pf86 = [string]$env:ProgramFiles }
        if ($pf86) { $p = Join-Path $pf86 'Steam' }
    }
    if (-not $p) { return '' }
    return ([string]$p).Replace('/', '\')
}

# ==================== hosts 块（只动自己那一段） ====================

function Get-DownloadBlock([string]$text) {
    $res = @{ Present = $false; Broken = $false; Lines = @(); Mapped = 0 }
    $i = $text.IndexOf($BeginMark, [StringComparison]::Ordinal)
    if ($i -lt 0) { return $res }
    $res.Present = $true
    $j = $text.IndexOf($EndMark, $i, [StringComparison]::Ordinal)
    if ($j -lt 0) {
        $res.Broken = $true
        $inner = $text.Substring($i + $BeginMark.Length)
    } else {
        $inner = $text.Substring($i + $BeginMark.Length, $j - $i - $BeginMark.Length)
    }
    $res.Lines = @(($inner -split "`r?`n") | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' })
    $res.Mapped = @($res.Lines | Where-Object { $_ -match '^127\.0\.0\.[0-9]+\s+\S+$' }).Count
    return $res
}

function Get-SegmentText([string]$text, [string]$begin, [string]$end) {
    $i = $text.IndexOf($begin, [StringComparison]::Ordinal)
    if ($i -lt 0) { return '' }
    $j = $text.IndexOf($end, $i, [StringComparison]::Ordinal)
    if ($j -lt 0) { return $text.Substring($i) }
    return $text.Substring($i, $j + $end.Length - $i)
}

# 删除自己的块（含残缺块）。块外字节必须原样保留（H11/F-回归：enable→disable
# 前后整文件 Base64 恒等），所以这里绝不能做 TrimEnd 之类的归一化。
# F30：只有本通道「确实补过分隔换行」（state 里 hostsSepAdded=1）才回收那一个换行；
# 否则只删段自身行 + 段自己的行终止符，段前字节（含末行 CRLF）一律不动。
# 规则与 hosts-util 的 Remove-HostsBlockText 是同一实现。
function Get-TextWithoutDownloadBlock([string]$text, [string]$nl, [bool]$ReclaimSeparator = $true, [bool]$ReclaimAtEofOnly = $true) {
    if ($null -eq $text) { return '' }
    if ($script:HostsUtilOk) {
        $cmd = Get-Command Remove-HostsBlockText -ErrorAction SilentlyContinue
        if ($cmd) {
            return (Remove-HostsBlockText -Text $text -Begin $BeginMark -End $EndMark -ReclaimSeparator $ReclaimSeparator -ReclaimAtEofOnly $ReclaimAtEofOnly)
        }
    }
    $t = $text
    while ($true) {
        $i = $t.IndexOf($BeginMark, [StringComparison]::Ordinal)
        if ($i -lt 0) { break }
        $j = $t.IndexOf($EndMark, $i, [StringComparison]::Ordinal)
        if ($j -ge 0) { $e = $j + $EndMark.Length } else { $e = $t.Length }
        if ($e -lt $t.Length -and $t.Substring($e).StartsWith($nl)) { $e += $nl.Length }
        elseif ($e -lt $t.Length -and $t[$e] -eq "`n") { $e += 1 }
        $s = $i
        if ($ReclaimSeparator -and ((-not $ReclaimAtEofOnly) -or $e -ge $t.Length)) {
            if ($s -ge $nl.Length -and $t.Substring($s - $nl.Length, $nl.Length) -eq $nl) { $s -= $nl.Length }
            elseif ($s -ge 1 -and $t[$s - 1] -eq "`n") { $s -= 1 }
        }
        $t = $t.Remove($s, $e - $s)
    }
    return $t
}
function Get-TextWithDownloadBlock([string]$text, [string]$nl, [string[]]$lines) {
    $base = Get-TextWithoutDownloadBlock $text $nl
    $block = ((@($BeginMark) + @($lines) + @($EndMark)) -join $nl) + $nl
    if ($base.Length -eq 0) { return $block }
    return ($base + $nl + $block)
}

# 期望块：state targets 中 state=ok 且有 map 的条目
function Get-BlockLinesFromTargets($targets) {
    $lines = @()
    foreach ($t in @($targets)) {
        if ($null -eq $t) { continue }
        if (-not $t.Map) { continue }
        if ([string]$t.State -ne 'ok') { continue }
        # 纵深防御：即使 state 被旧版本或外部写脏，也绝不把换行/非法主机名带进 hosts。
        $mapIp = [string]$t.Map
        $hostName = [string]$t.Host
        if ($mapIp -notmatch '\A127\.0\.0\.(?:1[0-9]|2[0-5])\z') { continue }
        if (-not (Test-MapSafeHostname $hostName)) { continue }
        $lines += ($mapIp + ' ' + $hostName)
    }
    return $lines
}

# $Expected = $null 表示「没有可比对的期望表」（块存在即视为过期）
function Get-HostsStateFor {
    param([string]$Text, $Expected)
    $blk = Get-DownloadBlock $Text
    if (-not $blk.Present) { return @{ State = 0; Mapped = 0 } }
    if ($blk.Broken) { return @{ State = 2; Mapped = $blk.Mapped } }
    if ($null -eq $Expected) { return @{ State = 2; Mapped = $blk.Mapped } }
    $exp = @()
    foreach ($x in @($Expected)) { if ($null -ne $x -and ([string]$x).Trim() -ne '') { $exp += ([string]$x).Trim() } }
    if ($exp.Count -eq 0) { return @{ State = 2; Mapped = $blk.Mapped } }
    $state = 2
    if (($blk.Lines -join "`n") -ceq ($exp -join "`n")) { $state = 1 }
    return @{ State = $state; Mapped = $blk.Mapped }
}

function Save-FileBackup([string]$path, [string]$prefix) {
    if ($DryRun) { return '' }
    try {
        if (-not (Test-Path -LiteralPath $StateDir)) { New-Item -ItemType Directory -Path $StateDir -Force | Out-Null }
        $bak = Join-Path $StateDir ($prefix + (Get-Date -Format 'yyyyMMdd-HHmmss'))
        Copy-Item -LiteralPath $path -Destination $bak -Force -ErrorAction Stop
        Get-ChildItem -LiteralPath $StateDir -Filter ($prefix + '*') -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending | Select-Object -Skip 5 |
            Remove-Item -Force -ErrorAction SilentlyContinue
        return $bak
    } catch { return '' }
}

# 写 / 删自己的 hosts 块。返回 @{ Ok; Err; Skipped; State }
function Set-DownloadHostsBlock {
    param([string[]]$Lines, [switch]$Off, [switch]$ReclaimSeparator)
    $res = @{ Ok = $false; Err = ''; Skipped = $false; State = 0; VerifyErr = '' }
    if (-not $IsWindowsHost) { $res.Err = '仅支持 Windows'; return $res }
    if (-not (Test-Path -LiteralPath $HostsFile)) { $res.Err = 'hosts 文件不存在：' + $HostsFile; return $res }

    $expLines = @()
    if (-not $Off) { $expLines = @($Lines | Where-Object { $_ }) }

    $info = Read-TextFileInfo $HostsFile
    if (-not $info.Ok) { $res.Err = '读取 hosts 失败：' + $info.Err; return $res }
    $text = $info.Text
    $nl = Get-NewlineFor $text

    if ($Off) {
        $oldState = Get-HostsStateFor -Text $text -Expected @()
        if ($oldState.State -eq 0) { $res.Ok = $true; $res.Skipped = $true; $res.State = 0; return $res }
    } else {
        if ($expLines.Count -eq 0) { $res.Err = '没有可写的映射行'; return $res }
        $oldState = Get-HostsStateFor -Text $text -Expected $expLines
        if ($oldState.State -eq 1) { $res.Ok = $true; $res.Skipped = $true; $res.State = 1; return $res }
    }

    $newText = ''
    if ($Off) {
        $exactErr = ''
        if (Get-Command Remove-HostsBlockExact -ErrorAction SilentlyContinue) {
            $ex = Remove-HostsBlockExact -Text $text -Begin $BeginMark -End $EndMark -Kind 'download' -StateDir $StateDir -ReclaimSeparator:$ReclaimSeparator.IsPresent
            $newText = [string]$ex.Text
            $exactErr = [string]$ex.Err
        } else {
            $newText = Get-TextWithoutDownloadBlock $text $nl -ReclaimSeparator:$ReclaimSeparator.IsPresent
        }
        $res.VerifyErr = $exactErr
    }
    else { $newText = Get-TextWithDownloadBlock $text $nl $expLines }

    if (-not $DryRun) { [void](Save-FileBackup $HostsFile 'hosts.bak.') }

    $wasReadOnly = $false
    $item = $null
    try {
        $item = Get-Item -LiteralPath $HostsFile -Force -ErrorAction Stop
        if ($item.Attributes -band [IO.FileAttributes]::ReadOnly) {
            $wasReadOnly = $true
            $item.Attributes = $item.Attributes -band (-bnot [IO.FileAttributes]::ReadOnly)
        }
    } catch { }

    $writeErr = ''
    $tries = 8
    if (-not $IsAdmin) { $tries = 1 }
    for ($i = 0; $i -lt $tries; $i++) {
        try {
            [IO.File]::WriteAllText($HostsFile, $newText, $info.Enc)
            $writeErr = ''
            break
        } catch {
            $writeErr = Format-Err $_
            Start-Sleep -Milliseconds 500
        }
    }

    if ($wasReadOnly) {
        try {
            $item = Get-Item -LiteralPath $HostsFile -Force -ErrorAction Stop
            $item.Attributes = $item.Attributes -bor [IO.FileAttributes]::ReadOnly
        } catch { }
    }

    if ($writeErr) { $res.Err = '写入 hosts 失败：' + $writeErr; return $res }

    # H5 回读校验：自己的块逐行一致 + 块外字节不变 + 另两段字节不变
    $check = Read-TextFileInfo $HostsFile
    if (-not $check.Ok) { $res.Err = '写入后回读失败：' + $check.Err; return $res }
    $after = Get-HostsStateFor -Text $check.Text -Expected $(if ($Off) { @() } else { $expLines })
    if ($Off) {
        if ($after.State -ne 0) { $res.Err = '删除后下载块仍然存在'; return $res }
    } else {
        if ($after.State -ne 1) { $res.Err = '写入后下载块与期望不一致'; return $res }
    }

    $reclaimOut = $true
    if ($Off) { $reclaimOut = $ReclaimSeparator.IsPresent }
    $beforeOutside = Get-TextWithoutDownloadBlock $text $nl -ReclaimSeparator:$reclaimOut
    $afterOutside  = Get-TextWithoutDownloadBlock $check.Text $nl -ReclaimSeparator:$reclaimOut
    if ($beforeOutside -cne $afterOutside) { $res.Err = '写入 hosts 后块外内容发生变化（已保留备份）'; return $res }

    $pairs = @(
        @('# === SteamCommunity BEGIN ===', '# === SteamCommunity END ==='),
        @('# === SteamCM BEGIN ===', '# === SteamCM END ===')
    )
    foreach ($pair in $pairs) {
        $b1 = Get-SegmentText $text $pair[0] $pair[1]
        $b2 = Get-SegmentText $check.Text $pair[0] $pair[1]
        if ($b1 -cne $b2) { $res.Err = '写入 hosts 后发现 ' + $pair[0] + ' 段被改动（已保留备份）'; return $res }
    }

    try { & ipconfig /flushdns 2>&1 | Out-Null } catch { }
    $res.Ok = $true
    $res.State = $after.State
    return $res
}

function Get-CurrentHostsStateValue {
    $info = Read-TextFileInfo $HostsFile
    if (-not $info.Ok) { return 0 }
    $st = Read-StateFile
    $exp = $null
    if ($st) { $exp = @(Get-BlockLinesFromTargets @($st.hosts)) }
    $hs = Get-HostsStateFor -Text $info.Text -Expected $exp
    return [int]$hs.State
}

# ==================== 状态文件 ====================

function Read-StateFile {
    if (-not (Test-Path -LiteralPath $StatePath)) { return $null }
    try {
        $raw = [IO.File]::ReadAllText($StatePath, (New-Object Text.UTF8Encoding($false)))
        if (-not $raw -or -not $raw.Trim()) { return $null }
        return ($raw | ConvertFrom-Json)
    } catch { return $null }
}

function Get-PlanPorts {
    if ($ListenPort -ne 443) { return @($ListenPort) }
    return @(443, 80)
}

function Write-StateFile($prep) {
    if ($DryRun) { return $false }
    try {
        if (-not (Test-Path -LiteralPath $StateDir)) { New-Item -ItemType Directory -Path $StateDir -Force | Out-Null }
        $hostsArr = @()
        foreach ($t in @($prep.Targets)) {
            if ($null -eq $t) { continue }
            $hostsArr += [ordered]@{
                host   = [string]$t.Host
                ip     = [string]$t.Ip
                port   = [int]$t.Port
                map    = [string]$t.Map
                rtt_ms = [int]$t.Rtt
                mbps   = [double]$t.Mbps
                score  = [double]$t.Score
                state  = [string]$t.State
                url    = [string]$t.Url
            }
        }
        $ifacesArr = @()
        foreach ($f in @($prep.Ifaces)) {
            if ($null -eq $f) { continue }
            $ifacesArr += [ordered]@{ name = [string]$f.Name; ip = [string]$f.Ip; ifindex = [int]$f.IfIndex }
        }
        $cfg = $prep.Config
        if ($null -eq $cfg) { $cfg = @{ Path=''; Backup=''; Sha256=''; Action='untouched' } }
        $obj = [ordered]@{
            version      = 1
            generated    = (Get-Date).ToString('o')
            probe_mode   = [string]$prep.ProbeMode
            listen_ports = @($prep.Ports)
            ifaces       = $ifacesArr
            hosts        = $hostsArr
            config       = [ordered]@{
                path   = [string]$cfg.Path
                backup = [string]$cfg.Backup
                sha256 = [string]$cfg.Sha256
                action = [string]$cfg.Action
            }
        }
        $json = $obj | ConvertTo-Json -Depth 6
        if (-not (Save-TextAtomic -Path $StatePath -Text $json -WithBom $false)) { return $false }
        return $true
    } catch { return $false }
}

function Update-StateConfigAction([string]$action) {
    if ($DryRun) { return }
    $st = Read-StateFile
    if (-not $st) { return }
    try {
        if ($null -eq $st.config) { return }
        $st.config.action = $action
        $json = $st | ConvertTo-Json -Depth 6
        [IO.File]::WriteAllText($StatePath, $json, (New-Object Text.UTF8Encoding($false)))
    } catch { }
}

# F30：记账「本通道写 hosts 段时补过分隔换行」。disable 只有读到这笔账才回收那一个
# 换行；手写/外部注入的段没有账，删除时绝不碰段前字节（含末行 CRLF）。
function Update-StateHostsSep([int]$value, [string]$BaseText = '') {
    if ($DryRun) { return }
    if (Get-Command Save-HostsWriteMeta -ErrorAction SilentlyContinue) {
        [void](Save-HostsWriteMeta -StateDir $StateDir -Kind 'download' -SepAdded ([bool]($value -eq 1)) -BaseText $BaseText)
    }
    $st = Read-StateFile
    if (-not $st) { return }
    try {
        $st | Add-Member -NotePropertyName hostsSepAdded -NotePropertyValue $value -Force
        $json = $st | ConvertTo-Json -Depth 6
        [void](Save-TextAtomic -Path $StatePath -Text $json -WithBom $false)
    } catch { }
}
function Get-ConfigRecord {
    $rec = @{ Path = ''; Backup = ''; Sha256 = ''; Action = 'untouched' }
    $st = Read-StateFile
    if ($st -and $st.config) {
        $rec.Path = [string]$st.config.path
        $rec.Backup = [string]$st.config.backup
        $rec.Sha256 = [string]$st.config.sha256
        if ($st.config.action) { $rec.Action = [string]$st.config.action }
    }
    if (-not $rec.Path) {
        $sp = Get-SteamPath
        if ($sp) { $rec.Path = Join-Path $sp 'config\config.vdf' }
    }
    return $rec
}

# ==================== 网卡枚举（复用 split-proxy.ps1 语义） ====================

function Get-SdIfaces {
    $out = @()
    try {
        $adapters = @(Get-NetAdapter -ErrorAction Stop | Where-Object { $_.Status -eq 'Up' })
    } catch { return @() }
    foreach ($ad in $adapters) {
        try {
            $ip = Get-NetIPAddress -InterfaceIndex $ad.ifIndex -AddressFamily IPv4 -ErrorAction Stop |
                  Where-Object { $_.IPAddress -notlike '169.254.*' -and $_.IPAddress -notlike '127.*' } |
                  Select-Object -First 1
            if (-not $ip) { continue }
            $gw = Get-NetRoute -InterfaceIndex $ad.ifIndex -AddressFamily IPv4 -DestinationPrefix '0.0.0.0/0' -ErrorAction Stop |
                  Select-Object -First 1
            if (-not $gw) { continue }
            $desc = [string]$ad.InterfaceDescription
            $isVirtual = $desc -match 'TAP|TUN|Wintun|Tunnel|VirtualBox|Hyper-V|vEthernet|WSL|Loopback|Npcap|WireGuard|Bluetooth|Miniport'
            $out += [pscustomobject]@{
                Name    = [string]$ad.Name
                Ip      = [string]$ip.IPAddress
                IfIndex = [int]$ad.ifIndex
                Virtual = [bool]$isVirtual
                Metric  = [int]$gw.InterfaceMetric
            }
        } catch { continue }
    }
    $physical = @($out | Where-Object { -not $_.Virtual })
    $pool = @()
    if ($physical.Count -gt 0) { $pool = $physical } else { $pool = @($out) }
    return @($pool | Sort-Object Virtual, Metric, Name)
}

function Get-SdIfaceRecords($ifaces) {
    $recs = @()
    foreach ($f in @($ifaces)) {
        if ($null -eq $f) { continue }
        $native = New-Object SdIface
        $native.Name = [string]$f.Name
        $native.Ip = [string]$f.Ip
        $native.IfIndex = [int]$f.IfIndex
        $recs += $native
    }
    return $recs
}

# ==================== 中继进程管理 ====================

function Get-RelayPid {
    if (-not (Test-Path -LiteralPath $PidPath)) { return 0 }
    $p = 0
    try { $p = [int](([IO.File]::ReadAllText($PidPath)).Trim()) } catch { return 0 }
    if ($p -le 0) { return 0 }
    $proc = Get-Process -Id $p -ErrorAction SilentlyContinue
    if (-not $proc) { return 0 }
    try {
        $ci = Get-CimInstance Win32_Process -Filter ('ProcessId=' + $p) -ErrorAction Stop
        if ($ci -and $ci.CommandLine) {
            $cmd = [string]$ci.CommandLine
            if ($cmd -notmatch 'steam-download\.ps1') { return 0 }
            if ($cmd -notmatch '\-Action\s+run') { return 0 }
        }
    } catch { }
    return $p
}

function Test-RelayAlive {
    return ((Get-RelayPid) -gt 0)
}

function Get-SdListeners {
    $maps = @{}
    $ports = @()
    $st = Read-StateFile
    if ($st) {
        foreach ($h in @($st.hosts)) { if ($h -and $h.map) { $maps[[string]$h.map] = $true } }
        foreach ($p in @($st.listen_ports)) { if ($null -ne $p) { $ports += [int]$p } }
    }
    if ($ports.Count -eq 0) { $ports = Get-PlanPorts }
    if ($maps.Count -eq 0) {
        for ($i = 10; $i -le 25; $i++) { $maps[('127.0.0.' + $i)] = $true }
    }
    try { $all = @(Get-NetTCPConnection -State Listen -ErrorAction Stop) }
    catch { return @() }
    # F9：只认属于中继进程的监听。别的进程占着同一个回环地址:端口时，
    # 按地址统计会把它算进来（qa 复现过「占住 127.0.0.10:443 仍报 16 监听」）。
    $ownPid = 0
    if ($script:RelayPid -gt 0) { $ownPid = [int]$script:RelayPid } else { $ownPid = [int](Get-RelayPid) }
    $res = @()
    foreach ($c in $all) {
        try {
            $la = [string]$c.LocalAddress
            $lp = [int]$c.LocalPort
            if (-not ($maps.ContainsKey($la) -and ($ports -contains $lp))) { continue }
            if ($ownPid -gt 0 -and [int]$c.OwningProcess -ne $ownPid) { continue }
            $res += $c
        } catch { }
    }
    return $res
}

# F9：实测绑定结果。只认操作系统里真实存在的监听，不用配置/状态推算。
# Maps 是本次计划要绑的回环地址，Ports 是本次计划端口；key 形如 127.0.0.10:443。
function Get-BoundKeys {
    param([string[]]$Maps, [int[]]$Ports, [int]$RelayPid = 0)
    $res = @()
    try { $all = @(Get-NetTCPConnection -State Listen -ErrorAction Stop) } catch { return @() }
    $ownPid = 0
    if ($RelayPid -gt 0) { $ownPid = [int]$RelayPid } elseif ($script:RelayPid -gt 0) { $ownPid = [int]$script:RelayPid }
    foreach ($c in $all) {
        try {
            $la = [string]$c.LocalAddress
            $lp = [int]$c.LocalPort
            if (-not (($Maps -contains $la) -and ($Ports -contains $lp))) { continue }
            # 只算中继自己绑的；被别的进程占住的同名端口不算本次成功
            if ($ownPid -gt 0 -and [int]$c.OwningProcess -ne $ownPid) { continue }
            $res += ($la + ':' + [string]$lp)
        } catch { }
    }
    return @($res | Sort-Object -Unique)
}

function Get-PortsCsv($listeners) {    $set = @{}
    foreach ($c in @($listeners)) {
        try { $set[[int]$c.LocalPort] = $true } catch { }
    }
    $ports = @($set.Keys | Sort-Object -Descending)
    return ($ports -join ',')
}

function Read-Counters {
    $c = @{ Pid = 0; Conns = 0; BytesIn = 0; BytesOut = 0; Egress = @(); Listeners = @(); Failed = @() }
    if (-not (Test-Path -LiteralPath $CounterPath)) { return $c }
    try {
        $j = [IO.File]::ReadAllText($CounterPath) | ConvertFrom-Json
        $c.Pid = [int]$j.pid
        $c.Conns = [int]$j.conns
        $c.BytesIn = [long]$j.bytes_in
        $c.BytesOut = [long]$j.bytes_out
        $c.Egress = @($j.egress_hits)
        $c.Listeners = @($j.listeners)
        $c.Failed = @($j.failed)
    } catch { }
    if ($c.Pid -ne 0 -and $c.Pid -ne (Get-RelayPid)) {
        $c.Conns = 0; $c.BytesIn = 0; $c.BytesOut = 0; $c.Egress = @(); $c.Listeners = @(); $c.Failed = @()
    }
    return $c
}

function Start-SdRelay($prep) {
    # F9：把本次目标计划写到临时文件（不在 StateDir 下），中继用它启动；
    # state 文件随后才写，因此 StateDir 不可写时中继已经起来，回滚路径可被触发。
    $plan = ''
    try {
        $hostsArr = @()
        foreach ($t in @($prep.Targets)) {
            if ($null -eq $t) { continue }
            $hostsArr += [ordered]@{
                host  = [string]$t.Host
                ip    = [string]$t.Ip
                port  = [int]$t.Port
                map   = [string]$t.Map
                state = [string]$t.State
            }
        }
        $ifacesArr = @()
        foreach ($f in @($prep.Ifaces)) {
            if ($null -eq $f) { continue }
            $ifacesArr += [ordered]@{ name = [string]$f.Name; ip = [string]$f.Ip; ifindex = [int]$f.IfIndex }
        }
        $obj = [ordered]@{
            version      = 1
            probe_mode   = [string]$prep.ProbeMode
            listen_ports = @($prep.Ports)
            ifaces       = $ifacesArr
            hosts        = $hostsArr
        }
        $plan = Join-Path ([IO.Path]::GetTempPath()) ('steam-download-plan-' + $PID + '-' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.json')
        if (-not (Save-TextAtomic -Path $plan -Text ($obj | ConvertTo-Json -Depth 6) -WithBom $false)) { throw '写计划文件失败' }
        $script:PlanPath = $plan
    } catch {
        Write-SdLog ('start-relay plan failed: ' + (Format-Err $_))
        return $false
    }

    $pargs = @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden',
        '-File', ('"' + $PSCommandPath + '"'),
        '-Action', 'run',
        '-NoElevate',
        '-StateDir', ('"' + $StateDir + '"'),
        '-LogDir', ('"' + $LogDir + '"'),
        '-PlanFile', ('"' + $plan + '"'),
        '-ListenPort', [string]$ListenPort,
        '-MaxConns', [string]$MaxConns,
        '-IdleSec', [string]$IdleSec
    )
    try {
        # 注意：这里绝不能加 -RedirectStandardOutput。PS 5.1 带重定向启动会置
        # bInheritHandles=TRUE，daemon 顺手继承了调用方的 stdout 管道，父进程
        # ReadToEnd 永远等不到 EOF（实测 27s 才返回）。无重定向的 Start-Process
        # 走 ShellExecute，不继承句柄（实测 1s 返回）。
        $sp = Start-Process -FilePath 'powershell.exe' -ArgumentList $pargs -WorkingDirectory $Root -WindowStyle Hidden -PassThru -ErrorAction Stop
        # ShellExecute 起的进程，$sp.Id 不一定是真正跑脚本的 powershell（可能是中转进程），
        # 绑定归属要用 daemon 自己写出的 PID（见 Wait-SdRelay 里的 Get-RelayPid）。
        if ($sp) { $sp.Dispose() }
        return $true
    } catch {
        Write-SdLog ('start-relay failed: ' + (Format-Err $_))
        return $false
    }
}

function Wait-SdRelay([int]$expectAtLeast) {
    # 子进程要先 Add-Type 编译再绑定，PID 文件也是绑定后才写；
    # 所以这里只认「实际监听数」，最多等 20s。
    $deadline = (Get-Date).AddSeconds(20)
    $ready = $false
    while ((Get-Date) -lt $deadline) {
        $lis = @(Get-SdListeners).Count
        if ($expectAtLeast -le 0) {
            if ($lis -gt 0) { $ready = $true; break }
        } elseif ($lis -ge $expectAtLeast) {
            $ready = $true; break
        }
        Start-Sleep -Milliseconds 300
    }
    if (-not $ready) { $ready = (@(Get-SdListeners).Count -gt 0) }
    # 等 daemon 写出自己的 PID：后续「真实 bind」判定要按这个进程过滤，
    # 不然别的进程占着同一个 回环IP:端口 会被误算成我们绑上了。
    $pidDeadline = (Get-Date).AddSeconds(6)
    while ((Get-Date) -lt $pidDeadline) {
        $rp = [int](Get-RelayPid)
        if ($rp -gt 0) { $script:RelayPid = $rp; break }
        Start-Sleep -Milliseconds 200
    }
    return $ready
}

function Wait-SdBound {
    # F11：中继刚起时探测会抢跑（daemon 还要 Add-Type 编译再绑定）。
    # 这里收敛等待「所有期望的 回环IP:端口 都由中继进程真实持有」，超时才交回调用方回滚。
    param([string[]]$Maps, [int[]]$Ports, [string[]]$Desired, [int]$TimeoutSec = 30)
    $deadline = (Get-Date).AddSeconds([Math]::Max(5, $TimeoutSec))
    $noPidSince = $null
    $last = @()
    while ((Get-Date) -lt $deadline) {
        $rp = [int](Get-RelayPid)
        if ($rp -gt 0) { $script:RelayPid = $rp; $noPidSince = $null }
        if ($script:RelayPid -gt 0) {
            $last = @(Get-BoundKeys -Maps $Maps -Ports $Ports -RelayPid $script:RelayPid)
            $missing = @($Desired | Where-Object { $last -notcontains $_ })
            if ($missing.Count -eq 0) { return $last }
        } else {
            # 连 PID 都写不出来（StateDir 不可写 / 中继起不来）：别干等满超时
            if ($null -eq $noPidSince) { $noPidSince = Get-Date }
            elseif (((Get-Date) - $noPidSince).TotalSeconds -ge 10) { break }
        }
        Start-Sleep -Milliseconds 400
    }
    return $last
}

function Stop-SdRelay {
    $pids = New-Object 'System.Collections.Generic.List[int]'
    $p = Get-RelayPid
    if ($p -gt 0) { $pids.Add($p) }
    try {
        $procs = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction Stop)
        foreach ($pr in $procs) {
            try {
                if ([int]$pr.ProcessId -eq $PID) { continue }
                $cmd = [string]$pr.CommandLine
                if ($cmd -match 'steam-download\.ps1' -and $cmd -match '\-Action\s+run') {
                    if (-not $pids.Contains([int]$pr.ProcessId)) { $pids.Add([int]$pr.ProcessId) }
                }
            } catch { }
        }
    } catch { }

    $killed = 0
    foreach ($id in $pids) {
        try { Stop-Process -Id $id -Force -ErrorAction Stop; $killed++ } catch { }
    }
    $deadline = (Get-Date).AddSeconds(6)
    while ((Get-Date) -lt $deadline) {
        if (-not (Test-RelayAlive) -and @(Get-SdListeners).Count -eq 0) { break }
        Start-Sleep -Milliseconds 250
    }
    if (Test-Path -LiteralPath $PidPath) { Remove-Item -LiteralPath $PidPath -Force -ErrorAction SilentlyContinue }
    $script:RelayPid = 0
    return @{ Killed = $killed; Listening = @(Get-SdListeners).Count }
}

function Get-CounterListenerKeys {
    $keys = @()
    $c = Read-Counters
    foreach ($l in @($c.Listeners)) {
        try { $keys += (([string]$l.map) + ':' + [string]([int]$l.port)) } catch { }
    }
    return $keys
}

function Get-DesiredListenerKeys($prep) {
    $keys = @()
    $ports = @($prep.Ports)
    foreach ($t in @($prep.Targets)) {
        if ($null -eq $t) { continue }
        if ([string]$t.State -ne 'ok' -or -not $t.Map) { continue }
        foreach ($p in $ports) { $keys += ([string]$t.Map + ':' + [string]$p) }
    }
    return $keys
}

function Compare-KeySets($a, $b) {
    $sa = @($a | Sort-Object -Unique)
    $sb = @($b | Sort-Object -Unique)
    if ($sa.Count -ne $sb.Count) { return $false }
    for ($i = 0; $i -lt $sa.Count; $i++) { if ($sa[$i] -ne $sb[$i]) { return $false } }
    return $true
}

# ==================== CDN 发现 / DNS / 选优 ====================

function Test-CdnHostName([string]$h) {
    if (-not $h) { return $false }
    $x = ([string]$h).Trim().ToLowerInvariant()
    if ($x -eq 'steamcontent.com') { return $true }
    if ($x -match '^[a-z0-9][a-z0-9.\-]*\.steamcontent\.com$') { return $true }
    foreach ($d in $KnownCdnDomains) {
        if ($x -eq $d -or $x.EndsWith('.' + $d)) { return $true }
    }
    return $false
}

# content_log.txt 的定位（-ContentLog 显式给的优先）。
function Get-ContentLogPath {
    if ($ContentLog) { return [string]$ContentLog }
    $steam = Get-SteamPath
    if ($steam) {
        $cand = Join-Path $steam 'logs\content_log.txt'
        if (Test-Path -LiteralPath $cand) { return $cand }
    }
    return ''
}

# 解析 Steam 的 content_log.txt。Steam 全程持有写句柄，普通 ReadAllText 会直接抛
# 「正被另一进程使用」，所以必须按 FileShare.ReadWrite 共享读。
# 日志行真实形态：
#   HTTPS (SteamCache,440) - cache10-hkg1.steamcontent.com (103.28.54.151:443 / 127.0.0.1:7897, host: ...): No Connection
# 注意括号里是「真实 IP:443 / 代理」，两段都要取。
function Get-CdnLogFacts([string]$Path) {
    $f = @{ Counts = @{}; LastSeq = @{}; Urls = @{}; Ips = @{}; Proxy = ''; ProxyHosts = @(); Err = '' }
    if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { $f.Err = 'missing'; return $f }
    $text = ''
    try {
        $fs = New-Object IO.FileStream($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
        try {
            $sr = New-Object IO.StreamReader($fs, [Text.Encoding]::UTF8)
            try { $text = $sr.ReadToEnd() } finally { $sr.Close() }
        } finally { $fs.Close() }
    } catch {
        try { $text = [Text.Encoding]::UTF8.GetString([IO.File]::ReadAllBytes($Path)) }
        catch { $f.Err = (Format-Err $_); return $f }
    }

    $seq = 0
    $proxySeen = @{}
    foreach ($line in ($text -split "`r?`n")) {
        $pm = [regex]::Match($line, '/\s*(127\.0\.0\.1|localhost|\[::1\]):(\d{2,5})\b')
        $proxyVal = ''
        if ($pm.Success) {
            $proxyVal = $pm.Groups[1].Value + ':' + $pm.Groups[2].Value
            $f.Proxy = $proxyVal
        }

        $hostsOnLine = @()
        foreach ($m in [regex]::Matches($line, '(?i)\b((?:cache|st|dl|steamcontent)[a-z0-9.\-]*\.steamcontent\.com)\b')) {
            $hostsOnLine += $m.Groups[1].Value.ToLowerInvariant()
        }
        foreach ($d in $KnownCdnDomains) {
            if ([regex]::IsMatch($line, ('(?i)\b' + [regex]::Escape($d) + '\b'))) { $hostsOnLine += $d }
        }
        $hostsOnLine = @($hostsOnLine | Select-Object -Unique)
        if ($hostsOnLine.Count -eq 0) { continue }

        $url = ''
        $um = [regex]::Match($line, 'https?://[^\s"''<>]+')
        if ($um.Success) { $url = $um.Value }

        # 真实 IP 优先取 "(IP:443 /" 这一形态；旧的 "ip: x.x.x.x" 只作兜底
        $ipHint = ''
        $im = [regex]::Match($line, '\((\d{1,3}(?:\.\d{1,3}){3}):443\b')
        if (-not $im.Success) { $im = [regex]::Match($line, '(?i)\bip:?\s*([0-9]{1,3}(?:\.[0-9]{1,3}){3})') }
        if ($im.Success) { $ipHint = $im.Groups[1].Value }

        foreach ($h in $hostsOnLine) {
            if (-not (Test-CdnHostName $h)) { continue }
            $f.Counts[$h] = 1 + [int]$f.Counts[$h]
            $f.LastSeq[$h] = $seq++
            if ($url) { $f.Urls[$h] = $url }
            if ($proxyVal -and -not $proxySeen.ContainsKey($h)) {
                $proxySeen[$h] = $true
                $f.ProxyHosts += $h
            }
            if ($ipHint) {
                if (-not $f.Ips.ContainsKey($h)) { $f.Ips[$h] = @() }
                if (@($f.Ips[$h]) -notcontains $ipHint -and @($f.Ips[$h]).Count -lt 4) {
                    $f.Ips[$h] = @($f.Ips[$h]) + $ipHint
                }
            }
        }
    }
    return $f
}

function Get-CdnProxyHint([string]$Proxy) {
    if (-not $Proxy) { return '' }
    return ('Steam 正在使用代理 ' + $Proxy + '，hosts 映射对下载不生效；请关闭该代理或让代理自行分流 *.steamcontent.com')
}

function Get-CdnHostDiscovery {
    param([string]$LogOverride = '')
    $res = @{ Hosts = @(); Urls = @{}; Ips = @{}; Hint = ''; Source = 'fallback'; Found = 0; Proxy = ''; ProxyHosts = @() }
    $picked = New-Object 'System.Collections.Generic.List[string]'

    $logPath = $LogOverride
    if (-not $logPath) { $logPath = Get-ContentLogPath }
    $facts = Get-CdnLogFacts $logPath
    $res.Proxy = [string]$facts.Proxy
    $res.ProxyHosts = @($facts.ProxyHosts)
    $res.Ips = $facts.Ips
    $res.Urls = $facts.Urls

    if ($Hosts) {
        # 显式 -Hosts：主机清单以参数为准，但代理仍要报告（走代理时 hosts 一样无效）
        foreach ($h in ($Hosts -split ',')) {
            $x = ([string]$h).Trim().ToLowerInvariant()
            if (-not $x) { continue }
            if (-not (Test-CdnHostName $x)) { continue }
            if (-not $picked.Contains($x)) { $picked.Add($x) }
            if ($picked.Count -ge $MaxHosts) { break }
        }
        $res.Source = 'param'
        $res.Hosts = @($picked)
        $res.Found = $picked.Count
        return $res
    }

    if ($facts.Counts.Count -gt 0) {
        # 出现次数优先（这才是 Steam 真在用的主机）；同次数看谁最近出现；再按名字稳定排序
        $ordered = @($facts.Counts.Keys | Sort-Object -Property `
            @{ Expression = { [int]$facts.Counts[$_] }; Descending = $true }, `
            @{ Expression = { [int]$facts.LastSeq[$_] }; Descending = $true }, `
            @{ Expression = { [string]$_ }; Descending = $false })
        foreach ($h in $ordered) {
            if ($picked.Count -ge $MaxHosts) { break }
            if (-not $picked.Contains($h)) { $picked.Add($h) }
        }
        if ($picked.Count -gt 0) { $res.Source = 'content_log' }
    }

    if ($picked.Count -eq 0) {
        foreach ($h in $FallbackHosts) {
            if ($picked.Count -ge $MaxHosts) { break }
            if (-not $picked.Contains($h)) { $picked.Add($h) }
        }
        if ($facts.Err -eq 'missing') {
            $res.Hint = '未找到 content_log.txt（Steam 还没下载过内容？），使用内置候选'
        } else {
            $res.Hint = '未在 content_log.txt 中找到 CDN 主机，使用内置候选'
        }
        $res.Source = 'fallback'
    }

    $ph = Get-CdnProxyHint $res.Proxy
    if ($ph) {
        if ($res.Hint) { $res.Hint = $res.Hint + '；' + $ph } else { $res.Hint = $ph }
    }

    $res.Hosts = @($picked)
    $res.Found = $picked.Count
    return $res
}

function Resolve-DohHosts([string]$name) {
    $res = @{ A = @(); Aaaa = $false; Ok = $false; Err = '' }
    $q = [Uri]::EscapeDataString($name)
    $urls = @(
        ('https://dns.alidns.com/resolve?name=' + $q + '&type=A'),
        ('https://cloudflare-dns.com/dns-query?name=' + $q + '&type=A')
    )
    foreach ($u in $urls) {
        try {
            $r = Invoke-WebRequest -Uri $u -UseBasicParsing -TimeoutSec 8 -Headers @{ 'Accept' = 'application/dns-json' } -ErrorAction Stop
            $j = $null
            try { $j = $r.Content | ConvertFrom-Json } catch { $j = $null }
            if ($j -and $j.Answer) {
                foreach ($a in @($j.Answer)) {
                    try {
                        if ([int]$a.type -ne 1) { continue }
                        $ip = [string]$a.data
                        $parsed = [System.Net.IPAddress]::None
                        if ([System.Net.IPAddress]::TryParse($ip, [ref]$parsed) -and
                            $parsed.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork) {
                            if (@($res.A) -notcontains $ip) { $res.A = @($res.A) + $ip }
                        }
                    } catch { }
                }
            }
            if (@($res.A).Count -gt 0) { $res.Ok = $true; $res.Err = ''; return $res }
            if ($j -and $j.Status -eq 3) { $res.Err = 'nxdomain'; return $res }
        } catch {
            if (-not $res.Err) { $res.Err = Format-Err $_ }
        }
    }

    if (@($res.A).Count -eq 0) {
        try {
            $u2 = 'https://dns.alidns.com/resolve?name=' + $q + '&type=AAAA'
            $r2 = Invoke-WebRequest -Uri $u2 -UseBasicParsing -TimeoutSec 8 -Headers @{ 'Accept' = 'application/dns-json' } -ErrorAction Stop
            $j2 = $r2.Content | ConvertFrom-Json
            if ($j2 -and $j2.Answer) {
                foreach ($a in @($j2.Answer)) { if ([int]$a.type -eq 28) { $res.Aaaa = $true } }
            }
            if ($res.Aaaa) { $res.Err = 'ipv6-only' }
        } catch { }
    }
    return $res
}

function New-TargetEntry {
    param(
        [string]$h, [string]$ip, [int]$port, [string]$map,
        [int]$rtt, [double]$mbps, [double]$score, [string]$state, [int]$cands, [string]$url
    )
    return [pscustomobject]@{
        Host = $h; Ip = $ip; Port = $port; Map = $map
        Rtt = $rtt; Mbps = $mbps; Score = $score
        State = $state; Cands = $cands; Url = $url
    }
}

function Get-MapNodeKind($node) {
    if ($null -eq $node) { return 'null' }
    if ($node -is [System.Array]) { return 'array' }
    if ($node -is [System.Management.Automation.PSCustomObject]) { return 'object' }
    if ($node -is [string]) { return 'string' }
    if ($node -is [ValueType]) { return 'scalar' }
    return 'other'
}

# MapFile 的 host / ip 会进入 hosts 行与 TCP 探测，必须拒绝换行注入、非法主机名、
# 私网/回环/组播等非公网单播 IPv4，以及重复主机。
function Test-MapSafeHostname([string]$h) {
    if ([string]::IsNullOrEmpty($h) -or $h.Length -gt 253) { return $false }
    if ($h -cnotmatch '\A[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?(?:\.[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?)+\z') { return $false }
    $last = $h.Substring($h.LastIndexOf('.') + 1)
    return ($last -match '[A-Za-z]')
}

function Test-MapPublicUnicastIPv4([string]$ipText) {
    if ($ipText -cnotmatch '\A(?:(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)\.){3}(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)\z') { return $false }
    $parsed = [System.Net.IPAddress]::None
    if (-not [System.Net.IPAddress]::TryParse($ipText, [ref]$parsed)) { return $false }
    if ($parsed.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetwork) { return $false }
    $b = $parsed.GetAddressBytes()
    $a = [int]$b[0]; $c = [int]$b[1]; $d = [int]$b[2]
    if ($a -eq 0 -or $a -eq 10 -or $a -eq 127 -or $a -ge 224) { return $false }
    if ($a -eq 100 -and $c -ge 64 -and $c -le 127) { return $false }
    if ($a -eq 169 -and $c -eq 254) { return $false }
    if ($a -eq 172 -and $c -ge 16 -and $c -le 31) { return $false }
    if ($a -eq 192 -and $c -eq 168) { return $false }
    if ($a -eq 192 -and $c -eq 0 -and ($d -eq 0 -or $d -eq 2)) { return $false }
    if ($a -eq 198 -and ($c -eq 18 -or $c -eq 19 -or ($c -eq 51 -and $d -eq 100))) { return $false }
    if ($a -eq 203 -and $c -eq 0 -and $d -eq 113) { return $false }
    return $true
}

# F13：Read-MapFile 的严格版本。返回 { Ok; Entries; Err; Kind }，绝不 throw，
# 由调用方决定如何映射到 DL_ERR（-SelfTest 也直接调它）。
# 关键点：
#   1) 先按顶层节点类型分支（数组 / 对象 / null），不用 `$null -ne $j.hosts`：
#      PowerShell 的成员枚举会把「数组里每个元素的 hosts 属性」摊平成数组，
#      顶层是数组且元素 >= 2 时得到全 $null，多主机清单因此被解析成 0 条（F13）。
#   2) 对象形态用 PSObject.Properties 的「属性存在性」判断，而不是值比较。
#   3) 「清单为空」（Kind=empty）与「条目字段缺失/非法」（Kind=item）分开，
#      后者点名到序号与字段名。
function Read-MapFileEx([string]$path) {
    if (-not $path) {
        return [pscustomobject]@{ Ok = $false; Entries = @(); Kind = 'nopath'; Err = 'MapFile 路径为空' }
    }
    $full = ''
    try { $full = [IO.Path]::GetFullPath($path) } catch { }
    if (-not $full) {
        return [pscustomobject]@{ Ok = $false; Entries = @(); Kind = 'nopath'; Err = ('MapFile 路径非法：' + $path) }
    }
    if (-not (Test-Path -LiteralPath $full)) {
        return [pscustomobject]@{ Ok = $false; Entries = @(); Kind = 'missing'; Err = ('MapFile 不存在：' + $full) }
    }
    if (Test-Path -LiteralPath $full -PathType Container) {
        return [pscustomobject]@{ Ok = $false; Entries = @(); Kind = 'isdir'; Err = ('MapFile 指向目录，不是文件：' + $full) }
    }

    $raw = ''
    try { $raw = [IO.File]::ReadAllText($full, (New-Object Text.UTF8Encoding($false))) }
    catch {
        return [pscustomobject]@{ Ok = $false; Entries = @(); Kind = 'io'; Err = ('MapFile 读取失败：' + (Format-Err $_)) }
    }
    if (-not $raw -or -not $raw.Trim()) {
        return [pscustomobject]@{ Ok = $false; Entries = @(); Kind = 'empty'; Err = ('MapFile 清单为空：文件内容为空（' + $full + '）') }
    }

    $j = $null
    try { $j = $raw | ConvertFrom-Json -ErrorAction Stop }
    catch {
        return [pscustomobject]@{ Ok = $false; Entries = @(); Kind = 'badjson'; Err = ('MapFile 不是合法 JSON：' + (Format-Err $_)) }
    }

    $kind = Get-MapNodeKind $j
    $items = @()
    $label = ''
    if ($kind -eq 'array') {
        $label = '顶层数组'
        $items = @($j)
        if ($items.Count -eq 0) {
            return [pscustomobject]@{ Ok = $false; Entries = @(); Kind = 'empty'; Err = 'MapFile 清单为空：顶层是空数组 []' }
        }
    } elseif ($kind -eq 'object') {
        $hp = $j.PSObject.Properties['hosts']
        if ($null -ne $hp) {
            $hv = $hp.Value
            $hk = Get-MapNodeKind $hv
            $label = 'hosts 数组'
            if ($hk -eq 'null') {
                return [pscustomobject]@{ Ok = $false; Entries = @(); Kind = 'empty'; Err = 'MapFile 清单为空：hosts 是空数组 []' }
            }
            if ($hk -ne 'array') {
                return [pscustomobject]@{ Ok = $false; Entries = @(); Kind = 'shape'; Err = ('MapFile 清单格式错误：hosts 必须是数组（实际 ' + $hk + '）') }
            }
            $items = @($hv)
            if ($items.Count -eq 0) {
                return [pscustomobject]@{ Ok = $false; Entries = @(); Kind = 'empty'; Err = 'MapFile 清单为空：hosts 是空数组 []' }
            }
        } else {
            $label = '单对象'
            if (@($j.PSObject.Properties).Count -eq 0) {
                return [pscustomobject]@{ Ok = $false; Entries = @(); Kind = 'empty'; Err = 'MapFile 清单为空：顶层对象 {} 没有任何条目' }
            }
            $items = @($j)
        }
    } elseif ($kind -eq 'null') {
        return [pscustomobject]@{ Ok = $false; Entries = @(); Kind = 'empty'; Err = 'MapFile 清单为空：JSON 为 null 或空数组 []' }
    } else {
        return [pscustomobject]@{ Ok = $false; Entries = @(); Kind = 'shape'; Err = ('MapFile 顶层必须是数组或对象（实际 ' + $kind + '）') }
    }

    $entries = @()
    $bad = @()
    $seenHosts = @{}
    $idx = 0
    foreach ($e in $items) {
        $idx++
        if ($null -eq $e) { $bad += ('第 ' + $idx + ' 条为 null'); continue }
        $ek = Get-MapNodeKind $e
        if ($ek -ne 'object') {
            $bad += ('第 ' + $idx + ' 条不是对象（实际 ' + $ek + '）'); continue
        }
        $props = $e.PSObject.Properties
        $miss = @()
        if ($null -eq $props['host']) { $miss += 'host' }
        if ($null -eq $props['ip'])   { $miss += 'ip' }
        if ($miss.Count -gt 0) {
            $bad += ('第 ' + $idx + ' 条缺少字段 ' + ($miss -join '、')); continue
        }
        $h  = [string]$props['host'].Value
        $ip = [string]$props['ip'].Value
        if (-not $h.Trim())  { $bad += ('第 ' + $idx + ' 条字段 host 为空'); continue }
        if (-not $ip.Trim()) { $bad += ('第 ' + $idx + ' 条字段 ip 为空'); continue }
        $port = 443
        if ($null -ne $props['port']) {
            $pv = [string]$props['port'].Value
            $pi = 0
            if (-not [int]::TryParse($pv, [ref]$pi) -or $pi -lt 1 -or $pi -gt 65535) {
                $bad += ('第 ' + $idx + ' 条字段 port 不是 1-65535 的整数：' + $pv); continue
            }
            $port = $pi
        }
        $parsed = [System.Net.IPAddress]::None
        $hostName = $h.Trim()
        $ipText = $ip.Trim()
        if (-not (Test-MapSafeHostname $hostName)) {
            $bad += ('第 ' + $idx + ' 条字段 host 不是合法单主机名：' + ($hostName -replace '[\r\n\t]', ' ')); continue
        }
        $hostKey = $hostName.ToLowerInvariant()
        if ($seenHosts.ContainsKey($hostKey)) {
            $bad += ('第 ' + $idx + ' 条字段 host 与前面的条目重复：' + $hostName); continue
        }
        if (-not (Test-MapPublicUnicastIPv4 $ipText)) {
            $bad += ('第 ' + $idx + ' 条字段 ip 不是公网单播 IPv4 地址：' + $ipText); continue
        }
        $seenHosts[$hostKey] = $true
        $entries += [pscustomobject]@{ Host = $hostName; Ip = $ipText; Port = $port }
    }

    if ($bad.Count -gt 0) {
        $show = @($bad | Select-Object -First 4)
        $extra = ''
        if ($bad.Count -gt $show.Count) { $extra = ('（另有 ' + ($bad.Count - $show.Count) + ' 条同类问题）') }
        return [pscustomobject]@{
            Ok = $false; Entries = @(); Kind = 'item'
            Err = ('MapFile 条目字段有误（' + $label + '）：' + ($show -join '；') + $extra)
        }
    }
    if ($entries.Count -eq 0) {
        return [pscustomobject]@{ Ok = $false; Entries = @(); Kind = 'empty'; Err = ('MapFile 清单为空：' + $label + '解析出 0 条有效条目') }
    }
    return [pscustomobject]@{ Ok = $true; Entries = $entries; Kind = $label; Err = '' }
}

# 兼容包装：保持既有「返回数组、失败 throw」的调用契约（Invoke-Prepare 用）
function Read-MapFile([string]$path) {
    $r = Read-MapFileEx $path
    if (-not $r.Ok) { throw $r.Err }
    return @($r.Entries)
}

# F13 自测：五种形态（空数组 / 单对象 / 缺字段数组 / 空对象 / hosts 数组）
# 外加缺陷本体（顶层双元素数组）逐条判定。不写 hosts、不起中继、不联网。
function Invoke-SelfTest {
    $script:SelfTestCode = 1
    $dir = Join-Path $env:TEMP ('sd-f13-selftest-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    try { New-Item -ItemType Directory -Path $dir -Force | Out-Null } catch { }
    $cases = @(
        @{ Name = 'empty-array';         Text = '[]';                                                                                                    WantOk = $false; WantCount = 0; Want = '清单为空';              Needs = @() },
        @{ Name = 'single-object';       Text = '{"host":"a.test","ip":"1.1.1.1"}';                                                                      WantOk = $true;  WantCount = 1; Want = '';                      Needs = @() },
        @{ Name = 'array-missing-field'; Text = '[{"host":"a.test"},{"ip":"1.1.1.1"}]';                                                                   WantOk = $false; WantCount = 0; Want = '第 1 条缺少字段 ip';     Needs = @('第 2 条缺少字段 host', 'host', 'ip') },
        @{ Name = 'empty-object';        Text = '{}';                                                                                                    WantOk = $false; WantCount = 0; Want = '清单为空';              Needs = @() },
        @{ Name = 'hosts-array';         Text = '{"hosts":[{"host":"a.test","ip":"1.1.1.1"},{"host":"b.test","ip":"8.8.8.8","port":8443}]}';               WantOk = $true;  WantCount = 2; Want = '';                      Needs = @() },
        @{ Name = 'array-2-hosts';       Text = '[{"host":"a.test","ip":"1.1.1.1"},{"host":"b.test","ip":"8.8.8.8"}]';                                    WantOk = $true;  WantCount = 2; Want = '';                      Needs = @() },
        @{ Name = 'inject-newline-host'; Text = '[{"host":"a.test\n127.0.0.1 evil.test","ip":"1.1.1.1"}]';                                                WantOk = $false; WantCount = 0; Want = '字段 host';             Needs = @() },
        @{ Name = 'inject-crlf-host';    Text = '[{"host":"a.test\r\n127.0.0.1 evil.test","ip":"1.1.1.1"}]';                                              WantOk = $false; WantCount = 0; Want = '字段 host';             Needs = @() },
        @{ Name = 'host-whitespace';     Text = '[{"host":"a.test evil.test","ip":"1.1.1.1"}]';                                                           WantOk = $false; WantCount = 0; Want = '字段 host';             Needs = @() },
        @{ Name = 'host-bad-label';      Text = '[{"host":"-bad.test","ip":"1.1.1.1"}]';                                                                 WantOk = $false; WantCount = 0; Want = '字段 host';             Needs = @() },
        @{ Name = 'host-single-label';   Text = '[{"host":"localhost","ip":"1.1.1.1"}]';                                                                 WantOk = $false; WantCount = 0; Want = '字段 host';             Needs = @() },
        @{ Name = 'host-numeric-tld';    Text = '[{"host":"a.123","ip":"1.1.1.1"}]';                                                                      WantOk = $false; WantCount = 0; Want = '字段 host';             Needs = @() },
        @{ Name = 'duplicate-host';      Text = '[{"host":"A.test","ip":"1.1.1.1"},{"host":"a.TEST","ip":"8.8.8.8"}]';                                     WantOk = $false; WantCount = 0; Want = '重复';                  Needs = @() },
        @{ Name = 'loopback-ip';         Text = '[{"host":"a.test","ip":"127.0.0.1"}]';                                                                  WantOk = $false; WantCount = 0; Want = '公网单播 IPv4';         Needs = @() },
        @{ Name = 'private-ip';          Text = '[{"host":"a.test","ip":"10.0.0.1"}]';                                                                   WantOk = $false; WantCount = 0; Want = '公网单播 IPv4';         Needs = @() },
        @{ Name = 'linklocal-ip';        Text = '[{"host":"a.test","ip":"169.254.1.1"}]';                                                                WantOk = $false; WantCount = 0; Want = '公网单播 IPv4';         Needs = @() },
        @{ Name = 'multicast-ip';        Text = '[{"host":"a.test","ip":"224.0.0.1"}]';                                                                  WantOk = $false; WantCount = 0; Want = '公网单播 IPv4';         Needs = @() },
        @{ Name = 'ipv6-ip';             Text = '[{"host":"a.test","ip":"2001:4860:4860::8888"}]';                                                       WantOk = $false; WantCount = 0; Want = '公网单播 IPv4';         Needs = @() },
        @{ Name = 'noncanonical-ip';     Text = '[{"host":"a.test","ip":"1"}]';                                                                          WantOk = $false; WantCount = 0; Want = '公网单播 IPv4';         Needs = @() }
    )
    $n = 0
    $fail = 0
    foreach ($c in $cases) {
        $n++
        $f = Join-Path $dir ($c.Name + '.json')
        try { [IO.File]::WriteAllText($f, $c.Text, (New-Object Text.UTF8Encoding($false))) } catch { }
        $r = $null
        try { $r = Read-MapFileEx $f }
        catch { $r = [pscustomobject]@{ Ok = $false; Entries = @(); Kind = 'throw'; Err = ('异常：' + (Format-Err $_)) } }
        $ok = $true
        $why = @()
        if ([bool]$r.Ok -ne [bool]$c.WantOk) { $ok = $false; $why += ('Ok=' + $r.Ok + ' 期望 ' + $c.WantOk) }
        if ($r.Ok -and (@($r.Entries).Count -ne [int]$c.WantCount)) { $ok = $false; $why += ('条数=' + @($r.Entries).Count + ' 期望 ' + $c.WantCount) }
        if ($c.Want -and (-not $r.Ok) -and ($r.Err -notlike ('*' + $c.Want + '*'))) { $ok = $false; $why += ('错误文案未含「' + $c.Want + '」') }
        foreach ($need in @($c.Needs)) {
            if (-not $need) { continue }
            if ($r.Err -notlike ('*' + $need + '*')) { $ok = $false; $why += ('错误文案未含「' + $need + '」') }
        }
        if (-not $ok) { $fail++ }
        $verdict = 'PASS'
        if (-not $ok) { $verdict = 'FAIL' }
        if ($r.Ok) { $detail = ('entries=' + @($r.Entries).Count) } else { $detail = ('kind=' + $r.Kind + ' err=' + $r.Err) }
        if ($why.Count -gt 0) { $detail = ($why -join '；') + ' | ' + $detail }
        Write-Output ('SELFTEST ' + $n + ' ' + $c.Name + ' ' + $verdict + ' ' + $detail)
    }
    # 7) content_log 解析：真实日志格式（括号里是「IP:443 / 代理」），按出现次数排序
    $n++
    $ok7 = $true
    $why7 = @()
    $d7 = $null
    try {
        $lf = Join-Path $dir 'content_log.txt'
        $lineA = '[2026-12-11 20:48:04] HTTPS (SteamCache,177) - cache10-hkg1.steamcontent.com (103.28.54.151:443 / 127.0.0.1:7897, host: cache10-hkg1.steamcontent.com): No Connection'
        $lineB = '[2026-12-11 20:48:05] HTTPS (SteamCache,177) - cache11-tyo3.steamcontent.com (103.28.54.152:443 / 127.0.0.1:7897, host: cache11-tyo3.steamcontent.com): No Connection'
        $body = (($lineA + "`r`n") * 3) + $lineB + "`r`n"
        [IO.File]::WriteAllText($lf, $body, (New-Object Text.UTF8Encoding($false)))
        $d7 = Get-CdnHostDiscovery -LogOverride $lf
        if (@($d7.Hosts).Count -eq 0) { $ok7 = $false; $why7 += 'Hosts 为空' }
        elseif ([string]$d7.Hosts[0] -ne 'cache10-hkg1.steamcontent.com') { $ok7 = $false; $why7 += ('Hosts[0]=' + [string]$d7.Hosts[0] + ' 期望 cache10-hkg1（按出现次数）') }
        if ([string]$d7.Proxy -ne '127.0.0.1:7897') { $ok7 = $false; $why7 += ('Proxy=' + [string]$d7.Proxy) }
        $ips7 = @($d7.Ips['cache10-hkg1.steamcontent.com'])
        if ($ips7 -notcontains '103.28.54.151') { $ok7 = $false; $why7 += ('Ips 不含 103.28.54.151（实际 ' + ($ips7 -join '|') + '）') }
        if (@($d7.ProxyHosts) -notcontains 'cache10-hkg1.steamcontent.com') { $ok7 = $false; $why7 += 'ProxyHosts 未记录该主机' }
        if ([string]$d7.Source -ne 'content_log') { $ok7 = $false; $why7 += ('Source=' + [string]$d7.Source) }
    } catch {
        $ok7 = $false; $why7 += ('异常：' + (Format-Err $_))
    }
    if (-not $ok7) { $fail++ }
    $v7 = 'PASS'; if (-not $ok7) { $v7 = 'FAIL' }
    $d7txt = ''
    if ($ok7) { $d7txt = ('hosts=' + (@($d7.Hosts) -join ',') + ' proxy=' + [string]$d7.Proxy) } else { $d7txt = ($why7 -join '；') }
    Write-Output ('SELFTEST ' + $n + ' cdn-log-proxy ' + $v7 + ' ' + $d7txt)

    Write-Output ('SELFTEST_TOTAL=' + $n)
    Write-Output ('SELFTEST_FAIL=' + $fail)
    Write-Output ('SELFTEST_PASS=' + $(if ($fail -eq 0) { 1 } else { 0 }))
    try { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue } catch { }
    if ($fail -eq 0) { $script:SelfTestCode = 0 } else { $script:SelfTestCode = 1 }
}

function Import-SdRelay {
    if (([System.Management.Automation.PSTypeName]'SteamDownloadRelay').Type) { return $true }
    if (-not (Test-Path -LiteralPath $RelayCs)) {
        $script:SdCompileError = 'SteamDownloadRelay.cs 不存在：' + $RelayCs
        return $false
    }
    try {
        Add-Type -Path $RelayCs -ErrorAction Stop
        return $true
    } catch {
        $script:SdCompileError = Format-Err $_
        return $false
    }
}

# MapFile 条目同样要探活：否则把 hosts 指向一个连不通的 IP，玩家看到的是
# TLS 直接 RST，比不加映射更糟（I-7 / F5）
function Test-TcpReachable([string]$Ip, [int]$Port, [int]$TimeoutMs) {
    if (-not $Ip) { return $false }
    if ($TimeoutMs -le 0) { $TimeoutMs = 1200 }
    if ($Port -le 0) { $Port = 443 }
    $client = $null
    try {
        $client = New-Object System.Net.Sockets.TcpClient
        $iar = $client.BeginConnect($Ip, $Port, $null, $null)
        if (-not $iar.AsyncWaitHandle.WaitOne($TimeoutMs, $false)) {
            try { $client.Close() } catch { }
            return $false
        }
        $client.EndConnect($iar)
        try { $client.Close() } catch { }
        return $true
    } catch {
        if ($client) { try { $client.Close() } catch { } }
        return $false
    }
}

# 生成选优结果（不写 hosts、不起进程）
function Invoke-Prepare {
    $r = @{
        ProbeMode = 'handshake'
        Targets = @()
        Ifaces = @()
        Hint = ''
        Ipv6 = 0
        Source = 'fallback'
        Ports = (Get-PlanPorts)
        Config = (Get-ConfigRecord)
        Proxy = ''
        ProxyHosts = @()
    }
    $r.Ifaces = @(Get-SdIfaces)

    if ($MapFile) {
        $mf = Read-MapFileEx $MapFile
        if (-not $mf.Ok) { throw $mf.Err }
        $raw = @($mf.Entries)
        if ($raw.Count -eq 0) { throw 'MapFile 清单为空：解析出 0 条有效条目' }
        $r.ProbeMode = 'mapfile'
        $i = 0
        $unreach = 0
        foreach ($m in $raw) {
            if ($i -ge $MaxHosts) {
                $r.Targets += (New-TargetEntry $m.Host '' ([int]$m.Port) '' 0 0 0 'skip:overflow' 0 '')
            } else {
                $mapIp = '127.0.0.' + ($BaseIndex + $i)
                $state = 'ok'
                if (-not $NoProbe) {
                    if (-not (Test-TcpReachable ([string]$m.Ip) ([int]$m.Port) 1200)) {
                        $state = 'fail:unreachable'
                        $unreach++
                    }
                }
                $r.Targets += (New-TargetEntry $m.Host ([string]$m.Ip) ([int]$m.Port) $mapIp 0 0 0 $state 0 '')
                $i++
            }
        }
        $usable = @($r.Targets | Where-Object { $_.State -eq 'ok' -and $_.Map })
        if ($usable.Count -eq 0 -and $unreach -gt 0) {
            $r.Hint = 'MapFile 里的目标全部不可达（TCP 连接失败）：不写 hosts，下载走直连'
        }
        # MapFile 是显式目标，但代理照样会让它失效，所以仍要探测并报告
        $mfacts = Get-CdnLogFacts (Get-ContentLogPath)
        $r.Proxy = [string]$mfacts.Proxy
        $r.ProxyHosts = @($mfacts.ProxyHosts)
        if ($r.Proxy) {
            $ph = Get-CdnProxyHint $r.Proxy
            if ($r.Hint) { $r.Hint = $r.Hint + '；' + $ph } else { $r.Hint = $ph }
        }
        return $r
    }

    if (-not (Import-SdRelay)) { throw ('编译 SteamDownloadRelay.cs 失败：' + $script:SdCompileError) }

    $disc = Get-CdnHostDiscovery
    $r.Hint = $disc.Hint
    $r.Source = $disc.Source
    $r.Proxy = [string]$disc.Proxy
    $r.ProxyHosts = @($disc.ProxyHosts)
    if (@($disc.Hosts).Count -eq 0) { $r.Hint = '没有可用的 CDN 主机名'; return $r }

    # --- 解析候选 A 记录（DoH；绝不走系统 DNS）---
    $resolved = @()
    foreach ($h in @($disc.Hosts)) {
        $dns = Resolve-DohHosts $h
        $ips = @()
        foreach ($ip in @($dns.A)) { if ($ips -notcontains $ip) { $ips += $ip } }
        if ($disc.Ips.ContainsKey($h)) {
            foreach ($hip in @($disc.Ips[$h])) { if ($ips -notcontains $hip) { $ips += $hip } }
        }
        $ips = @($ips | Select-Object -First 6)
        $url = ''
        if ($ProbeUrl) { $url = $ProbeUrl }
        elseif ($disc.Urls.ContainsKey($h)) { $url = [string]$disc.Urls[$h] }
        $entry = [pscustomobject]@{
            Host = $h; Ips = @($ips); Aaaa = [bool]$dns.Aaaa; DnsErr = [string]$dns.Err
            Count = @($ips).Count; Probe = @(); State = ''; Pick = $null; Url = $url
        }
        $resolved += $entry
    }

    # --- 探测模式 ---
    $anyUrl = $false
    if (-not $NoProbe) {
        foreach ($e in $resolved) { if ($e.Url) { $anyUrl = $true; break } }
    }
    $mode = 'handshake'
    if ($anyUrl) { $mode = 'range' }
    $r.ProbeMode = $mode

    # --- 并行 Range / 握手探测 ---
    $items = New-Object 'System.Collections.Generic.List[SdProbeItem]'
    $itemHost = @{}
    foreach ($e in $resolved) {
        foreach ($ip in @($e.Ips)) {
            $it = New-Object SdProbeItem
            $it.Host = [string]$e.Host
            $it.Ip = [string]$ip
            $it.Port = 443
            if ($mode -eq 'range' -and $e.Url) { $it.Url = [string]$e.Url } else { $it.Url = '' }
            $items.Add($it)
            $itemHost[$items.Count - 1] = [string]$e.Host
        }
    }

    $outcomes = @()
    if ($items.Count -gt 0) {
        $timeout = 8000
        if ($mode -eq 'range') { $timeout = 15000 }
        $outcomes = @([SdProbe]::Batch([SdProbeItem[]]$items.ToArray(), [int]$ProbeBytes, [int]$ProbeRounds, [int]$timeout, 32))
    }

    foreach ($e in $resolved) {
        $cands = @()
        foreach ($o in $outcomes) {
            if ($null -eq $o) { continue }
            if ([string]$o.Host -ne [string]$e.Host) { continue }
            $cands += [pscustomobject]@{
                Ip = [string]$o.Ip; Ok = [bool]$o.Ok; Rtt = [int]$o.RttMs
                Mbps = [double]$o.Mbps; Err = [string]$o.Err; Score = 0.0
            }
        }
        $e.Probe = @($cands)
        if ($e.Count -eq 0) {
            if ($e.Aaaa) { $e.State = 'skip:ipv6-only'; $r.Ipv6 = $r.Ipv6 + 1 }
            else { $e.State = 'skip:no-a-record' }
            continue
        }
        $ok = @($e.Probe | Where-Object { $_.Ok })
        if ($ok.Count -eq 0) { $e.State = 'fail:unreachable'; continue }

        $rtts = @($ok | ForEach-Object { [double]$_.Rtt })
        $mbs  = @($ok | ForEach-Object { [double]$_.Mbps })
        $rmin = ($rtts | Measure-Object -Minimum).Minimum
        $rmax = ($rtts | Measure-Object -Maximum).Maximum
        $mmin = ($mbs | Measure-Object -Minimum).Minimum
        $mmax = ($mbs | Measure-Object -Maximum).Maximum

        foreach ($c in $ok) {
            $rttNorm = 1.0 - (([double]$c.Rtt - [double]$rmin) / [Math]::Max([double]$rmax - [double]$rmin, 1.0))
            if ($mode -eq 'handshake') {
                $c.Score = [Math]::Round($rttNorm, 3)
            } else {
                $mbpsNorm = ([double]$c.Mbps - [double]$mmin) / [Math]::Max([double]$mmax - [double]$mmin, 1e-9)
                $score = 0.7 * $rttNorm + 0.3 * $mbpsNorm
                $c.Score = [Math]::Round($score, 3)
            }
        }

        $best = @($ok |
            Sort-Object -Property @{ Expression = { [double]$_.Score }; Descending = $true },
                                 @{ Expression = { [int]$_.Rtt }; Descending = $false },
                                 @{ Expression = { [string]$_.Ip }; Descending = $false } |
            Select-Object -First 1)
        if ($best.Count -eq 0) { $e.State = 'fail:unreachable'; continue }
        $e.Pick = $best[0]
        $e.State = 'ok'
    }

    # --- 分配 127.0.0.10+N：ok 按 score 降序，失败/跳过条目排在后面 ---
    $okEntries = @($resolved | Where-Object { $_.State -eq 'ok' } |
        Sort-Object -Property @{ Expression = { [double]$_.Pick.Score }; Descending = $true },
                             @{ Expression = { [string]$_.Host }; Descending = $false })
    $badEntries = @($resolved | Where-Object { $_.State -ne 'ok' })

    $i = 0
    foreach ($e in $okEntries) {
        if ($i -ge $MaxHosts) {
            $r.Targets += (New-TargetEntry $e.Host ([string]$e.Pick.Ip) 443 '' ([int]$e.Pick.Rtt) ([double]$e.Pick.Mbps) ([double]$e.Pick.Score) 'skip:overflow' ([int]$e.Count) ([string]$e.Url))
        } else {
            $mapIp = '127.0.0.' + ($BaseIndex + $i)
            $r.Targets += (New-TargetEntry $e.Host ([string]$e.Pick.Ip) 443 $mapIp ([int]$e.Pick.Rtt) ([double]$e.Pick.Mbps) ([double]$e.Pick.Score) 'ok' ([int]$e.Count) ([string]$e.Url))
            $i++
        }
    }
    foreach ($e in $badEntries) {
        $r.Targets += (New-TargetEntry $e.Host '' 443 '' 0 0 0 ([string]$e.State) ([int]$e.Count) ([string]$e.Url))
    }

    if (@($r.Targets | Where-Object { $_.State -eq 'ok' }).Count -eq 0) {
        $r.Hint = '候选 CDN 全部不可达，已跳过 hosts 写入（下载走直连）'
    }
    return $r
}

# ==================== config.vdf 解除限速 / 还原 ====================

function Invoke-UnthrottleConfig {
    $rec = Get-ConfigRecord
    if (-not $IsWindowsHost) { $rec.Action = 'skipped:non-windows'; return $rec }
    $steam = Get-SteamPath
    if (-not $steam) { $rec.Action = 'skipped:steam-not-found'; return $rec }
    $vdf = Join-Path $steam 'config\config.vdf'
    $rec.Path = $vdf
    if (-not (Test-Path -LiteralPath $vdf)) { $rec.Action = 'skipped:no-config'; return $rec }
    if (Get-Process -Name steam -ErrorAction SilentlyContinue) { $rec.Action = 'skipped:steam-running'; return $rec }

    $info = Read-TextFileInfo $vdf
    if (-not $info.Ok) { $rec.Action = 'skipped:read-error'; return $rec }
    $pattern = '("DownloadThrottleKbps"\s*)"[^"]*"'
    if (-not [regex]::IsMatch($info.Text, $pattern)) { $rec.Action = 'untouched'; return $rec }

    $newText = [regex]::Replace($info.Text, $pattern, '$1"0"')
    if ($newText -ceq $info.Text) { $rec.Action = 'untouched'; return $rec }
    if ($DryRun) { $rec.Action = 'untouched'; return $rec }

    $origLen = 0
    try { $origLen = [long](Get-Item -LiteralPath $vdf -Force).Length } catch { }
    $bak = Save-FileBackup $vdf 'config.vdf.bak.'
    try {
        [IO.File]::WriteAllText($vdf, $newText, $info.Enc)
    } catch {
        $rec.Action = 'skipped:write-error'
        return $rec
    }

    $chk = Read-TextFileInfo $vdf
    $ok = $false
    if ($chk.Ok) {
        $m = [regex]::Match($chk.Text, '"DownloadThrottleKbps"\s*"([^"]*)"')
        $newLen = 0
        try { $newLen = [long](Get-Item -LiteralPath $vdf -Force).Length } catch { }
        if ($m.Success -and $m.Groups[1].Value -eq '0' -and [Math]::Abs($newLen - $origLen) -le 64) { $ok = $true }
    }
    if (-not $ok) {
        # 回读失败就还原备份，避免把 config.vdf 写坏
        if ($bak -and (Test-Path -LiteralPath $bak)) { try { Copy-Item -LiteralPath $bak -Destination $vdf -Force } catch { } }
        $rec.Action = 'skipped:verify-error'
        return $rec
    }

    $rec.Action = 'throttled-cleared'
    $rec.Backup = $bak
    $rec.Sha256 = Get-Sha256 $bak
    return $rec
}

# ==================== 提权 ====================

function Get-QuotedArg([string]$s) {
    return ('"' + ([string]$s).Replace('"', '\"') + '"')
}

function Test-NeedElevation([string]$act) {
    if ($DryRun -or $NoElevate -or $AsChild -or (-not $IsWindowsHost)) { return $false }
    if ($IsAdmin) { return $false }
    if ($act -eq 'disable') {
        if ((Test-RelayAlive) -or ((Get-CurrentHostsStateValue) -ne 0)) { return $true }
        return $false
    }
    if ($NoHosts) { return $false }
    if (-not [string]::Equals($HostsFile, $SystemHosts, [StringComparison]::OrdinalIgnoreCase)) { return $false }
    return $true
}

function Test-EnableNoop {
    if ($NoHosts) { return $false }
    if (-not (Test-RelayAlive)) { return $false }
    $st = Read-StateFile
    if (-not $st) { return $false }
    $targets = @($st.hosts | Where-Object { $_ -and ([string]$_.state -eq 'ok') -and $_.map })
    if ($targets.Count -eq 0) { return $false }
    $expect = @(Get-BlockLinesFromTargets $targets)
    if ($expect.Count -eq 0) { return $false }
    $info = Read-TextFileInfo $HostsFile
    if (-not $info.Ok) { return $false }
    $hs = Get-HostsStateFor -Text $info.Text -Expected $expect
    if ($hs.State -ne 1) { return $false }
    # 不是「有任意监听就复用」，而是实测绑定集合必须与 state 的期望逐项相等。
    # 少一个端口（如 443 缺失但仍有 80）或混入额外地址都不能当作已完全启用。
    $ports = @()
    foreach ($p in @($st.listen_ports)) {
        if ($null -eq $p) { continue }
        $pi = 0
        if ([int]::TryParse([string]$p, [ref]$pi) -and $pi -ge 1 -and $pi -le 65535) { $ports += $pi }
    }
    if ($ports.Count -eq 0) { $ports = @(Get-PlanPorts) }
    $desired = @(Get-DesiredListenerKeys ([pscustomobject]@{ Targets = $targets; Ports = $ports }))
    if ($desired.Count -eq 0) { return $false }
    $actual = @()
    foreach ($c in @(Get-SdListeners)) {
        if ($c) { $actual += (([string]$c.LocalAddress) + ':' + [string]([int]$c.LocalPort)) }
    }
    return (Compare-KeySets $actual $desired)
}

# 返回 @{ Handled; Code; Lines }
function Invoke-SelfElevate([string]$act) {
    $rf = Join-Path ([IO.Path]::GetTempPath()) ('sd-' + $act + '-' + [guid]::NewGuid().ToString('N') + '.txt')
    $pargs = @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden',
        '-File', (Get-QuotedArg $PSCommandPath),
        '-Action', $act, '-AsChild', '-NoElevate',
        '-ResultFile', (Get-QuotedArg $rf),
        '-StateDir', (Get-QuotedArg $StateDir),
        '-LogDir', (Get-QuotedArg $LogDir),
        '-HostsFile', (Get-QuotedArg $HostsFile),
        '-ListenPort', [string]$ListenPort,
        '-MaxConns', [string]$MaxConns,
        '-IdleSec', [string]$IdleSec,
        '-MaxHosts', [string]$MaxHosts,
        '-BaseIndex', [string]$BaseIndex,
        '-ProbeBytes', [string]$ProbeBytes,
        '-ProbeRounds', [string]$ProbeRounds
    )
    if ($MapFile)    { $pargs += @('-MapFile', (Get-QuotedArg $MapFile)) }
    if ($Hosts)      { $pargs += @('-Hosts', (Get-QuotedArg $Hosts)) }
    if ($ContentLog) { $pargs += @('-ContentLog', (Get-QuotedArg $ContentLog)) }
    if ($ProbeUrl)   { $pargs += @('-ProbeUrl', (Get-QuotedArg $ProbeUrl)) }
    if ($NoProbe)    { $pargs += '-NoProbe' }
    if ($NoHosts)    { $pargs += '-NoHosts' }
    if ($Unthrottle) { $pargs += '-Unthrottle' }

    $proc = $null
    try {
        # S2 / spec v1.1 C12：脚本侧同样有 120s 上限，用户不点 UAC 时不能永久挂住
        $proc = Start-Process -FilePath 'powershell.exe' -ArgumentList $pargs -Verb RunAs -WindowStyle Hidden -PassThru -ErrorAction Stop
        if ($proc -and -not $proc.WaitForExit(120000)) {
            try { $proc.Kill() } catch { }
            $ctx = New-SdContext $act
            $ctx.DryRun = 0
            $ctx.Err = '提权子进程超时（120s）：操作未完成，可能卡在 UAC 确认'
            $lines = @(Format-SdContextLines $ctx)
            return @{ Handled = $true; Code = 1; Lines = $lines }
        }
    } catch {
        $ex = $_.Exception
        $code = 0
        if ($ex -is [System.ComponentModel.Win32Exception]) { $code = $ex.NativeErrorCode }
        if ($code -eq 0 -and $ex.InnerException -is [System.ComponentModel.Win32Exception]) { $code = $ex.InnerException.NativeErrorCode }
        $ctx = New-SdContext $act
        $ctx.DryRun = 0
        if ($code -eq 1223) { $ctx.Err = 'UAC 授权被取消（1223）：写入 hosts 需要管理员权限' }
        elseif ($code -eq 740) { $ctx.Err = 'UAC 无法弹出（740）：当前不在交互桌面' }
        else { $ctx.Err = '提权失败：' + (Format-Err $ex) }
        $lines = @(Format-SdContextLines $ctx)
        return @{ Handled = $true; Code = 1; Lines = $lines }
    }

    $childCode = 0
    try { if ($proc) { $childCode = [int]$proc.ExitCode } } catch { $childCode = 0 }

    if (Test-Path -LiteralPath $rf) {
        $txt = ''
        try { $txt = [IO.File]::ReadAllText($rf, [Text.Encoding]::UTF8) } catch { }
        Remove-Item -LiteralPath $rf -Force -ErrorAction SilentlyContinue
        $lines = @()
        foreach ($line in ($txt -split "`r?`n")) {
            if ($line -match '^[A-Z][A-Z0-9_]*=') { $lines += $line }
        }
        if ($lines.Count -gt 0) { return @{ Handled = $true; Code = $childCode; Lines = $lines } }
    }

    # 子进程没回传结果：直接看实际状态兜底
    $ctx = New-SdContext $act
    $ctx.Err = '提权子进程没有返回结果（可能被 UAC 或安全软件拦截）'
    if ($act -eq 'enable' -and (Test-RelayAlive)) {
        $ctx.Enabled = 1
        $ctx.Pid = Get-RelayPid
        $ctx.Listeners = @(Get-SdListeners).Count
        $ctx.Ports = Get-PortsCsv @(Get-SdListeners)
        $ctx.Err = ''
    }
    $lines = @(Format-SdContextLines $ctx)
    $code2 = 1
    if ($act -eq 'disable' -and (-not (Test-RelayAlive)) -and ((Get-CurrentHostsStateValue) -eq 0)) { $code2 = 0; $ctx.Code = 'ok'; $lines = @(Format-SdContextLines $ctx) }
    return @{ Handled = $true; Code = $code2; Lines = $lines }
}

function Format-SdContextLines($ctx) {
    $saved = $script:OutLines
    $script:OutLines = New-Object 'System.Collections.Generic.List[string]'
    Write-SdContext $ctx
    $arr = @($script:OutLines.ToArray())
    $script:OutLines = $saved
    return $arr
}

# ==================== 状态采集 ====================

function Add-RuntimeFields($ctx) {
    $relayPid = Get-RelayPid
    $listeners = @(Get-SdListeners)
    $counters = Read-Counters
    $ctx.Pid = $relayPid
    $ctx.Listeners = $listeners.Count
    $ctx.Ports = Get-PortsCsv $listeners
    $ctx.Enabled = 0
    if ($relayPid -gt 0 -and $listeners.Count -gt 0) { $ctx.Enabled = 1 }
    $ctx.Conns = [int]$counters.Conns
    $ctx.BytesIn = [long]$counters.BytesIn
    $ctx.BytesOut = [long]$counters.BytesOut

    $parts = @()
    foreach ($e in @($counters.Egress)) {
        if ($null -eq $e) { continue }
        $nm = ([string]$e.name) -replace '[=,]', '_'
        $parts += ($nm + '=' + [string]([int]$e.count))
    }
    $ctx.Egress = ($parts -join ',')

    $st = Read-StateFile
    if ($st) {
        foreach ($h in @($st.hosts)) { if ($h -and ([string]$h.state -eq 'ok')) { $ctx.Targets = $ctx.Targets + 1 } }
        $ctx.ProbeMode = [string]$st.probe_mode
        $ifCount = @($st.ifaces).Count
        $ctx.Ifaces = $ifCount
        $names = @()
        foreach ($f in @($st.ifaces)) { if ($f) { $names += ([string]$f.name).Replace(',', ';') } }
        $ctx.IfaceNames = ($names -join ',')
        if ($st.config -and $st.config.action) { $ctx.Config = [string]$st.config.action }
        # state 齐备：文件能解析且带 version/hosts/listen_ports 关键字段
        if ([int]$st.version -ge 1 -and $null -ne $st.hosts -and $null -ne $st.listen_ports) { $ctx.StateOk = 1 }
    } else {
        $live = @(Get-SdIfaces)
        $ctx.Ifaces = $live.Count
        $names = @()
        foreach ($f in $live) { $names += ([string]$f.Name).Replace(',', ';') }
        $ctx.IfaceNames = ($names -join ',')
        $ctx.ProbeMode = 'handshake'
    }
    return $ctx
}

function Add-HostsFields($ctx, $expectedLines) {
    $info = Read-TextFileInfo $HostsFile
    if (-not $info.Ok) {
        $ctx.HostsErr = '读取 hosts 失败：' + $info.Err
        $ctx.HostsState = 0
        return $ctx
    }
    $hs = Get-HostsStateFor -Text $info.Text -Expected $expectedLines
    $ctx.HostsState = [int]$hs.State
    $ctx.Mapped = [int]$hs.Mapped
    return $ctx
}

# 把 CDN 发现结果（来源 / 代理）写回 ctx。代理提示只加一次。
function Set-DlDiscoveryFields {
    param($Ctx, $Disc)
    if ($null -eq $Disc) { return $Ctx }
    $Ctx.HostSource = [string]$Disc.Source
    $Ctx.Proxy = [string]$Disc.Proxy
    $names = @()
    foreach ($h in @($Disc.ProxyHosts)) {
        if ($h -and $names.Count -lt 5) { $names += [string]$h }
    }
    $Ctx.ProxyHosts = ($names -join ',')
    $ph = Get-CdnProxyHint ([string]$Disc.Proxy)
    if ($ph) {
        if ($Ctx.Hint -and $Ctx.Hint -notlike ('*' + $ph + '*')) { $Ctx.Hint = $Ctx.Hint + '；' + $ph }
        elseif (-not $Ctx.Hint) { $Ctx.Hint = $ph }
    }
    return $Ctx
}

# ==================== 动作：status ====================

function Invoke-Status {
    $ctx = New-SdContext 'status'
    if ($DryRun) { $ctx.DryRun = 1 }
    $st = Read-StateFile
    $expected = $null
    if ($st) {
        $targets = @($st.hosts | Where-Object { $_ -and ([string]$_.state -eq 'ok') -and $_.map })
        $expected = @(Get-BlockLinesFromTargets $targets)
        if ($expected.Count -eq 0) { $expected = @() }
    }
    Add-RuntimeFields $ctx | Out-Null
    Add-HostsFields $ctx $expected | Out-Null

    if ($ctx.Enabled -eq 1 -and ($NoHosts -or $ctx.HostsState -eq 1)) { $ctx.Code = 'ok' }
    elseif ($ctx.Enabled -eq 1 -or $ctx.HostsState -ne 0) { $ctx.Code = 'partial' }
    else { $ctx.Code = 'error' }

    if ($ctx.Enabled -eq 1 -and $ctx.HostsState -eq 1) {
        $ctx.Hint = '下载通道生效需彻底退出 Steam 再启动（托盘右键退出）'
    }

    # 每次 status 都读一遍真实 content_log：既报代理（走代理时 hosts 无效），
    # 也在没有 state 时把「Steam 现在真正在用的前 3 个主机」列出来。
    $disc = Get-CdnHostDiscovery
    Set-DlDiscoveryFields $ctx $disc | Out-Null
    if (@($ctx.HostFields).Count -eq 0) {
        $i = 0
        foreach ($h in @($disc.Hosts)) {
            if ($i -ge 3) { break }
            $i++
            $ctx.HostFields += ,@(('DL_HOST_' + $i), [string]$h)
        }
    }

    $script:ExitCode = 0
    return $ctx
}

# ==================== 动作：select ====================

# 把选优结果的元信息写进 ctx（必须在 Add-RuntimeFields 之后调用，
# 否则会被状态文件里的旧值覆盖）
function Set-SelectionFields {
    param($Ctx, $Prep, [int]$OkCount)
    $Ctx.ProbeMode = [string]$Prep.ProbeMode
    $Ctx.Ifaces = @($Prep.Ifaces).Count
    $names = @()
    foreach ($f in @($Prep.Ifaces)) { $names += ([string]$f.Name).Replace(',', ';') }
    $Ctx.IfaceNames = ($names -join ',')
    $Ctx.Targets = $OkCount
    $Ctx.Ipv6 = [int]$Prep.Ipv6
    if ($Prep.Hint) { $Ctx.Hint = [string]$Prep.Hint }
    Set-DlDiscoveryFields $Ctx @{ Source = [string]$Prep.Source; Proxy = [string]$Prep.Proxy; ProxyHosts = @($Prep.ProxyHosts) } | Out-Null
    return $Ctx
}

# 逐主机字段（DL_HOST_n / DL_HOST_n_IP / _MAP / _RTT / _MBPS / _SCORE / _STATE / _CANDS）
function Add-DlHostFields {
    param($Ctx, $Targets)
    $n = 0
    foreach ($t in @($Targets)) {
        if ($null -eq $t) { continue }
        if ($n -ge $MaxHosts) { break }
        $n++
        $Ctx.HostFields += ,@(('DL_HOST_' + $n), [string]$t.Host)
        $Ctx.HostFields += ,@(('DL_HOST_' + $n + '_IP'), [string]$t.Ip)
        $Ctx.HostFields += ,@(('DL_HOST_' + $n + '_MAP'), [string]$t.Map)
        $Ctx.HostFields += ,@(('DL_HOST_' + $n + '_RTT'), [string]([int]$t.Rtt))
        $Ctx.HostFields += ,@(('DL_HOST_' + $n + '_MBPS'), (Format-Num ([double]$t.Mbps) '0.00'))
        $Ctx.HostFields += ,@(('DL_HOST_' + $n + '_SCORE'), (Format-Num ([double]$t.Score) '0.000'))
        $Ctx.HostFields += ,@(('DL_HOST_' + $n + '_STATE'), [string]$t.State)
        $Ctx.HostFields += ,@(('DL_HOST_' + $n + '_CANDS'), [string]([int]$t.Cands))
    }
    return $Ctx
}

function Invoke-Select {
    $ctx = New-SdContext 'select'
    if ($DryRun) { $ctx.DryRun = 1 }
    Write-SdLog ('select begin hosts=' + $Hosts + ' mapfile=' + $MapFile)

    $prep = Invoke-Prepare
    $prep.Config = Get-ConfigRecord
    $okCount = @($prep.Targets | Where-Object { $_.State -eq 'ok' }).Count

    if (-not $DryRun) { [void](Write-StateFile $prep) }

    if (-not $DryRun -and (Test-RelayAlive)) {
        Write-SdLog 'select restarting relay to load new table'
        [void](Stop-SdRelay)
        [void](Start-SdRelay $prep)
        [void](Wait-SdRelay 1)
    }

    Add-RuntimeFields $ctx | Out-Null
    $st = Read-StateFile
    if ($st) {
        $targets = @($st.hosts | Where-Object { $_ -and ([string]$_.state -eq 'ok') -and $_.map })
        $expected = @(Get-BlockLinesFromTargets $targets)
        Add-HostsFields $ctx $expected | Out-Null
    } else {
        Add-HostsFields $ctx $null | Out-Null
    }
    Set-SelectionFields $ctx $prep $okCount | Out-Null

    $n = 0
    foreach ($t in @($prep.Targets)) {
        if ($n -ge $MaxHosts) { break }
        $n++
        $ctx.HostFields += ,@(('DL_HOST_' + $n), [string]$t.Host)
        $ctx.HostFields += ,@(('DL_HOST_' + $n + '_IP'), [string]$t.Ip)
        $ctx.HostFields += ,@(('DL_HOST_' + $n + '_MAP'), [string]$t.Map)
        $ctx.HostFields += ,@(('DL_HOST_' + $n + '_RTT'), [string]([int]$t.Rtt))
        $ctx.HostFields += ,@(('DL_HOST_' + $n + '_MBPS'), (Format-Num ([double]$t.Mbps) '0.00'))
        $ctx.HostFields += ,@(('DL_HOST_' + $n + '_SCORE'), (Format-Num ([double]$t.Score) '0.000'))
        $ctx.HostFields += ,@(('DL_HOST_' + $n + '_STATE'), [string]$t.State)
        $ctx.HostFields += ,@(('DL_HOST_' + $n + '_CANDS'), [string]([int]$t.Cands))
    }

    if ($okCount -gt 0) { $ctx.Code = 'ok' } else { $ctx.Code = 'error' }
    $script:ExitCode = 0
    return $ctx
}

# F14：需要兄弟段断言的动作先过这道门。加载失败必须失败退出（而不是静默跳过），
# 否则 hosts 写下去也没人验证社区/CM 段没被动过。
function Assert-HostsUtil {
    if (-not $script:HostsUtilOk) { throw ([string]$script:HostsUtilErr) }
}

# F9：enable 失败时的完整回滚。停中继 → 删临时计划 → 删 state（容忍不存在，
# 但绝不删 StateDir 整个目录）→ 清自己的 hosts 段 → DL_ENABLED=0 / exit 1。
function Invoke-DlRollback {
    param($Ctx, [string]$Reason)
    Write-SdLog ('enable rollback: ' + $Reason)
    $problems = New-Object 'System.Collections.Generic.List[string]'
    $hostsProblem = $false
    try {
        $stopRes = Stop-SdRelay
        if ($stopRes -and [int]$stopRes.Listening -gt 0) {
            $problems.Add('中继仍有 ' + [int]$stopRes.Listening + ' 个监听')
            $hostsProblem = $false
        }
    } catch { $problems.Add('停止中继失败：' + (Format-Err $_)) }
    if ($script:PlanPath) {
        try {
            if (Test-Path -LiteralPath $script:PlanPath) { Remove-Item -LiteralPath $script:PlanPath -Force -ErrorAction Stop }
            $script:PlanPath = ''
        } catch { $problems.Add('删除临时计划失败：' + (Format-Err $_)) }
    }
    try {
        if (Test-Path -LiteralPath $StatePath) { Remove-Item -LiteralPath $StatePath -Force -ErrorAction Stop }
    } catch { $problems.Add('删除 state 失败：' + (Format-Err $_)) }
    if (Test-Path -LiteralPath $StatePath) { if (-not ($problems | Where-Object { $_ -like '删除 state 失败*' })) { $problems.Add('state 文件仍存在：' + $StatePath) } }

    # 回滚不能吞掉 hosts 清理失败；只有重新读取并确认我方下载段已消失，才允许报 HostsState=0。
    $hostsErr = ''
    try {
        $wr = Set-DownloadHostsBlock -Off -ReclaimSeparator
        if (-not $wr.Ok) { $hostsErr = [string]$wr.Err; if (-not $hostsErr) { $hostsErr = '清理 hosts 失败' } }
        elseif ($wr.VerifyErr) { $hostsErr = [string]$wr.VerifyErr }
    } catch { $hostsErr = '清理 hosts 异常：' + (Format-Err $_) }
    $after = Read-TextFileInfo $HostsFile
    $actualHostsState = 2
    if ($after.Ok) {
        $ah = Get-HostsStateFor -Text $after.Text -Expected @()
        $actualHostsState = [int]$ah.State
        if ($actualHostsState -ne 0) {
            $hostsProblem = $true
            if (-not $hostsErr) { $hostsErr = '回滚后下载 hosts 段仍在（state=' + $actualHostsState + '）' }
        }
    } else {
        $hostsProblem = $true
        if (-not $hostsErr) { $hostsErr = '回滚后无法回读 hosts：' + [string]$after.Err }
    }
    if ($hostsErr) {
        $problems.Add($hostsErr)
        $Ctx.HostsErr = $hostsErr
    }
    # hosts-meta-download 只在我方段已确实移除后清理；清理失败要上报告警，不能留下假“全清”状态。
    $metaPath = Join-Path $StateDir 'hosts-meta-download.json'
    if ($actualHostsState -eq 0 -and (Test-Path -LiteralPath $metaPath)) {
        try {
            Remove-Item -LiteralPath $metaPath -Force -ErrorAction Stop
            if (Test-Path -LiteralPath $metaPath) { throw '文件仍存在' }
        } catch {
            $mErr = '清理 hosts-meta-download.json 失败：' + (Format-Err $_)
            $problems.Add($mErr); $Ctx.HostsErr = $mErr
        }
    }

    Add-RuntimeFields $Ctx | Out-Null
    Add-HostsFields $Ctx @() | Out-Null
    if (-not $after.Ok) {
        # Add-HostsFields 读失败时会把数值写成 0；回滚场景用非零表示“无法确认已清理”。
        $Ctx.HostsState = 2
    }
    $Ctx.Rollback = 1
    $Ctx.Code = 'error'
    $Ctx.StateOk = 0
    $Ctx.Err = $Reason
    if ($problems.Count -gt 0) {
        $Ctx.Err = $Reason + '；回滚未完成：' + (@($problems.ToArray()) -join '；')
        $Ctx.Hint = '下载通道未生效，回滚清理未完成：请查看错误，并以管理员身份重试 Steam 一键修复'
    } else {
        $Ctx.Hint = '下载通道未生效：已回滚（未留中继、未写 hosts、state 已清）'
    }
    $script:ExitCode = 1
    return $Ctx
}

# ==================== 动作：enable ====================

function Invoke-Enable {
    $ctx = New-SdContext 'enable'
    if ($DryRun) { $ctx.DryRun = 1 }
    if (-not $DryRun) { Assert-HostsUtil }
    if (-not $IsWindowsHost) {
        $ctx.Code = 'error'; $ctx.Err = '仅支持 Windows'
        $script:ExitCode = 1
        return $ctx
    }

    # H6：已完全就绪时直接返回结果，不写 hosts、不重启中继、不提权
    if (-not $DryRun -and -not $Unthrottle -and -not $MapFile -and (Test-EnableNoop)) {
        Write-SdLog 'enable noop (already enabled)'
        $st0 = Read-StateFile
        $targets0 = @($st0.hosts | Where-Object { $_ -and ([string]$_.state -eq 'ok') -and $_.map })
        $expected0 = @(Get-BlockLinesFromTargets $targets0)
        Add-RuntimeFields $ctx | Out-Null
        Add-HostsFields $ctx $expected0 | Out-Null
        $ctx.Code = 'ok'
        $ctx.Hint = '下载通道生效需彻底退出 Steam 再启动（托盘右键退出）'
        $script:ExitCode = 0
        return $ctx
    }

    if (Test-NeedElevation 'enable') {
        Write-SdLog 'enable needs elevation'
        $r = Invoke-SelfElevate 'enable'
        foreach ($l in @($r.Lines)) { Write-Output $l }
        exit ([int]$r.Code)
    }

    Write-SdLog 'enable begin'
    $prep = Invoke-Prepare
    $prep.Config = Get-ConfigRecord
    if ($Unthrottle) {
        $prep.Config = Invoke-UnthrottleConfig
        Write-SdLog ('unthrottle: ' + [string]$prep.Config.Action)
    }
    $okTargets = @($prep.Targets | Where-Object { $_.State -eq 'ok' -and $_.Map })
    $portList = @($prep.Ports)
    $desiredKeys = @(Get-DesiredListenerKeys $prep)

    # --- DryRun：只给计划，不起进程、不写文件（F4）---
    if ($DryRun) {
        Add-RuntimeFields $ctx | Out-Null
        Set-SelectionFields $ctx $prep $okTargets.Count | Out-Null
        Add-DlHostFields $ctx $prep.Targets | Out-Null
        $ctx.Config = [string]$prep.Config.Action
        if ($prep.Config.Path) { $ctx.ConfigPath = [string]$prep.Config.Path }
        $planned = $okTargets.Count * $portList.Count
        $ctx.Hint = ('DryRun 计划监听 ' + $planned + ' 个（' + $okTargets.Count + ' 个 CDN 主机），未启动中继')
        if ($okTargets.Count -gt 0) { $ctx.Code = 'ok'; $script:ExitCode = 0 }
        else { $ctx.Code = 'error'; $script:ExitCode = 1 }
        return $ctx
    }

    if ($okTargets.Count -eq 0) {
        Add-RuntimeFields $ctx | Out-Null
        Set-SelectionFields $ctx $prep 0 | Out-Null
        $ctx.Config = [string]$prep.Config.Action
        if ($prep.Config.Path) { $ctx.ConfigPath = [string]$prep.Config.Path }
        if ($prep.Hint) { $ctx.Err = [string]$prep.Hint }
        else { $ctx.Err = '候选 CDN 全部不可达，已跳过 hosts 写入（下载走直连）' }
        $ctx.Hint = '目标不可达：未写 hosts，下载走直连'
        $ctx.Code = 'error'
        $script:ExitCode = 1
        return $ctx
    }

    # --- 1) 目标表变了先停旧中继 ---
    $alive = Test-RelayAlive
    if ($alive) {
        $cur = @(Get-CounterListenerKeys)
        if (-not (Compare-KeySets $cur $desiredKeys)) {
            Write-SdLog 'enable stopping stale relay (targets changed)'
            [void](Stop-SdRelay)
            $alive = $false
        }
    }

    # --- 2) 中继先起（读临时计划），随后才写 state ---
    if (-not $alive) {
        if (-not (Start-SdRelay $prep)) {
            return (Invoke-DlRollback $ctx '中继进程启动失败（见 DL_LOG）')
        }
    }

    # --- 3) 实测绑定（以 OS 监听为准，绝不按配置推算）---
    $maps = @()
    foreach ($t in $okTargets) { $maps += [string]$t.Map }
    $bound = @(Wait-SdBound -Maps $maps -Ports $portList -Desired $desiredKeys -TimeoutSec 30)
    if ($script:RelayPid -le 0) {
        return (Invoke-DlRollback $ctx ('中继未写出 PID（StateDir 不可写？）：' + $PidPath))
    }
    $missing = @($desiredKeys | Where-Object { $bound -notcontains $_ })
    if ($missing.Count -gt 0) {
        return (Invoke-DlRollback $ctx ('监听数不符：期望 ' + $desiredKeys.Count + ' 个，实绑 ' + $bound.Count + ' 个，缺 ' + (($missing | Select-Object -First 4) -join ',')))
    }

    # --- 4) 写 state 并回读校验（state 齐备）---
    $stateOk = $false
    if (Write-StateFile $prep) {
        $back = Read-StateFile
        if ($back -and [int]$back.version -ge 1) {
            $okBack = @($back.hosts | Where-Object { $_ -and $_.map -and ([string]$_.state -eq 'ok') })
            if ($okBack.Count -eq $okTargets.Count) { $stateOk = $true }
        }
    }
    if (-not $stateOk) {
        return (Invoke-DlRollback $ctx ('状态文件写入或回读失败：' + $StatePath))
    }

    # --- 5) 写 hosts：只映射实际绑定成功的回环地址 ---
    $liveMaps = @{}
    foreach ($k in $bound) { $liveMaps[([string]$k).Split(':')[0]] = $true }
    $expectLines = @()
    foreach ($t in $okTargets) {
        if ($liveMaps.ContainsKey([string]$t.Map)) { $expectLines += ([string]$t.Map + ' ' + [string]$t.Host) }
    }
    $hostsBefore = ''
    $hi = Read-TextFileInfo $HostsFile
    if ($hi.Ok) { $hostsBefore = [string]$hi.Text }

    $wr = Set-DownloadHostsBlock -Lines $expectLines
    if (-not $wr.Ok) { return (Invoke-DlRollback $ctx ('hosts 写入失败：' + [string]$wr.Err)) }

    # --- 6) 后置校验：本段就位 + 兄弟段字节不变 ---
    $hiAfter = Read-TextFileInfo $HostsFile
    $hostsText = ''
    if ($hiAfter.Ok) { $hostsText = [string]$hiAfter.Text }
    $hs = Get-HostsStateFor -Text $hostsText -Expected $expectLines
    if ([int]$hs.State -ne 1) {
        return (Invoke-DlRollback $ctx ('hosts 后置校验失败：下载段未就位（state=' + [int]$hs.State + '）'))
    }
    # F30/F38：hosts 原本非空 ⇒ 追加段时补了一个分隔换行；state + hosts-meta 供 disable 逐字节还原
    $hostsBaseForMeta = $hostsBefore
    if ($hostsBaseForMeta -and $hostsBaseForMeta.IndexOf($BeginMark, [StringComparison]::Ordinal) -ge 0) {
        $hostsBaseForMeta = Get-TextWithoutDownloadBlock $hostsBaseForMeta (Get-NewlineFor $hostsBaseForMeta)
    }
    Update-StateHostsSep ([int]($hostsBaseForMeta.Length -gt 0)) $hostsBaseForMeta

    if (Test-Path -LiteralPath $script:HostsUtilPath) {
        $sib = Test-HostsSiblingUnchanged -Before $hostsBefore -After $hostsText -SelfKind 'download'
        if (-not $sib.Ok) { return (Invoke-DlRollback $ctx ([string]$sib.Err)) }
    }

    # --- 7) 汇总：监听/段/state 三者都已核实 ---
    Add-RuntimeFields $ctx | Out-Null
    Set-SelectionFields $ctx $prep $okTargets.Count | Out-Null
    Add-DlHostFields $ctx $prep.Targets | Out-Null
    $ctx.Config = [string]$prep.Config.Action
    if ($prep.Config.Path) { $ctx.ConfigPath = [string]$prep.Config.Path }
    $ctx.Listeners = $bound.Count
    $ctx.Ports = ((@($portList) | Sort-Object -Descending) -join ',')
    $ctx.HostsState = 1
    $ctx.Mapped = $okTargets.Count
    $ctx.StateOk = 1
    $ctx.Enabled = 1
    $ctx.Err = ''
    $ctx.Code = 'ok'
    $ctx.Hint = '下载通道生效需彻底退出 Steam 再启动（托盘右键退出）'
    $script:ExitCode = 0
    if ($script:PlanPath) {
        try { Remove-Item -LiteralPath $script:PlanPath -Force -ErrorAction SilentlyContinue } catch { }
        $script:PlanPath = ''
    }
    Write-SdLog ('enable end code=ok enabled=1 hosts=1 listeners=' + $bound.Count)
    return $ctx
}
# ==================== 动作：disable ====================

function Invoke-Disable {
    $ctx = New-SdContext 'disable'
    if ($DryRun) { $ctx.DryRun = 1 }
    if (-not $DryRun) { Assert-HostsUtil }
    if ((Test-NeedElevation 'disable') -and (-not $DryRun)) {
        Write-SdLog 'disable needs elevation'
        $r = Invoke-SelfElevate 'disable'
        foreach ($l in @($r.Lines)) { Write-Output $l }
        exit ([int]$r.Code)
    }

    Write-SdLog 'disable begin'
    $hostsBeforeOff = ''
    if (-not $DryRun) {
        $stop = Stop-SdRelay
        if ($script:PlanPath) {
            try { Remove-Item -LiteralPath $script:PlanPath -Force -ErrorAction SilentlyContinue } catch { }
            $script:PlanPath = ''
        }
        Write-SdLog ('disable stop-relay killed=' + $stop.Killed)
        $hiOff = Read-TextFileInfo $HostsFile
        if ($hiOff.Ok) { $hostsBeforeOff = [string]$hiOff.Text }
        $reclaimOff = $false
        $stOff = Read-StateFile
        if ($stOff -and ($null -ne $stOff.hostsSepAdded) -and ([int]$stOff.hostsSepAdded -eq 1)) { $reclaimOff = $true }
        $wr = Set-DownloadHostsBlock -Off -ReclaimSeparator:$reclaimOff
        if (-not $wr.Ok) { $ctx.HostsErr = [string]$wr.Err }
        elseif ($wr.VerifyErr) { $ctx.HostsErr = [string]$wr.VerifyErr }
        else { try { if (Get-Command Remove-HostsWriteMeta -ErrorAction SilentlyContinue) { Remove-HostsWriteMeta $StateDir 'download' } } catch { } }
        # F10：删掉下载段后，兄弟段（社区/CM）必须逐字节不变；被动过就点名并判失败
        if ($wr.Ok -and (Test-Path -LiteralPath $script:HostsUtilPath)) {
            $hiAfterOff = Read-TextFileInfo $HostsFile
            if ($hiAfterOff.Ok) {
                $sibOff = Test-HostsSiblingUnchanged -Before $hostsBeforeOff -After ([string]$hiAfterOff.Text) -SelfKind 'download'
                if (-not $sibOff.Ok) { $ctx.HostsErr = [string]$sibOff.Err }
            }
        }
    } else {
        $ctx.Hint = 'DryRun：不会停中继、不会改 hosts'
    }

    Add-RuntimeFields $ctx | Out-Null
    Add-HostsFields $ctx @() | Out-Null

    if ($ctx.Enabled -eq 0 -and $ctx.Listeners -eq 0 -and $ctx.HostsState -eq 0 -and -not $ctx.HostsErr) {
        $ctx.Code = 'ok'
        $script:ExitCode = 0
    } else {
        $ctx.Code = 'error'
        if (-not $ctx.Err) {
            if ($ctx.HostsErr) { $ctx.Err = [string]$ctx.HostsErr }
            elseif ($ctx.Listeners -gt 0) { $ctx.Err = '仍有 ' + $ctx.Listeners + ' 个监听未关闭' }
            elseif ($ctx.HostsState -ne 0) { $ctx.Err = '下载 hosts 段未清除' }
            else { $ctx.Err = '中继进程仍在运行' }
        }
        $script:ExitCode = 1
    }
    if ($DryRun) { $script:ExitCode = 0 }
    Write-SdLog ('disable end code=' + $ctx.Code + ' listeners=' + $ctx.Listeners + ' hosts=' + $ctx.HostsState)
    return $ctx
}

# ==================== 动作：test ====================

function Get-FieldToken([string]$s) {
    $t = ([string]$s).ToUpperInvariant()
    $t = $t -replace '[^A-Z0-9]', '_'
    $t = $t.Trim('_')
    if (-not $t) { $t = 'HOST' }
    return $t
}

function Invoke-Test {
    $ctx = New-SdContext 'test'
    if ($DryRun) { $ctx.DryRun = 1 }
    if (-not (Import-SdRelay)) {
        $ctx.Code = 'error'; $ctx.Err = ('编译 SteamDownloadRelay.cs 失败：' + $script:SdCompileError)
        $script:ExitCode = 0
        return $ctx
    }

    Add-RuntimeFields $ctx | Out-Null
    $st = Read-StateFile
    $expected = $null
    if ($st) {
        $targets0 = @($st.hosts | Where-Object { $_ -and ([string]$_.state -eq 'ok') -and $_.map })
        $expected = @(Get-BlockLinesFromTargets $targets0)
    }
    Add-HostsFields $ctx $expected | Out-Null

    $relayOk = ($ctx.Enabled -eq 1)
    $okTargets = @()
    if ($st) { $okTargets = @($st.hosts | Where-Object { $_ -and ([string]$_.state -eq 'ok') -and $_.ip -and $_.map }) }

    $testBytes = [Math]::Min([int]$ProbeBytes, 2097152)
    $testRounds = [Math]::Min([int]$ProbeRounds, 4)
    if ($testRounds -lt 1) { $testRounds = 1 }
    $hit = 0
    $total = 0
    $seenKeys = @{}

    foreach ($t in $okTargets) {
        $total++
        $hostName = [string]$t.host
        $url = [string]$t.url
        $direct = 0.0
        $relay = 0.0
        $state = 'ok'
        if (-not $url) { $state = 'fail:no-probe-url' }
        else {
            $item = New-Object SdProbeItem
            $item.Host = $hostName; $item.Ip = [string]$t.ip; $item.Port = [int]$t.port; $item.Url = $url
            if ($DryRun) {
                $state = 'skip:dryrun'
            } else {
                $o = @([SdProbe]::Batch([SdProbeItem[]]@($item), [int]$testBytes, [int]$testRounds, 15000, 1))
                if ($o.Count -gt 0 -and $o[0].Ok) { $direct = [double]$o[0].Mbps }
                else { $state = 'fail:direct' }

                if ($relayOk) {
                    $item2 = New-Object SdProbeItem
                    $item2.Host = $hostName; $item2.Ip = [string]$t.map; $item2.Port = [int]$ListenPort; $item2.Url = $url
                    $o2 = @([SdProbe]::Batch([SdProbeItem[]]@($item2), [int]$testBytes, [int]$testRounds, 15000, 1))
                    if ($o2.Count -gt 0 -and $o2[0].Ok) { $relay = [double]$o2[0].Mbps }
                    else { if ($state -eq 'ok') { $state = 'fail:relay' } }
                } else {
                    $state = 'fail:relay-not-running'
                }
            }
        }
        if ($state -eq 'ok' -and -not $DryRun) { $hit++ }

        $token = Get-FieldToken $hostName
        if ($seenKeys.ContainsKey($token)) {
            $n = 2
            while ($seenKeys.ContainsKey($token + '_' + $n)) { $n++ }
            $token = $token + '_' + $n
        }
        $seenKeys[$token] = $true

        $ctx.TestFields += ,@(('DL_TEST_' + $token + '_DIRECT_MBPS'), (Format-Num $direct '0.00'))
        $ctx.TestFields += ,@(('DL_TEST_' + $token + '_RELAY_MBPS'), (Format-Num $relay '0.00'))
        $ctx.TestFields += ,@(('DL_TEST_' + $token + '_STATE'), $state)
    }

    # 汇总字段放进 ctx.TestFields（不能直接 Add-Kv：主入口会清空 OutLines 后统一输出）
    $ctx.TestFields += ,@('DL_TEST_OK', $(if ($hit -gt 0 -and $relayOk) { '1' } else { '0' }))
    $ctx.TestFields += ,@('DL_TEST_TOTAL', [string]$total)
    $ctx.TestFields += ,@('DL_TEST_HIT', [string]$hit)
    if (-not $relayOk) { $ctx.TestFields += ,@('DL_TEST_ERR', '中继未运行：DL_TEST_*_RELAY_MBPS 全部为 0') }

    if ($hit -gt 0 -and $relayOk) { $ctx.Code = 'ok' }
    elseif ($total -eq 0) { $ctx.Code = 'error'; $ctx.Err = '没有可测试的目标（先 enable 或 select）' }
    else { $ctx.Code = 'partial' }

    $script:ExitCode = 0
    return $ctx
}

# ==================== 动作：restore-config ====================

function Invoke-RestoreConfig {
    $ctx = New-SdContext 'restore-config'
    if ($DryRun) { $ctx.DryRun = 1 }
    Add-RuntimeFields $ctx | Out-Null

    $steam = Get-SteamPath
    if (-not $steam) {
        $ctx.Code = 'error'; $ctx.Err = '找不到 Steam 安装目录'
        $ctx.Hint = '用 -Action restore-config 前请先正常运行过 Steam，或用注册表 HKCU\Software\Valve\Steam\SteamPath 指定'
        $script:ExitCode = 1
        return $ctx
    }
    $vdf = Join-Path $steam 'config\config.vdf'
    $ctx.ConfigPath = $vdf

    $baks = @()
    if (Test-Path -LiteralPath $StateDir) {
        $baks = @(Get-ChildItem -LiteralPath $StateDir -Filter 'config.vdf.bak.*' -File -ErrorAction SilentlyContinue |
                  Sort-Object Name -Descending)
    }
    if ($baks.Count -eq 0) {
        $ctx.Code = 'error'; $ctx.Err = '没有可还原的 config.vdf 备份'
        $ctx.Hint = '从未开启「解除下载限速」时无需还原；备份在 state 目录的 config.vdf.bak.*'
        $script:ExitCode = 1
        return $ctx
    }
    $latest = $baks[0].FullName
    $sha = Get-Sha256 $latest
    if (-not $sha) {
        $ctx.Code = 'error'; $ctx.Err = '读取备份失败：' + $latest
        $ctx.Hint = '检查备份文件是否被杀软隔离或权限受限'
        $script:ExitCode = 1
        return $ctx
    }
    if ($DryRun) {
        $ctx.Config = 'restored'
        $ctx.Hint = 'DryRun：未复制备份'
        $script:ExitCode = 0
        return $ctx
    }
    try {
        Copy-Item -LiteralPath $latest -Destination $vdf -Force -ErrorAction Stop
    } catch {
        $ctx.Code = 'error'; $ctx.Err = '还原失败：' + (Format-Err $_)
        $ctx.Hint = '先完全退出 Steam，再重试；仍失败可手动把 ' + $latest + ' 复制回 ' + $vdf
        $script:ExitCode = 1
        return $ctx
    }
    $sha2 = Get-Sha256 $vdf
    if ($sha2 -ne $sha) {
        $ctx.Code = 'error'; $ctx.Err = '还原后 SHA256 校验不一致'
        $ctx.Hint = '目标文件可能被 Steam 并发写入，退出 Steam 后重试'
        $script:ExitCode = 1
        return $ctx
    }
    Update-StateConfigAction 'restored'
    $ctx.Config = 'restored'
    $ctx.Code = 'ok'
    $script:ExitCode = 0
    return $ctx
}

# ==================== 动作：run ====================

function Test-BindPlan($targets, $ports) {
    $ok = 0
    $fail = @()
    foreach ($t in @($targets)) {
        foreach ($p in @($ports)) {
            $l = $null
            try {
                $addr = [System.Net.IPAddress]::Parse([string]$t.Map)
                $l = New-Object System.Net.Sockets.TcpListener -ArgumentList $addr, ([int]$p)
                try { $l.ExclusiveAddressUse = $true } catch { }
                $l.Start()
                $ok++
            } catch {
                $fail += ([string]$t.Map + ':' + [string]$p + ' ' + (Format-Err $_))
            } finally {
                if ($l) { try { $l.Stop() } catch { } }
            }
        }
    }
    return @{ Ok = $ok; Fail = $fail }
}

function Invoke-Run {
    $ctx = New-SdContext 'run'
    if ($DryRun) { $ctx.DryRun = 1 }
    # F9：中继优先读 enable 传来的临时计划（中继先起、state 后写）；
    # 没有 -PlanFile 时退回状态文件（兼容直接 -Action run 的旧用法）。
    $st = $null
    if ($PlanFile) {
        if (Test-Path -LiteralPath $PlanFile) {
            try {
                $st = ([IO.File]::ReadAllText($PlanFile, (New-Object Text.UTF8Encoding($false))) | ConvertFrom-Json)
            } catch { $st = $null }
        }
        if (-not $st) {
            $ctx.Code = 'error'; $ctx.Err = '计划文件不存在或不可解析：' + $PlanFile
            $script:ExitCode = 1
            return $ctx
        }
    } else {
        $st = Read-StateFile
        if (-not $st) {
            $ctx.Code = 'error'; $ctx.Err = '状态文件不存在：' + $StatePath
            $script:ExitCode = 1
            return $ctx
        }
    }

    # 目标先建纯对象：DryRun 不依赖 C# 编译，-run -DryRun 可离线跑
    $planned = @()
    foreach ($h in @($st.hosts)) {
        if ($null -eq $h) { continue }
        if ([string]$h.state -ne 'ok') { continue }
        if (-not $h.map) { continue }
        if (-not $h.ip) { continue }
        $planned += [pscustomobject]@{
            Host = [string]$h.host
            Ip   = [string]$h.ip
            Port = [int]$h.port
            Map  = [string]$h.map
        }
    }

    $ports = @(Get-PlanPorts)
    $ctx.ProbeMode = [string]$st.probe_mode
    $ctx.Ifaces = @($st.ifaces).Count

    if ($planned.Count -eq 0) {
        $ctx.Code = 'error'; $ctx.Err = '状态文件里没有 state=ok 的目标，中继不启动'
        $script:ExitCode = 1
        return $ctx
    }

    if ($DryRun) {
        $plan = Test-BindPlan $planned $ports
        $ctx.Listeners = [int]$plan.Ok
        $ctx.Ports = (@($ports | Sort-Object -Descending) -join ',')
        $ctx.Code = 'ok'
        if (@($plan.Fail).Count -gt 0) { $ctx.Hint = '绑定不可行：' + [string](@($plan.Fail)[0]) }
        else { $ctx.Hint = 'DryRun 绑定校验通过，未启动中继' }
        $script:ExitCode = 0
        return $ctx
    }

    if (-not (Import-SdRelay)) {
        $ctx.Code = 'error'; $ctx.Err = ('编译 SteamDownloadRelay.cs 失败：' + $script:SdCompileError)
        $script:ExitCode = 1
        return $ctx
    }

    $targets = @()
    foreach ($p in $planned) {
        $t = New-Object SdTarget
        $t.Host = [string]$p.Host
        $t.Ip = [string]$p.Ip
        $t.Port = [int]$p.Port
        $t.Map = [string]$p.Map
        $targets += $t
    }
    $ifaces = @(Get-SdIfaceRecords @($st.ifaces))

    try {
        $relay = [SteamDownloadRelay]::Create(
            [SdTarget[]]$targets,
            [SdIface[]]$ifaces,
            [int[]]$ports,
            [int]$MaxConns,
            [int]$IdleSec,
            $LogPath,
            $CounterPath)
        $relay.StartAll()
    } catch {
        $ctx.Code = 'error'; $ctx.Err = '中继启动失败：' + (Format-Err $_)
        $script:ExitCode = 1
        return $ctx
    }

    $ctx.Listeners = [int]$relay.ListenerCount
    $ctx.Ports = (@($ports | Sort-Object -Descending) -join ',')
    $ctx.Pid = $PID
    if ($ctx.Listeners -le 0) {
        $ctx.Code = 'error'; $ctx.Err = '所有监听绑定失败（见 DL_LOG）'
        $script:ExitCode = 1
        return $ctx
    }

    if (-not (Test-Path -LiteralPath $StateDir)) { New-Item -ItemType Directory -Path $StateDir -Force | Out-Null }
    [IO.File]::WriteAllText($PidPath, [string]$PID, [Text.Encoding]::ASCII)
    Write-SdLog ('run start pid=' + $PID + ' listeners=' + $ctx.Listeners + ' ports=' + $ctx.Ports)
    $ctx.Enabled = 1
    $ctx.Code = 'ok'
    $script:ExitCode = 0

    # 子进程永不返回；计数由 C# 每 10s 落 counters.json
    while ($true) { Start-Sleep -Seconds 5 }
}

# ==================== 主入口 ====================

if ($SelfTest) {
    Invoke-SelfTest
    exit $script:SelfTestCode
}

$result = $null
try {
    switch ($Action) {
        'status'         { $result = Invoke-Status }
        'select'         { $result = Invoke-Select }
        'enable'         { $result = Invoke-Enable }
        'disable'        { $result = Invoke-Disable }
        'test'           { $result = Invoke-Test }
        'restore-config' { $result = Invoke-RestoreConfig }
        'run'            { $result = Invoke-Run }
    }
} catch {
    $result = New-SdContext $Action
    if ($DryRun) { $result.DryRun = 1 }
    $result.Code = 'error'
    $result.Err = Format-Err $_
    $script:ExitCode = 1
    # F14：未捕获异常（含 hosts-util 加载失败）也要把本通道回滚干净：停中继、
    # 删临时计划与 state、清自己的 hosts 段，并显式标 DL_ROLLBACK=1。
    if ($Action -eq 'enable' -or $Action -eq 'disable') {
        try { $result = Invoke-DlRollback $result ([string]$result.Err) } catch { }
    }
}

if ($null -eq $result) {
    $result = New-SdContext $Action
    $result.Code = 'error'
    $result.Err = '未执行任何动作'
    $script:ExitCode = 1
}

$script:OutLines.Clear()
Write-SdContext $result
foreach ($line in $script:OutLines) { Write-Output $line }
exit $script:ExitCode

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
    [ValidateSet('status', 'enable', 'disable', 'test', 'heal')][string]$Action = 'status',

    # --- 通用 ---
    [string]$HostsFile = '',
    [string]$StateDir = '',
    # S13：日志目录可单独覆盖；默认跟随 StateDir（最终落在 %LOCALAPPDATA%\SteamUnified）
    [string]$LogDir = '',
    [switch]$DryRun,
    [switch]$NoElevate,
    # t46：heal 用；抑制日志噪声（KV 仍输出）。NoGui 仅为看门狗命令行兼容而接受。
    [switch]$Quiet,
    [switch]$NoGui,
    # t53：F35 监听判定回归自测（通配绑定下精确地址必须判 False，裸 connect 判 True）
    [switch]$SelfTestF35,

    # t61：日志来源（watchdog|gui|cli|child|test）；缺省按 -Quiet / -AsChild / 父进程推断。
    [ValidateSet('', 'cli', 'gui', 'watchdog', 'child', 'test')][string]$Source = '',
    # t61：变更段互斥锁等待上限（秒）；超时写日志并回可读错误，不静默跳过。
    [int]$LockTimeoutSec = 180,
    # t61：O-34-1 回归自测（跨进程互斥 / status 不排队 / -Quiet 仍写文件日志）
    [switch]$SelfTestLock,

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
# t61：每次调用一个 run_id；日志行同时带来源与动作，看门狗/自愈不再是无名写入。
$script:RunId = 'norunid'
try { $script:RunId = [guid]::NewGuid().ToString('N').Substring(0, 8) } catch { }
$script:LogSource = ''
$script:LogAction = ''
$script:LockTimeoutSec = if ($LockTimeoutSec -gt 0) { $LockTimeoutSec } else { 180 }
# t63：先把 hosts 路径定下来，再拿它当互斥锚点 —— 锁的语义是「本机同一个 hosts 文件只能有一个进程在改」，
# 与 -StateDir 无关。旧实现用 StateDir 派生：SYSTEM 看门狗（systemprofile）与用户侧各拿一把锁
# （a38fad58 vs 8451c636），等于没锁，看门狗才能一边改段一边把健康通道判成残留。
$script:SystemHosts = Join-Path $env:SystemRoot 'System32\drivers\etc\hosts'
$script:HostsPath = if ($HostsFile) { $HostsFile } else { $script:SystemHosts }
$script:MutexHex = 'default'
$script:MutexName = 'Global\SteamUnified.Mutate'
try {
    $anchor = [string]$script:HostsPath
    try { $anchor = [IO.Path]::GetFullPath($anchor) } catch { }
    $sha1 = [Security.Cryptography.SHA256]::Create()
    $hb = $sha1.ComputeHash([Text.Encoding]::UTF8.GetBytes(([string]$anchor).TrimEnd('\').ToLowerInvariant()))
    $script:MutexHex = (-join ($hb[0..3] | ForEach-Object { $_.ToString('x2') }))
    $script:MutexName = 'Global\SteamUnified.Mutate.' + $script:MutexHex
} catch { }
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

# t61：日志来源推断。-Quiet（看门狗命令行）优先级最高；-AsChild 是提权子进程；
# 否则看父进程是不是桌面端 exe（GUI 用 -Action status -NoElevate 直接调本脚本）。
function Resolve-LogSource {
    if ($Source) { return $Source }
    if ($Quiet) { return 'watchdog' }
    if ($AsChild) { return 'child' }
    try {
        $me = Get-CimInstance -ClassName Win32_Process -Filter ('ProcessId=' + $PID) -ErrorAction Stop
        $pn = ''
        try { $pn = [string](Get-Process -Id ([int]$me.ParentProcessId) -ErrorAction Stop).ProcessName } catch { }
        if ($pn -match 'parallel-network-adaptors|parallelnetworkadaptors|steam-unified|steamunified') { return 'gui' }
    } catch { }
    return 'cli'
}

# t61（O-34-1）：-Quiet 只静默 stdout（本函数从不写 stdout），文件日志必须保留 ——
# 否则看门狗的 heal 事后完全无痕，19:06:20 那种「谁停了 caddy」就无法复盘。
function Write-Log([string]$Message) {
    if (-not $script:LogSource) { $script:LogSource = Resolve-LogSource }
    $ts = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss.fff')
    $msg = ([string]$Message) -replace "`r", ' ' -replace "`n", ' '
    if ($msg.Length -gt 1200) { $msg = $msg.Substring(0, 1200) + '…' }
    $act = if ($script:LogAction) { $script:LogAction } else { $Action }
    $line = '[' + $ts + '] rid=' + $script:RunId + ' src=' + $script:LogSource + ' act=' + $act + ' ' + $msg
    $bytes = [Text.Encoding]::UTF8.GetBytes($line + "`r`n")
    # 单次写入 + 行内无裸换行：GUI / 看门狗 / 子进程并发追加时不会互相撕行。
    for ($i = 0; $i -lt 3; $i++) {
        try {
            $fs = New-Object IO.FileStream($script:LogPath, [IO.FileMode]::Append, [IO.FileAccess]::Write, [IO.FileShare]::ReadWrite)
            try { $fs.Write($bytes, 0, $bytes.Length); $fs.Flush() } finally { $fs.Dispose() }
            return
        } catch {
            if ($i -lt 2) { Start-Sleep -Milliseconds 30 }
        }
    }
}

# t61：跨进程变更锁。只包 enable/disable/heal（任务登记、段写入、certfix 都在里面）；
# status 只读不加锁（GUI 每 5s 一次、单次 19-24s，排队会把界面拖死）。
function New-MutationMutex([string]$Name) {
    try { return (New-Object System.Threading.Mutex($false, $Name)) } catch { return $null }
}

function Enter-MutationLock([string]$Op) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $mx = New-MutationMutex $script:MutexName
    $scope = 'Global'
    if (-not $mx) {
        $scope = 'Local'
        $mx = New-MutationMutex ('Local\SteamUnified.Mutate.' + $script:MutexHex)
    }
    if (-not $mx) {
        Write-Log ('event=mutex-unavailable op=' + $Op)
        return @{ Ok = $false; Err = ('无法创建互斥体（' + $scope + '），已放弃本次变更：' + $Op); Mutex = $null }
    }
    Write-Log ('event=mutex-wait op=' + $Op + ' scope=' + $scope + ' name=' + $script:MutexName)
    $ms = [int]([Math]::Max(5, $script:LockTimeoutSec) * 1000)
    $got = $false
    try {
        $got = $mx.WaitOne($ms)
    } catch [System.Threading.AbandonedMutexException] {
        $got = $true
        Write-Log ('event=mutex-abandoned op=' + $Op + '（上一个持锁进程已退出，接管）')
    } catch {
        Write-Log ('event=mutex-error op=' + $Op + ' err=' + (Format-Err $_))
    }
    if (-not $got) {
        try { $mx.Dispose() } catch { }
        $msg = '未获得变更锁（' + $script:LockTimeoutSec + 's 超时）：' + $Op + '；可能有另一个 enable/disable/heal 正在执行'
        Write-Log ('event=mutex-timeout op=' + $Op + ' waited_ms=' + [int]$sw.Elapsed.TotalMilliseconds)
        return @{ Ok = $false; Err = $msg; Mutex = $null }
    }
    Write-Log ('event=mutex-acquired op=' + $Op + ' waited_ms=' + [int]$sw.Elapsed.TotalMilliseconds)
    return @{ Ok = $true; Err = ''; Mutex = $mx }
}

function Exit-MutationLock($Handle) {
    if (-not $Handle) { return }
    if (-not $Handle.Ok -or -not $Handle.Mutex) { return }
    try { $Handle.Mutex.ReleaseMutex() } catch { }
    try { $Handle.Mutex.Dispose() } catch { }
    Write-Log 'event=mutex-released'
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
        if (-not $res.Ok) {
            # 排障用：子脚本失败时把首行输出与 stderr 记进日志（截断，避免日志膨胀）。
            $head = ([string]$res.Out -replace "`r?`n", ' | ')
            if ($head.Length -gt 300) { $head = $head.Substring(0, 300) }
            $ehead = ([string]$res.Err -replace "`r?`n", ' | ')
            if ($ehead.Length -gt 300) { $ehead = $ehead.Substring(0, 300) }
            Write-Log ('child ' + $Name + ' FAILED out=' + $head + ' err=' + $ehead)
        }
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
    # t61：status 不加锁，但写侧（enable/disable/heal）可能在替换 hosts。
    # 读失败按 3 次 × 50ms 短重试；仍失败就回 Ok=0，由调用方降级为 STEAM_PARTIAL，别抛。
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        $r.Ok = $false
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
        if ($r.Ok) { return $r }
        if ($attempt -lt 3) {
            Write-Log ('event=hosts-read-retry attempt=' + $attempt + ' err=' + $r.Err)
            Start-Sleep -Milliseconds 50
        }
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

# ==================== 残留检测（t46） ====================
# hosts 段是持久化的，中继进程是易失的：段还在、端口不通 = 黑洞（没开启也断网）。
# 归属只认我方 marker（Get-*HostsTri > 0）再探端口；探测失败等 3 秒重试一次，
# 避免把「刚点启用、还在握手」误判成残留。
function Test-LocalPort([string]$Ip, [int]$Port, [int]$TimeoutMs = 350) {
    $c = $null
    try {
        $c = New-Object System.Net.Sockets.TcpClient
        $ar = $c.BeginConnect($Ip, $Port, $null, $null)
        if (-not $ar.AsyncWaitHandle.WaitOne($TimeoutMs, $false)) { return $false }
        $c.EndConnect($ar)
        return $true
    } catch {
        return $false
    } finally {
        if ($c) { try { $c.Dispose() } catch { } }
    }
}

function Test-PortOpenWithRetry([string]$Ip, [int]$Port) {
    if (Test-LocalPort $Ip $Port) { return $true }
    Start-Sleep -Milliseconds 3000
    return (Test-LocalPort $Ip $Port)
}

# t53 F35：stale 判定必须看「谁在监听这个精确地址」，不能用裸 TCP connect。
# Caddy 若绑通配（[::]:443），连 127.0.0.10:443 会被它接住，中继死了也会被判活。
function Test-Listening([string]$Ip, [int]$Port) {
    try {
        return (@(Get-NetTCPConnection -State Listen -LocalPort $Port -ErrorAction SilentlyContinue |
                  Where-Object { [string]$_.LocalAddress -eq $Ip }).Count -gt 0)
    } catch { return $false }
}

function Test-WildcardListening([int]$Port) {
    try {
        return (@(Get-NetTCPConnection -State Listen -LocalPort $Port -ErrorAction SilentlyContinue |
                  Where-Object { [string]$_.LocalAddress -eq '0.0.0.0' -or [string]$_.LocalAddress -eq '::' }).Count -gt 0)
    } catch { return $false }
}

# 社区：新 Caddyfile 已 bind 127.0.0.1，只认精确；旧配置的通配监听也认，
# 以免升级瞬间把健康的社区通道误判成残留（兼容窗口）。
function Test-CommunityListening {
    return ((Test-Listening '127.0.0.1' 443) -or (Test-WildcardListening 443))
}

# 保留「失败等 3 秒再试一次」的语义，只是重试的是监听判定，不是 connect。
function Test-ListeningWithRetry([scriptblock]$Probe) {
    if (& $Probe) { return $true }
    Start-Sleep -Milliseconds 3000
    return [bool](& $Probe)
}

function Get-StaleChannels($Community, $Cm, $Dl) {
    $names = New-Object 'System.Collections.Generic.List[string]'
    $details = New-Object 'System.Collections.Generic.List[string]'
    $hc = 0; $hm = 0; $hd = 0
    if ($Community) { $hc = Get-CommunityHostsTri $Community.Raw }
    if ($Cm) { $hm = Get-CmHostsTri $Cm.Raw }
    if ($Dl) { $hd = Get-DlHostsTri $Dl.Raw }
    if ($hc -gt 0 -and -not (Test-ListeningWithRetry { Test-CommunityListening })) {
        $names.Add('community'); $details.Add('community 段存在但 127.0.0.1:443 没有监听')
    }
    if ($hm -gt 0 -and -not (Test-ListeningWithRetry { Test-Listening '127.0.0.2' 27017 })) {
        $names.Add('cm'); $details.Add('cm 段存在但 127.0.0.2:27017 没有监听')
    }
    if ($hd -gt 0 -and -not (Test-ListeningWithRetry { Test-Listening '127.0.0.10' 443 })) {
        $names.Add('download'); $details.Add('download 段存在但 127.0.0.10:443 没有监听（Caddy 的通配 443 不再算它活着）')
    }
    return @{ Stale = $(if ($names.Count -gt 0) { 1 } else { 0 }); Names = $names; Detail = ($details -join '；') }
}

# heal 写回 hosts：保留原文件编码与 BOM，只动我方段（UU 等第三方行一个字节都不碰）。
function Save-HostsText([string]$Text) {
    $enc = Get-AnsiEncoding
    try {
        $bytes = [IO.File]::ReadAllBytes($script:HostsPath)
        if ($bytes.Length -ge 3 -and $bytes[0] -eq 239 -and $bytes[1] -eq 187 -and $bytes[2] -eq 191) {
            $enc = New-Object Text.UTF8Encoding($true)
        } elseif ($bytes.Length -ge 2 -and $bytes[0] -eq 255 -and $bytes[1] -eq 254) {
            $enc = [Text.Encoding]::Unicode
        } elseif ($bytes.Length -ge 2 -and $bytes[0] -eq 254 -and $bytes[1] -eq 255) {
            $enc = [Text.Encoding]::BigEndianUnicode
        }
    } catch { }
    $tmp = $script:HostsPath + '.tmp-heal'
    [IO.File]::WriteAllText($tmp, $Text, $enc)
    Move-Item -LiteralPath $tmp -Destination $script:HostsPath -Force
}

# ==================== 看门狗（t46） ====================
$script:WatchdogTask = 'SteamUnifiedWatchdog'

function Get-WatchdogArgument {
    # t61：显式 -Source watchdog，日志里能一眼区分「看门狗自愈」与「用户/界面触发」。
    # t63：显式带 -StateDir/-LogDir。SYSTEM 时代看门狗自己推路径，落到 systemprofile 下，
    # 那里没有 hosts 记账、没有 ca-state.txt，heal 必然误判并拆家。
    $a = '-NoProfile -ExecutionPolicy Bypass -File "' + $PSCommandPath + '" -Action heal -NoGui -Quiet -Source watchdog'
    $a = $a + ' -StateDir "' + $script:StateDir + '" -LogDir "' + $script:LogDir + '"'
    return $a
}

function Register-Watchdog {
    try {
        $act = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument (Get-WatchdogArgument)
        $trig = New-ScheduledTaskTrigger -Once -At ((Get-Date).AddMinutes(2)) `
            -RepetitionInterval (New-TimeSpan -Minutes 5) -RepetitionDuration (New-TimeSpan -Days 3650)
        # t63：弃用 SYSTEM。SYSTEM 上下文既没有用户的 StateDir/Caddy 家目录，也没有用户证书，
        # heal 在这个上下文里必然误判；改成「当前登录用户 + Interactive + Highest」。
        $user = ([string]$env:USERNAME)
        if ($env:USERDOMAIN) { $user = [string]$env:USERDOMAIN + '\' + [string]$env:USERNAME }
        $existing = Get-ScheduledTask -TaskName $script:WatchdogTask -ErrorAction SilentlyContinue
        if ($existing) {
            $oldUser = ''
            try { $oldUser = [string]$existing.Principal.UserId } catch { }
            $sameUser = (-not $oldUser) -or ($oldUser -eq $user)
            if (-not $sameUser) { $sameUser = ($oldUser -match '(^|\\)' + [regex]::Escape([string]$env:USERNAME) + '$') }
            # 升级路径：旧任务（SYSTEM）principal 与当前用户不一致 → 注销重建，避免保留旧身份。
            if (-not $sameUser) {
                Write-Log ('watchdog principal upgrade: ' + $oldUser + ' -> ' + $user)
                try { Unregister-ScheduledTask -TaskName $script:WatchdogTask -Confirm:$false -ErrorAction SilentlyContinue } catch { }
            }
        }
        $prin = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Highest
        $set = New-ScheduledTaskSettingsSet -StartWhenAvailable -MultipleInstances IgnoreNew `
            -ExecutionTimeLimit (New-TimeSpan -Minutes 5)
        Register-ScheduledTask -TaskName $script:WatchdogTask -Action $act -Trigger $trig `
            -Principal $prin -Settings $set -Force | Out-Null
        Write-Log 'watchdog registered'
        return $true
    } catch {
        Write-Log ('watchdog register failed: ' + (Format-Err $_))
        return $false
    }
}

function Remove-ProxyAutostart {
    try {
        $t = Get-ScheduledTask -TaskName 'SteamProxyAutostart' -ErrorAction SilentlyContinue
        if ($t) {
            Unregister-ScheduledTask -TaskName 'SteamProxyAutostart' -Confirm:$false -ErrorAction SilentlyContinue
            Write-Log 'proxy autostart removed'
        }
        return $true
    } catch { return $false }
}

function Remove-Watchdog {
    try {
        $t = Get-ScheduledTask -TaskName $script:WatchdogTask -ErrorAction SilentlyContinue
        if ($t) {
            Unregister-ScheduledTask -TaskName $script:WatchdogTask -Confirm:$false -ErrorAction SilentlyContinue
            Write-Log 'watchdog removed'
        }
        return $true
    } catch {
        Write-Log ('watchdog remove failed: ' + (Format-Err $_))
        return $false
    }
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
    # t49：下载子进程检测到的代理设置原样透传（缺失就不输出，既有键不变）。
    $c.Extra['Proxy'] = Get-KvStr $kv 'DL_PROXY'
    $c.Extra['ProxyHosts'] = Get-KvStr $kv 'DL_PROXY_HOSTS'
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
    $argv += @('-StateDir', $script:StateDir, '-LogDir', $script:LogDir)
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
    $argv += @('-StateDir', $script:StateDir, '-LogDir', $script:LogDir)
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
    $argv += @('-StateDir', $script:StateDir, '-LogDir', $script:LogDir)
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
# t63（F46）：通道对象/Extra 可能为空（子进程 KV 缺失时会走到 null 分支），
# 直接 $Ch.Extra['K'] 会抛「Cannot index into a null array」并漏到 stdout。
function Get-ExtraInt($Info, [string]$Key) {
    if ($null -eq $Info) { return 0 }
    $ex = $null
    try { $ex = $Info.Extra } catch { }
    if ($null -eq $ex) { return 0 }
    try { return [int]$ex[$Key] } catch { return 0 }
}
function Get-ExtraStr($Info, [string]$Key) {
    if ($null -eq $Info) { return '' }
    $ex = $null
    try { $ex = $Info.Extra } catch { }
    if ($null -eq $ex) { return '' }
    try { return [string]$ex[$Key] } catch { return '' }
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
    # t63（F46）：任何一路通道对象缺失都补一个空壳，绝不让索引异常打断汇总、也不要漏到 stdout。
    if ($null -eq $Community) { $Community = New-ChannelInfo }
    if ($null -eq $Cm) { $Cm = New-ChannelInfo }
    if ($null -eq $Dl) { $Dl = New-ChannelInfo }
    if ($null -eq $Bond) { $Bond = New-ChannelInfo }
    $lines = New-Object 'System.Collections.Generic.List[string]'
    $hostsC = Get-CommunityHostsTri $Community.Raw
    $hostsM = Get-CmHostsTri $Cm.Raw
    $hostsD = Get-DlHostsTri $Dl.Raw
    # t46：段还在但端口不通 = 残留黑洞；不计入 CODE（避免误报），但必须显式暴露。
    $stale = Get-StaleChannels $Community $Cm $Dl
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
    $lines.Add('STEAM_STALE=' + $stale.Stale)
    if ($stale.Stale -eq 1) { $lines.Add('STEAM_STALE_CH=' + ($stale.Names -join ',')) }
    $herrs = @()
    foreach ($e in @($ExtraErrors)) { if ($e) { $herrs += $e } }
    if ($herrs.Count -gt 0) { $lines.Add('STEAM_HOSTS_ERR=' + ($herrs -join '；')) }

    $lines.Add('CH_COMMUNITY_ENABLED=' + $Community.Enabled)
    $lines.Add('CH_COMMUNITY_DETAIL=' + $Community.Detail)
    $lines.Add('CH_COMMUNITY_ERR=' + $Community.Err)

    $lines.Add('CH_CM_ENABLED=' + $Cm.Enabled)
    $lines.Add('CH_CM_PID=' + $Cm.Pid)
    $lines.Add('CH_CM_LISTENERS=' + (Get-ExtraInt $Cm 'Listeners'))
    $lines.Add('CH_CM_DC=' + (Get-ExtraInt $Cm 'Dc'))
    $lines.Add('CH_CM_DETAIL=' + $Cm.Detail)
    $lines.Add('CH_CM_ERR=' + $Cm.Err)

    $lines.Add('CH_DL_ENABLED=' + $Dl.Enabled)
    $lines.Add('CH_DL_PID=' + $Dl.Pid)
    $lines.Add('CH_DL_LISTENERS=' + (Get-ExtraInt $Dl 'Listeners'))
    $lines.Add('CH_DL_MAPPED=' + (Get-ExtraInt $Dl 'Mapped'))
    $lines.Add('CH_DL_DETAIL=' + $Dl.Detail)
    $lines.Add('CH_DL_ERR=' + $Dl.Err)
    # t49：Steam 走系统/Steam 代理时 hosts 无效，这里把下载侧检测到的代理原样带出来。
    $dlProxy = Get-ExtraStr $Dl 'Proxy'
    if ($dlProxy) { $lines.Add('CH_DL_PROXY=' + $dlProxy) }
    $dlProxyHosts = Get-ExtraStr $Dl 'ProxyHosts'
    if ($dlProxyHosts) { $lines.Add('CH_DL_PROXY_HOSTS=' + $dlProxyHosts) }

    $lines.Add('CH_BOND_ENABLED=' + $Bond.Enabled)
    $lines.Add('CH_BOND_LINKS=' + (Get-ExtraInt $Bond 'Links'))
    $lines.Add('CH_BOND_LINK_NAMES=' + (Get-ExtraStr $Bond 'Names'))
    $lines.Add('CH_BOND_DETAIL=' + $Bond.Detail)
    $lines.Add('CH_BOND_ERR=' + $Bond.Err)

    foreach ($line in @($Tail)) { if ($line) { $lines.Add([string]$line) } }

    $errs = @()
    if ($Community.Err) { $errs += ('社区：' + $Community.Err) }
    if ($Cm.Err) { $errs += ('CM：' + $Cm.Err) }
    if ($Dl.Err) { $errs += ('下载：' + $Dl.Err) }
    foreach ($e in @($ExtraErrors)) { if ($e -and ($errs -notcontains $e)) { $errs += $e } }
    if ($errs.Count -eq 0 -and $stale.Stale -eq 1) {
        $errs += ('检测到残留直连配置：' + ($stale.Names -join ',') + '（中继未运行），可能造成断网')
    }
    if ($errs.Count -gt 0) { $lines.Add('STEAM_ERR=' + ($errs -join '；')) }

    $hint = ''
    if ($Dl.Enabled -eq 1) { $hint = '下载通道生效需彻底退出 Steam 再启动' }
    elseif (($hostsC -eq 2) -or ($hostsM -eq 2) -or ($hostsD -eq 2)) { $hint = 'hosts 存在过期段：重新点一次「一键直连」自动修复' }
    elseif ($Code -eq 'error') { $hint = '看 steam-one.log 与各通道日志（community/cm/download）' }
    if ($HintExtra) { if ($hint) { $hint = $HintExtra + '；' + $hint } else { $hint = $HintExtra } }
    if ($hint) { $lines.Add('STEAM_HINT=' + $hint) }

    $text = ($lines -join "`r`n")
    # t61：-Quiet（看门狗）只要文件日志，不要 stdout —— 验收要求 -Quiet 下 stdout 为空。
    if (-not $Quiet) { Write-Output $text }
    if ($ResultFile) {
        try {
            [IO.File]::WriteAllText($ResultFile, $text + "`r`n", (New-Object Text.UTF8Encoding($false)))
        } catch { }
    }
    $script:LastCode = $Code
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
    # F43：StateDir/LogDir 一律显式下发，而且只在这里拼一次。子脚本不得再自行追加子目录，
    # 否则 enable / disable / heal（含看门狗启动的无参 heal）会落在不同目录：
    # hosts 记账（meta）看不见 → 每轮多留一个分隔换行；pid 文件看不见 → CM 孤儿杀不掉。
    $a += @('-StateDir', $script:StateDir, '-LogDir', $script:LogDir)
    return $a
}

function New-DlArgs {
    $a = @()
    # F43：与 New-ChildArgs 保持同一表达式（下载子进程也必须在同一个 StateDir 里记账）。
    $a += @('-StateDir', $script:StateDir, '-LogDir', $script:LogDir)
    return $a
}

function Invoke-OneStatus {
    $c = Get-CommunityChannel
    $m = Get-CmChannel
    $d = Get-DlChannel
    $b = Get-BondChannel $d
    $extra = @()
    $h = Read-HostsText
    $code = ''
    if (-not $h.Ok) {
        # t61：读不到 hosts 是「读不清」不是「通道坏了」——降级 partial 并带原因，
        # 不抛异常、也不把已就绪的通道判成 error。
        $extra += ('hosts 读取不稳定：' + [string]$h.Err)
        $code = 'partial'
        Write-Log ('event=status-hosts-unreadable err=' + [string]$h.Err)
    }
    Emit-Summary $c $m $d $b 'status' $code $extra @() ''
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
            if (-not $Quiet) { Write-Output $e.Out.TrimEnd() }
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

    # t61：互斥只包变更段，且在提权判定之后 —— 否则父进程持锁等提权子进程二次取锁会互锁。
    $lock = Enter-MutationLock 'enable'
    if (-not $lock.Ok) {
        Write-Output 'STEAM_ACTION=enable'
        Write-Output 'STEAM_CODE=error'
        Write-Output 'STEAM_ENABLED=0'
        Write-Output 'STEAM_PARTIAL=1'
        Write-Output ('STEAM_ERR=' + [string]$lock.Err)
        Write-Output 'STEAM_HINT=另一处 enable/disable/heal 正在执行，稍后重试'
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
    # t46：只有真启用成功、且操作真实 hosts 才注册看门狗；DryRun / 临时 hosts 不注册。
    if (-not $DryRun -and $script:LastCode -eq 'ok' -and $script:HostsPath -eq $script:SystemHosts) {
        $wdOk = Register-Watchdog
        Write-Log ('event=task-register task=' + $script:WatchdogTask + ' ok=' + [int][bool]$wdOk)
    }
    Write-Log ('RESULT enable code=' + $script:LastCode)
    Exit-MutationLock $lock
}

# F43：按「监听端口 + 命令行里的本产品 StateDir」兜底清孤儿中继。
# 旧版本曾把子目录塞进 -StateDir（如 …\sd\cm），子脚本只认自己目录里的 pid 文件，
# 于是 pid 文件里没有、端口却仍被占 —— 下一次 enable 撞端口后 pid 文件被覆盖，
# disable 就杀空了（KEPT=1 + 看门狗残留）。这里不依赖任何 pid 文件。
function Stop-StrayRelays {
    $killed = New-Object 'System.Collections.Generic.List[int]'
    try {
        $cand = @{}
        foreach ($cn in @(Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue)) {
            $lp = [int]$cn.LocalPort
            $la = [string]$cn.LocalAddress
            $op = [int]$cn.OwningProcess
            if ($op -le 0) { continue }
            $isCm = (($lp -ge 27015) -and ($lp -le 27036) -and ($la -like '127.0.0.*'))
            $isDl = ((($lp -eq 443) -or ($lp -eq 80)) -and ($la -like '127.0.0.1?'))
            if ($isCm -or $isDl) { $cand[$op] = $true }
        }
        foreach ($procId in @($cand.Keys)) {
            $cl = ''
            try { $cl = [string](Get-CimInstance Win32_Process -Filter ('ProcessId=' + [int]$procId) -ErrorAction Stop).CommandLine } catch { continue }
            if (-not $cl) { continue }
            # 只认「StateDir 是当前 StateDir 的子目录」——那才是旧版本按通道分子目录留下的孤儿；
            # 当前目录自己的中继（cmdline 里 StateDir 后面直接是空格/引号）必须原样保留。
            $sdPrefix = $script:StateDir.TrimEnd('\') + '\'
            if ($cl.IndexOf($sdPrefix, [StringComparison]::OrdinalIgnoreCase) -lt 0) { continue }
            $ours = ($cl.IndexOf('cm-splitter.ps1', [StringComparison]::OrdinalIgnoreCase) -ge 0) -or ($cl.IndexOf('steam-download.ps1', [StringComparison]::OrdinalIgnoreCase) -ge 0)
            if (-not $ours) { continue }
            try { Stop-Process -Id ([int]$procId) -Force -ErrorAction Stop; $killed.Add([int]$procId) } catch { }
        }
    } catch { }
    return , $killed
}

# CM 中继不一定绑 27017（按 DC 逐个挑端口），只要 27015-27036 里有一个在听就算在服务。
function Test-CmRelayListening {
    try {
        $hit = @(Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue |
                 Where-Object { $_.LocalPort -ge 27015 -and $_.LocalPort -le 27036 -and $_.LocalAddress -like '127.0.0.*' })
        return ($hit.Count -gt 0)
    } catch { return $false }
}

# heal 用：这条通道「段还在、中继也还活着」→ 视为在用，不做清理。
function Test-HealKeepSegment([string]$Name) {
    if ($Name -eq 'community') { return (Test-ListeningWithRetry { Test-CommunityListening }) }
    if ($Name -eq 'cm') { return (Test-ListeningWithRetry { Test-CmRelayListening }) }
    if ($Name -eq 'download') { return (Test-ListeningWithRetry { Test-Listening '127.0.0.10' 443 }) }
    return $false
}

function Invoke-OneDisable {
    $script:LastKv = @{}
    $degraded = ''
    if (Test-ElevationNeeded) {
        $e = Invoke-SelfElevated
        if ($e.Out) {
            if (-not $Quiet) { Write-Output $e.Out.TrimEnd() }
            $script:ExitCode = $(if ($e.Code -eq 0) { 0 } else { $e.Code }); return
        }
        $degraded = Get-ElevationMessage $e
        if ($e.Code -eq 1223) { $degraded = 'UAC 授权被取消（1223），hosts 三段未清除' }
        elseif ($e.Code -eq 740) { $degraded = 'UAC 无法弹出（740），hosts 三段未清除' }
        Write-Log ('elevation failed: ' + $degraded + '；继续尽力停进程')
    }

    # t61：同 enable —— 变更段互斥，status 不参与。
    $lock = Enter-MutationLock 'disable'
    if (-not $lock.Ok) {
        Write-Output 'STEAM_ACTION=disable'
        Write-Output 'STEAM_CODE=error'
        Write-Output 'STEAM_ENABLED=0'
        Write-Output 'STEAM_PARTIAL=1'
        Write-Output ('STEAM_ERR=' + [string]$lock.Err)
        Write-Output 'STEAM_HINT=另一处 enable/disable/heal 正在执行，稍后重试'
        $script:ExitCode = 1
        return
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

    # F43：三个子脚本都只认自己 StateDir 里的 pid 文件；这里再按端口 + cmdline 扫一遍孤儿。
    # DryRun 是只读诊断：子脚本虽然也带 -DryRun，但不能在父级再执行任何终止。
    if (-not $DryRun) {
        $script:StrayKilled = @(Stop-StrayRelays)
        if (@($script:StrayKilled).Count -gt 0) { Start-Sleep -Milliseconds 400 }
    } else {
        $script:StrayKilled = @()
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
    $kvComm = $script:LastKv['community']
    $spCode = ''
    if ($kvComm) { $spCode = Get-KvStr $kvComm 'SP_CODE' }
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
    # F41：只有「三通道全关」（hosts 无我方任何段 ∧ 无本产品监听）才撤看门狗与自启任务；
    # 任一通道还在跑就保留，避免误删仍在使用中的任务。
    if (-not $DryRun) {
        $anySeg = $false
        $hsLive = Read-HostsText
        if ($hsLive.Ok) {
            foreach ($mk in @($script:CommunityMarker, $script:CmMarker, $script:DlMarker)) {
                if ($hsLive.Text.IndexOf($mk, [StringComparison]::Ordinal) -ge 0) { $anySeg = $true }
            }
        }
        $anyListen = (Test-CommunityListening) -or (Test-CmRelayListening) -or (Test-Listening '127.0.0.10' 443) -or (Test-Listening '127.0.0.10' 80)
        $keepTasks = ($anySeg -or $anyListen)
        # 只有真实 hosts 才动系统任务；-HostsFile 夹具模式只报告不删除（t53 护栏）。
        if (-not $keepTasks -and $script:HostsPath -eq $script:SystemHosts) {
            Write-Log ('event=task-remove reason=all-off tasks=' + $script:WatchdogTask + ',SteamProxyAutostart')
            Remove-Watchdog | Out-Null
            Remove-ProxyAutostart | Out-Null
        } elseif ($keepTasks -and $script:HostsPath -eq $script:SystemHosts) {
            Write-Log ('event=task-keep reason=channel-active seg=' + [int]$anySeg + ' listen=' + [int]$anyListen)
        }
        $wdQ = 'NOT_FOUND'; $paQ = 'NOT_FOUND'
        & schtasks.exe /Query /TN $script:WatchdogTask 2>$null | Out-Null
        if ($LASTEXITCODE -eq 0) { $wdQ = 'EXISTS' }
        & schtasks.exe /Query /TN 'SteamProxyAutostart' 2>$null | Out-Null
        if ($LASTEXITCODE -eq 0) { $paQ = 'EXISTS' }
        Write-Output ('SCHTASKS_WATCHDOG=' + $wdQ)
        Write-Output ('SCHTASKS_AUTOSTART=' + $paQ)
        Write-Output ('STEAM_STRAY_KILLED=' + @($script:StrayKilled).Count)
        Write-Output ('STEAM_TASKS_KEPT=' + $(if ($keepTasks) { 1 } else { 0 }))
        Write-Log ('event=disable-finish kept=' + [int]$keepTasks + ' stray=' + @($script:StrayKilled).Count + ' wd=' + $wdQ + ' pa=' + $paQ)
    }
    Write-Log ('RESULT disable code=' + $code)
    Exit-MutationLock $lock
}

# t63：这个 StateDir 里到底有没有「我方状态」。heal 的 no-state 安全阀用它：
# 换了身份/目录跑 heal（典型是旧 SYSTEM 看门狗）时目录是空的，必须直接跳过，
# 不能据此把用户侧在线通道判成残留、更不能停 Caddy 或删任务。
function Test-OurStatePresent {
    try {
        if (-not (Test-Path -LiteralPath $script:StateDir)) { return $false }
        foreach ($n in @('ca-state.txt', 'steam-download.state.json', 'steam-download.counters.json', 'cm-splitter.state.json', 'steam-proxy.state.json', 'steam-one.state.json')) {
            if (Test-Path -LiteralPath (Join-Path $script:StateDir $n)) { return $true }
        }
        foreach ($pat in @('hosts-meta-*.json', '*.pid')) {
            try {
                $f = @(Get-ChildItem -LiteralPath $script:StateDir -Filter $pat -File -ErrorAction SilentlyContinue)
                if ($f.Count -gt 0) { return $true }
            } catch { }
        }
        return $false
    } catch { return $false }
}

function Invoke-OneHeal {
    $script:LastKv = @{}
    if (Test-ElevationNeeded) {
        $e = Invoke-SelfElevated
        if ($e.Out) {
            if (-not $Quiet) { Write-Output $e.Out.TrimEnd() }
            $script:ExitCode = $(if ($e.Code -eq 0) { 0 } else { $e.Code }); return
        }
        $msg = Get-ElevationMessage $e
        if (-not $Quiet) {
            Write-Output 'STEAM_ACTION=heal'
            Write-Output 'STEAM_CODE=error'
            Write-Output 'STEAM_HEALED=0'
            Write-Output ('STEAM_ERR=' + $msg)
        }
        $script:ExitCode = 1
        return
    }

    # t61：heal 是变更段（停中继、清段、注销任务），必须与 enable/disable 互斥。
    $lock = Enter-MutationLock 'heal'
    if (-not $lock.Ok) {
        if (-not $Quiet) {
            Write-Output 'STEAM_ACTION=heal'
            Write-Output 'STEAM_CODE=error'
            Write-Output 'STEAM_HEALED=0'
            Write-Output ('STEAM_ERR=' + [string]$lock.Err)
        }
        $script:ExitCode = 1
        return
    }

    # t63（发布阻断项）：no-state 安全阀。
    # 旧 SYSTEM 看门狗的 StateDir 落在 systemprofile 下（没有 hosts-meta-*.json / ca-state.txt / pid），
    # heal 于是把用户侧健康的社区段当残留拆掉，每 5 分钟一次。
    # 规则：这里没有任何我方状态 ⇒ 本上下文无权判定任何通道，直接跳过（不探活、不杀孤儿、不改 hosts）。
    if (-not $DryRun) {
        $hasState = Test-OurStatePresent
        Write-Log ('event=heal-state-guard present=' + [int]$hasState + ' dir=' + $script:StateDir)
        if (-not $hasState) {
            $g0 = New-ChannelInfo; $g0.Detail = 'heal 不做通道探活'
            $g1 = New-ChannelInfo; $g1.Detail = 'heal 不做通道探活'
            $g2 = New-ChannelInfo; $g2.Detail = 'heal 不做通道探活'
            $gb = Get-BondChannel $g2
            $gmsg = '本 StateDir 无我方状态，跳过清理'
            Write-Log ('event=heal-skip-all reason=no-state state_dir=' + $script:StateDir)
            Emit-Summary $g0 $g1 $g2 $gb 'heal' 'ok' @() @('STEAM_HEALED=0', ('STEAM_HEAL_DETAIL=' + $gmsg)) ''
            $script:ForceLiveHosts = $false
            Exit-MutationLock $lock
            return
        }
    }

    # 以 hosts 现场为准（不采信子脚本 KV）。
    $script:ForceLiveHosts = $true
    # F43：先清孤儿中继，再判残留 —— 否则「端口还被旧进程占着」会把 stale 判成健康。
    # DryRun 下保留现场诊断，不扫描或终止旧版孤儿中继。
    if (-not $DryRun) {
        $script:StrayKilled = @(Stop-StrayRelays)
        if (@($script:StrayKilled).Count -gt 0) { Start-Sleep -Milliseconds 400 }
    } else {
        $script:StrayKilled = @()
    }
    $c = New-ChannelInfo; $c.Detail = 'heal 不做通道探活'
    $m = New-ChannelInfo; $m.Detail = 'heal 不做通道探活'
    $d = New-ChannelInfo; $d.Detail = 'heal 不做通道探活'
    $b = Get-BondChannel $d

    $h = Read-HostsText
    if (-not $h.Ok) {
        Emit-Summary $c $m $d $b 'heal' 'error' @($h.Err) @('STEAM_HEALED=0', ('STEAM_HEAL_DETAIL=' + $h.Err)) ''
        $script:ForceLiveHosts = $false
        Exit-MutationLock $lock
        return
    }

    $stale = Get-StaleChannels $c $m $d
    Write-Log ('event=heal-stale stale=' + $stale.Stale + ' ch=' + ($stale.Names -join ',') + ' detail=' + $stale.Detail)
    $healed = 0
    $details = New-Object 'System.Collections.Generic.List[string]'
    $errs = New-Object 'System.Collections.Generic.List[string]'

    if ($DryRun) {
        $details.Add('DryRun：未清理')
        Write-Log 'event=heal-dryrun'
        Emit-Summary $c $m $d $b 'heal' 'ok' @() @(('STEAM_HEALED=0'), ('STEAM_HEAL_DETAIL=' + ($details -join '；'))) ''
        $script:ForceLiveHosts = $false
        Exit-MutationLock $lock
        return
    }

    # t49-C：社区段还在、127.0.0.1:443 也通，但 Caddy 证书链已坏 → 先就地修证书；
    # 修不好才按残留停用社区段（heal 永不 enable，避免「关了又被偷偷打开」）。
    try {
        $cur0 = Read-HostsText
        if ($cur0.Ok) {
            $triC0 = Get-BlockTri $cur0.Text $script:CommunityMarker $script:CommunityEnd @()
            # t65（F51）：段在就跑一次 certfix（修证书 + 补 ca-state.txt），与「443 是否在服务」解耦；
            # 只有「443 在服务却修不好」才算证书层面的降级，443 不通由 Get-StaleChannels 按监听判。
            if ($triC0 -gt 0) {
                $serving = Test-ListeningWithRetry { Test-CommunityListening }
                $certFixed = $false
                $pr = Invoke-Child 'SteamProxy.ps1' (@('-Action', 'certfix') + (New-ChildArgs 'SteamProxy.ps1')) $false
                $pk = ConvertFrom-Kv ([string]$pr.Out)
                Write-Log ('event=heal-certfix code=' + [int]$pr.Code + ' ok=' + (Get-KvInt $pk 'CERTFIX_OK') + ' detail=' + (Get-KvStr $pk 'CERTFIX_DETAIL'))
                if ((Get-KvInt $pk 'CERTFIX_OK') -eq 1) {
                    $certFixed = $true
                    $d1 = Get-KvStr $pk 'CERTFIX_DETAIL'
                    if (-not $d1) { $d1 = '已修复 Caddy 证书链' }
                    $details.Add($d1)
                } else {
                    # certfix 的 stdout 可能因 caddy 继承管道而截断（KV 读不到），
                    # 再独立探一次 status：确认真坏才停社区，避免把健康通道误杀。
                    $st2 = Invoke-Child 'SteamProxy.ps1' (@('-Action', 'status') + (New-ChildArgs 'SteamProxy.ps1')) $false
                    $sk = ConvertFrom-Kv ([string]$st2.Out)
                    if ((Get-KvInt $sk 'CERT_OK') -eq 1) {
                        $certFixed = $true
                        $details.Add('证书状态复探为健康，未停用社区')
                    } else {
                        $msg = Get-KvStr $pk 'CERTFIX_DETAIL'
                        if (-not $msg) { $msg = Get-KvStr $sk 'CERT_ERR' }
                        if (-not $msg) { $msg = ('certfix 退出码 ' + [int]$pr.Code) }
                        $errs.Add('Caddy 证书链修复失败：' + $msg)
                    }
                }
                if (-not $certFixed -and $serving -and ($stale.Names -notcontains 'community')) {
                    $stale.Names.Add('community')
                    $stale.Detail = [string]$stale.Detail + '；community 证书链不健康'
                    $stale.Stale = 1
                }
            }
        }
    } catch {
        $errs.Add('Caddy 证书修复异常：' + (Format-Err $_))
    }

    $util = Join-Path $script:Root 'hosts-util.ps1'
    $hasUtil = $false
    if (Test-Path -LiteralPath $util) {
        try { . $util; $hasUtil = $true } catch { $errs.Add('加载 hosts-util.ps1 失败：' + (Format-Err $_)) }
    } else {
        $errs.Add('hosts-util.ps1 不存在：' + $util)
    }

    $specs = @{
        'community' = @{ Script = 'SteamProxy.ps1'; Begin = $script:CommunityMarker; End = $script:CommunityEnd; Name = '社区段' }
        'cm'        = @{ Script = 'cm-splitter.ps1'; Begin = $script:CmMarker; End = $script:CmEnd; Name = 'CM 段' }
        'download'  = @{ Script = 'steam-download.ps1'; Begin = $script:DlMarker; End = $script:DlEnd; Name = '下载段' }
    }

    $present0 = @{}
    foreach ($k in @('community', 'cm', 'download')) {
        $sp0 = $specs[$k]
        $h0 = Read-HostsText
        $present0[$k] = $(if ($h0.Ok) { Get-BlockTri $h0.Text $sp0.Begin $sp0.End @() } else { 0 })
    }
    # F38-heal / F42：清理目标 = 残留通道 ∪ 「hosts 里的段还在」的通道，且必须是「不在服务中」。
    # 旧实现只遍历 stale.Names，段被别处清掉（或判活口径不同）时就不记账，于是出现
    # 「段 1→0 但 STEAM_HEALED=0 / 无残留」的不对称。
    $targets = New-Object 'System.Collections.Generic.List[string]'
    foreach ($k in @('community', 'cm', 'download')) {
        if ($stale.Names -contains $k) { $targets.Add($k); continue }
        if ([int]$present0[$k] -gt 0) { $targets.Add($k) }
    }
    foreach ($name in $targets) {
        $sp = $specs[$name]
        if (($stale.Names -notcontains $name) -and (Test-HealKeepSegment $name)) {
            $details.Add($sp.Name + ' 仍在服务，跳过清理')
            Write-Log ('event=heal-skip name=' + $name + ' reason=serving')
            continue
        }
        Write-Log ('event=heal-target name=' + $name + ' present=' + [int]$present0[$name] + ' stale=' + $(if ($stale.Names -contains $name) { 1 } else { 0 }))
        # 1) 先让子脚本自己收尾（停中继、清段、删 state）；失败不中断。
        try {
            # t65（F51）：社区段走 disable 只为停 caddy + 清段，必须带 -KeepTask，
            # 否则 heal 会把 SteamProxyAutostart 这个恢复钩子一并摘掉（契约 C3）。
            $healArgs = @('-Action', 'disable')
            if ($name -eq 'community') { $healArgs += '-KeepTask' }
            $r = Invoke-Child $sp.Script ($healArgs + (New-ChildArgs $sp.Script)) $false
            if ([int]$r.Code -ne 0) { $errs.Add(($sp.Script + ' disable 退出码 ' + [int]$r.Code)) }
        } catch {
            $errs.Add(($sp.Script + ' disable 异常：' + (Format-Err $_)))
        }
        # 2) hosts-util 直接删该段兜底（子脚本缺失/失败时也能恢复网络）。
        if ($hasUtil) {
            try {
                $cur = Read-HostsText
                if (-not $cur.Ok) {
                    $errs.Add($cur.Err)
                } else {
                    $t2 = ''
                    if (Get-Command Remove-HostsBlockExact -ErrorAction SilentlyContinue) {
                        $ex = Remove-HostsBlockExact -Text $cur.Text -Begin $sp.Begin -End $sp.End -Kind $name -StateDir $script:StateDir -ReclaimSeparator $true
                        $t2 = [string]$ex.Text
                        if ($ex.Err) { $errs.Add([string]$ex.Err) }
                    } else {
                        $t2 = Remove-HostsBlockText -Text $cur.Text -Begin $sp.Begin -End $sp.End -ReclaimSeparator $true -ReclaimAtEofOnly $false
                    }
                    if ($t2 -ne $cur.Text) { Save-HostsText $t2 }
                }
            } catch {
                $errs.Add(('清理 ' + $name + ' 段失败：' + (Format-Err $_)))
            }
        }
        # 3) 以 hosts 现场结算：子脚本可能已经清掉这段，HEALED 必须照样记 1。
        $chk = Read-HostsText
        if (-not $chk.Ok) {
            $errs.Add($chk.Err)
        } else {
            $tri = Get-BlockTri $chk.Text $sp.Begin $sp.End @()
            if ($tri -eq 0) {
                if ([int]$present0[$name] -gt 0) {
                    $healed = 1
                    $details.Add('已清理 ' + $name + ' 段（' + $sp.Name + '）')
                } else {
                    $details.Add('未发现 ' + $name + ' 段（已无残留）')
                }
            } else {
                $errs.Add($sp.Name + ' 仍存在，未清理干净')
            }
        }
    # ── t67（F54）：heal 的语义是「修回我们自己的配置」，不是「拆完就走」─────────────
    # 摘段只是最后手段。只要我们仍然拥有该通道（开机自启任务 / hosts-meta 还在 = 用户曾开启），
    # 段掉了就必须重建，否则看门狗会把用户主动开过的通道永久拆掉，只能靠人手再开一次。
    # 判据刻意用「所有权」而不是「用户此刻想不想要」：heal 绝不私自开启用户从未启用过的通道。
    $hR = Read-HostsText
    if ($hR.Ok) {
        # 社区通道：段缺失 + 自启任务还在 → 自己重建
        $prevEap = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        $paQ = 'NOT_FOUND'
        try {
            & schtasks.exe /Query /TN 'SteamProxyAutostart' 2>$null | Out-Null
            if ($LASTEXITCODE -eq 0) { $paQ = 'EXISTS' }
        } catch { }
        $ErrorActionPreference = $prevEap
        $triCR = Get-BlockTri $hR.Text $script:CommunityMarker $script:CommunityEnd @()
        if (($triCR -eq 0) -and ($paQ -eq 'EXISTS')) {
            $okR = $false
            $msgR = ''
            try {
                $rr = Invoke-Child 'SteamProxy.ps1' (@('-Action', 'enable') + (New-ChildArgs 'SteamProxy.ps1')) $false
                if ([int]$rr.Code -eq 0) { $okR = $true } else { $msgR = ('enable 退出码 ' + [int]$rr.Code) }
            } catch { $msgR = Format-Err $_ }
            if ($okR) {
                $hR2 = Read-HostsText
                $triCR2 = 0
                if ($hR2.Ok) { $triCR2 = Get-BlockTri $hR2.Text $script:CommunityMarker $script:CommunityEnd @() }
                if ($triCR2 -gt 0) {
                    $healed = 1
                    $details.Add('已恢复社区通道')
                    Write-Log 'event=heal-restore name=community ok=1'
                } else {
                    $okR = $false
                    $msgR = 'enable 后 hosts 里仍未出现社区段'
                }
            }
            if (-not $okR) {
                if (-not $msgR) { $msgR = '未知原因' }
                $errs.Add('社区通道恢复失败：' + $msgR)
                Write-Log ('event=heal-restore name=community ok=0 err=' + $msgR)
            }
        }
        # 下载通道：hosts-meta-download 在（我们记过账）+ 段缺失 + 中继不在 → 重建
        $metaDl = $null
        if ($hasUtil -and (Get-Command Read-HostsWriteMeta -ErrorAction SilentlyContinue)) {
            try { $metaDl = Read-HostsWriteMeta -StateDir $script:StateDir -Kind 'download' } catch { $metaDl = $null }
        }
        $triDR = Get-BlockTri $hR.Text $script:DlMarker $script:DlEnd @()
        $dlListen = Test-ListeningWithRetry { Test-Listening '127.0.0.10' 443 }
        if (($triDR -eq 0) -and ($null -ne $metaDl) -and (-not $dlListen)) {
            $okD = $false
            $msgD = ''
            try {
                # 恢复动作仍属于同一次诊断/演练：透传测试 HostsFile、DryRun 和
                # StateDir/LogDir，绝不能让子进程退回系统 hosts 或弹 UAC。
                $rd = Invoke-Child 'steam-download.ps1' (@('-Action', 'enable') + (New-ChildArgs 'steam-download.ps1')) $false
                if ([int]$rd.Code -eq 0) { $okD = $true } else { $msgD = ('enable 退出码 ' + [int]$rd.Code) }
            } catch { $msgD = Format-Err $_ }
            if ($okD) {
                $hD2 = Read-HostsText
                $triD2 = 0
                if ($hD2.Ok) { $triD2 = Get-BlockTri $hD2.Text $script:DlMarker $script:DlEnd @() }
                if ($triD2 -gt 0) {
                    $healed = 1
                    $details.Add('已恢复下载通道')
                    Write-Log 'event=heal-restore name=download ok=1'
                } else {
                    $okD = $false
                    $msgD = 'enable 后 hosts 里仍未出现下载段'
                }
            }
            if (-not $okD) {
                if (-not $msgD) { $msgD = '未知原因' }
                $errs.Add('下载通道恢复失败：' + $msgD)
                Write-Log ('event=heal-restore name=download ok=0 err=' + $msgD)
            }
        }
    }

    # ── t67（F53）：摘段/重建之后，给「仍在的通道」重算 meta 基线 ────────────────────
    # 选择「重算并写回 base」而不是「删掉 meta」：删 meta 会让下次 disable 退化成 legacy 删段，
    # 丢掉逐字节还原（t55/t58 修 F38 正是为了它）；重算后 base 与现场一致，disable 仍走精确还原，
    # 同时消掉「无法逐字节还原（base=…，now=…）」这枚假阳性。
    if ($hasUtil -and (Get-Command Read-HostsWriteMeta -ErrorAction SilentlyContinue) -and (Get-Command Save-HostsWriteMeta -ErrorAction SilentlyContinue)) {
        $hM = Read-HostsText
        if ($hM.Ok) {
            foreach ($k in @('community', 'cm', 'download')) {
                $spM = $specs[$k]
                $triM = Get-BlockTri $hM.Text $spM.Begin $spM.End @()
                if ($triM -le 0) { continue }
                $metaM = $null
                try { $metaM = Read-HostsWriteMeta -StateDir $script:StateDir -Kind $k } catch { $metaM = $null }
                if ($null -eq $metaM) { continue }
                $sepM = [bool]$metaM.SepAdded
                try {
                    $baseM = Remove-HostsBlockText -Text $hM.Text -Begin $spM.Begin -End $spM.End -ReclaimSeparator $sepM -ReclaimAtEofOnly $false
                    Save-HostsWriteMeta -StateDir $script:StateDir -Kind $k -SepAdded $sepM -BaseText $baseM
                    Write-Log ('event=meta-refresh kind=' + $k + ' base=' + $baseM.Length + ' sep=' + $(if ($sepM) { 1 } else { 0 }))
                } catch {
                    Write-Log ('event=meta-refresh kind=' + $k + ' ok=0 err=' + (Format-Err $_))
                }
            }
        }
    }
    }

    # t63：heal 只清残留（段 / 中继 / 证书），不再碰计划任务 ——
    # 任务生命周期只归 enable/disable。旧实现在这里 Unregister SteamCommunityCaddy /
    # SteamProxyAutostart / SteamCmSplitter，看门狗一旦误判就把仍在用的任务一起删掉。
    Write-Log ('event=heal-task-sweep mode=skip reason=lifecycle-owned-by-enable-disable')

    # 4) 清 DNS 缓存
    try { & ipconfig.exe /flushdns 2>$null | Out-Null } catch { }

    # 5) 清理后重算残留
    $after = Get-StaleChannels $c $m $d
    $code = 'ok'
    if ($errs.Count -gt 0) { $code = 'partial' }
    if ($after.Stale -eq 1) {
        $code = 'error'
        $errs.Add('仍有残留：' + ($after.Names -join ',') + '（' + $after.Detail + '）')
    }
    $detail = if ($details.Count -gt 0) { $details -join '；' } else { '无残留，无需清理' }
    $tail = @(('STEAM_HEALED=' + $healed), ('STEAM_HEAL_DETAIL=' + $detail))
    Write-Log ('RESULT heal code=' + $code + ' healed=' + $healed + ' detail=' + $detail)
    if ($errs.Count -gt 0) { Write-Log ('heal-errors ' + ($errs -join '；')) }
    Emit-Summary $c $m $d $b 'heal' $code @($errs) $tail ''
    $script:ForceLiveHosts = $false
    Exit-MutationLock $lock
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
# ==================== F35 回归自测 ====================

# 证明判定是「地址精确」而不是「能连上」：
#   1) 在 0.0.0.0:<随机端口> 起监听 → 127.0.0.9 必须 False，裸 connect 必须 True；
#   2) 再在 127.0.0.9:<另一随机端口> 精确绑定 → 精确地址必须 True。
function Invoke-SelfTestF35 {
    $ok = 1
    $lines = New-Object 'System.Collections.Generic.List[string]'
    $l1 = $null; $l2 = $null
    try {
        $l1 = New-Object System.Net.Sockets.TcpListener([Net.IPAddress]::Any, 0)
        $l1.Start()
        $p1 = ([Net.IPEndPoint]$l1.LocalEndpoint).Port
        Start-Sleep -Milliseconds 300
        $wild = Test-WildcardListening $p1
        $exactF = Test-Listening '127.0.0.9' $p1
        $loopF = Test-Listening '127.0.0.1' $p1
        $connT = Test-LocalPort '127.0.0.9' $p1
        $lines.Add('F35_WILDCARD_PORT=' + $p1)
        $lines.Add('F35_WILDCARD_SEEN=' + [int]$wild)
        $lines.Add('F35_EXACT_127_0_0_9_FALSE=' + [int](-not $exactF))
        $lines.Add('F35_EXACT_127_0_0_1_FALSE=' + [int](-not $loopF))
        $lines.Add('F35_RAW_CONNECT_TRUE=' + [int]$connT)
        if (-not $wild -or $exactF -or $loopF -or -not $connT) { $ok = 0 }
        $l1.Stop(); $l1 = $null

        $l2 = New-Object System.Net.Sockets.TcpListener([Net.IPAddress]::Parse('127.0.0.9'), 0)
        $l2.Start()
        $p2 = ([Net.IPEndPoint]$l2.LocalEndpoint).Port
        Start-Sleep -Milliseconds 300
        $exactT = Test-Listening '127.0.0.9' $p2
        $lines.Add('F35_EXACT_PORT2=' + $p2)
        $lines.Add('F35_EXACT_127_0_0_9_TRUE=' + [int]$exactT)
        if (-not $exactT) { $ok = 0 }
    } catch {
        $ok = 0
        $lines.Add('F35_ERR=' + $_.Exception.Message)
    } finally {
        if ($l1) { try { $l1.Stop() } catch { } }
        if ($l2) { try { $l2.Stop() } catch { } }
    }
    $lines.Add('F35_OK=' + $ok)
    foreach ($x in $lines) { Write-Output $x }
    $script:ExitCode = if ($ok -eq 1) { 0 } else { 1 }
}

# ==================== t61 互斥 / 日志 回归自测 ====================

function Invoke-SelfTestLock {
    $script:LogAction = 'selftest'
    $okAll = 1
    $out = New-Object 'System.Collections.Generic.List[string]'
    $self = $PSCommandPath
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ('steamone-lock-' + $script:RunId)
    $sd = Join-Path $tmp 'state'
    $hf = Join-Path $tmp 'hosts'
    $holdPs1 = Join-Path $tmp 'holder.ps1'
    $o2 = Join-Path $tmp 'status.out'
    $o3 = Join-Path $tmp 'heal.out'
    try {
        if (-not (Test-Path -LiteralPath $sd)) { New-Item -ItemType Directory -Path $sd -Force | Out-Null }
        [IO.File]::WriteAllText($hf, "127.0.0.1 localhost`r`n", (New-Object Text.UTF8Encoding($false)))
        $holderSrc = @"
param([string]`$Name,[int]`$Seconds)
`$m = New-Object System.Threading.Mutex(`$false, `$Name)
[void]`$m.WaitOne()
Start-Sleep -Seconds `$Seconds
try { `$m.ReleaseMutex() } catch { }
`$m.Dispose()
"@
        [IO.File]::WriteAllText($holdPs1, $holderSrc, (New-Object Text.UTF8Encoding($false)))

        # L1：别的进程持锁 → 本进程必须超时并给出可读错误（不静默跳过）
        $holdSec = 8
        $holder = Start-Process -FilePath 'powershell.exe' -PassThru -WindowStyle Hidden `
            -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File "' + $holdPs1 + '" "' + $script:MutexName + '" ' + $holdSec)
        Start-Sleep -Milliseconds 1500
        $saved = $script:LockTimeoutSec
        $script:LockTimeoutSec = 3
        $l1 = Enter-MutationLock 'selftest-busy'
        $script:LockTimeoutSec = $saved
        $out.Add('LOCK_BUSY_HOLDER_ALIVE=' + [int](-not $holder.HasExited))
        $out.Add('LOCK_BUSY_TIMEOUT=' + [int](-not $l1.Ok))
        $out.Add('LOCK_BUSY_ERR=' + $(if ($l1.Ok) { '(unexpected-acquire)' } else { [string]$l1.Err }))
        if ($l1.Ok) { $okAll = 0; Exit-MutationLock $l1 }
        try { [void]$holder.WaitForExit(12000) } catch { }
        if (-not $holder.HasExited) { try { $holder.Kill() } catch { } }
        Start-Sleep -Milliseconds 400

        # L2：本进程持锁时，另一个 status 进程仍要能跑完（status 不加锁）
        $l2 = Enter-MutationLock 'selftest-hold'
        $out.Add('LOCK_HOLD_ACQUIRED=' + [int]$l2.Ok)
        if (-not $l2.Ok) { $okAll = 0 }
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $p2 = Start-Process -FilePath 'powershell.exe' -PassThru -WindowStyle Hidden -RedirectStandardOutput $o2 `
            -RedirectStandardError (Join-Path $tmp 'status.err') `
            -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File "' + $self + '" -Action status -NoElevate -HostsFile "' + $hf + '" -StateDir "' + $sd + '" -LogDir "' + $sd + '"')
        [void]$p2.WaitForExit(60000)
        $sw.Stop()
        $txt2 = ''
        try { $txt2 = [IO.File]::ReadAllText($o2, [Text.Encoding]::UTF8) } catch { }
        $out.Add('LOCK_STATUS_MS=' + [int]$sw.Elapsed.TotalMilliseconds)
        $out.Add('LOCK_STATUS_HAS_KV=' + [int]($txt2 -match 'STEAM_CODE='))
        if (-not ($txt2 -match 'STEAM_CODE=')) { $okAll = 0 }
        Exit-MutationLock $l2

        # L3：-Quiet 下 stdout 必须为空，但文件日志必须新增且带 src=watchdog
        $logPath = Join-Path $sd 'steam-one.log'
        $before = 0
        if (Test-Path -LiteralPath $logPath) { $before = @([IO.File]::ReadAllLines($logPath)).Count }
        $p3 = Start-Process -FilePath 'powershell.exe' -PassThru -WindowStyle Hidden -RedirectStandardOutput $o3 `
            -RedirectStandardError (Join-Path $tmp 'heal.err') `
            -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File "' + $self + '" -Action heal -Quiet -Source watchdog -NoElevate -HostsFile "' + $hf + '" -StateDir "' + $sd + '" -LogDir "' + $sd + '"')
        [void]$p3.WaitForExit(90000)
        $stdoutTxt = ''
        try { $stdoutTxt = [IO.File]::ReadAllText($o3) } catch { }
        $all = @()
        if (Test-Path -LiteralPath $logPath) { $all = @([IO.File]::ReadAllLines($logPath)) }
        $new = @($all | Select-Object -Skip $before)
        $wd = @($new | Where-Object { $_ -match 'src=watchdog' })
        $out.Add('QUIET_STDOUT_CHARS=' + $stdoutTxt.Length)
        $out.Add('QUIET_LOG_NEW=' + $new.Count)
        $out.Add('QUIET_LOG_WATCHDOG=' + $wd.Count)
        $out.Add('QUIET_EXIT=' + [int]$p3.ExitCode)
        if ($stdoutTxt.Length -ne 0 -or $wd.Count -lt 3) { $okAll = 0 }
    } catch {
        $okAll = 0
        $out.Add('LOCK_ERR=' + (Format-Err $_))
    } finally {
        try { if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue } } catch { }
    }
    $out.Add('LOCK_OK=' + $okAll)
    foreach ($x in $out) { Write-Output $x }
    $script:ExitCode = if ($okAll -eq 1) { 0 } else { 1 }
}

# ==================== 入口 ====================

$script:ExitCode = 0
$script:ExitCode = 0
if ($SelfTestF35) {
    Invoke-SelfTestF35
    exit ([int]$script:ExitCode)
}
if ($SelfTestLock) {
    Invoke-SelfTestLock
    exit ([int]$script:ExitCode)
}

if ($SelfTestLock -or $SelfTestF35) { $script:LogAction = 'selftest' }
Write-Log ('ACTION ' + $Action + ' dryrun=' + [int][bool]$DryRun + ' admin=' + [int]$script:IsAdmin + ' hosts=' + $script:HostsPath)

try {
    switch ($Action) {
        'status' { Invoke-OneStatus }
        'enable' { Invoke-OneEnable }
        'disable' { Invoke-OneDisable }
        'test' { Invoke-OneTest }
        'heal' { Invoke-OneHeal }
        default { Invoke-OneStatus }
    }
} catch {
    # t63（F46）：-Quiet（看门狗）下异常只写文件日志，stdout 必须 0 字节。
    $fatal = Format-Err $_
    Write-Log ('FATAL ' + $fatal)
    if (-not $Quiet) {
        Write-Output ('STEAM_ACTION=' + $Action)
        Write-Output 'STEAM_CODE=error'
        Write-Output ('STEAM_ERR=' + $fatal)
    }
    $script:ExitCode = 1
}

Write-Log ('DONE code=' + $script:ExitCode)
exit ([int]$script:ExitCode)

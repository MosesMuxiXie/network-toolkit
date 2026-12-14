#Requires -Version 5.1
[CmdletBinding()]
param(
    [switch]$Test,
    [switch]$EnableQuiet,
    [switch]$DisableQuiet,
    # 内部开关：提权子进程带它启动，用来保证「只提权一次」
    [switch]$AsAdmin,

    # --- 统一入口（SteamOne.ps1）用的无界面模式，见 spec §4.5 ---
    [ValidateSet('', 'status', 'enable', 'disable', 'test', 'certfix')][string]$Action = '',
    [string]$HostsFile = '',
    [switch]$DryRun,
    [switch]$NoGui,
    # 父进程已经提过权：本进程一律不再提权（I-4 单次 UAC）
    [switch]$NoElevate,

    # S13：运行期产物目录（hosts 备份）；默认 %LOCALAPPDATA%\SteamUnified，可覆盖
    [string]$StateDir = '',
    [string]$LogDir = '',
    # t65（F51）：heal 专用开关。heal 只清残留，绝不摘「恢复钩子」；
    # 任务生命周期只归用户主动 disable（SteamProxy enable/disable 的 GUI 与 SteamOne disable）。
    [switch]$KeepTask
)

# 输出被管道抓走时（SteamOne / 桌面端 / 自测），统一按 UTF-8 写，避免中文乱码。
if ([Console]::IsOutputRedirected) {
    try { [Console]::OutputEncoding = New-Object Text.UTF8Encoding($false) } catch { }
}

# K2 / spec v1.1 §6.2 H5：兄弟段断言与 cm-splitter / steam-download 共用同一套实现。
# 只读快照 + 逐字节比较，绝不修改 hosts；文件缺失时退化为空实现（不影响主流程）。
$script:HostsUtilPath = Join-Path $PSScriptRoot 'hosts-util.ps1'
if (Test-Path -LiteralPath $script:HostsUtilPath) {
    try { . $script:HostsUtilPath } catch { }
}
<#
  Steam 社区直连工具 (SteamProxy)
  ================================================================
  原理：本机 Caddy 终结 TLS，再用 Akamai 域前置转发到 Valve 白名单域名
        SNI = steampowered.com（未被封），Host = steamcommunity.com
  作用：SNI 黑名单重新生效时，仍能让 steamcommunity.com 在本机可用
        不依赖虚拟网卡，不依赖代理，只改 hosts + 本地 443
  用法：双击运行看图形界面；或 powershell -File SteamProxy.ps1 -Test
  ================================================================
#>

# ==================== 自提权 ====================
# 桌面端会用 -EnableQuiet / -DisableQuiet / -Test 调本脚本，这几个开关都要写 hosts
# 或改证书，非管理员一定失败。提权时必须把这些开关一起带过去，否则提权后的那份
# 会退化成「开个 GUI 等人点」，而原来那份已经 exit 0 —— 桌面端拿不到任何输出，
# 用户看到的是「点了没反应，然后莫名多个窗口」。
$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
$isAdmin = $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin -and $AsAdmin) {
    # 提权子进程仍然不是管理员：说明这次 runas 被系统默默降权了（UAC 关闭时的
    # 受限令牌、安全软件拦截等）。再拉一次就是无限自我复制的进程炸弹，直接失败。
    [Console]::Error.WriteLine("提权未生效：子进程仍不是管理员，已停止，避免反复自启动")
    exit 2
}

# 哪些调用需要管理员：只有真正要写 hosts / 装证书的 enable|disable 与 GUI 主流程。
# status / test 是只读探测，SteamOne 采集状态时绝不能再弹 UAC（I-4 单次 UAC）。
$needsAdmin = $false
if ($Action -eq 'enable' -or $Action -eq 'disable' -or $Action -eq 'certfix') { $needsAdmin = $true }
elseif (-not $Action) {
    if ($EnableQuiet -or $DisableQuiet) { $needsAdmin = $true }
    elseif (-not $Test) { $needsAdmin = $true }
}
$systemHosts = Join-Path $env:SystemRoot "System32\drivers\etc\hosts"
$isSystemHosts = ((-not $HostsFile) -or ($HostsFile -eq $systemHosts))
$mayElevate = ((-not $isAdmin) -and (-not $NoElevate) -and (-not $DryRun) -and $isSystemHosts -and $needsAdmin)

if ($mayElevate) {
    # 参数是从 $PSBoundParameters 重建的：有了 param() 和 [CmdletBinding()] 之后
    # $args 里只剩没被声明的多余参数，直接用它会一个开关都带不过去。
    $passArgs = ''
    foreach ($kv in $PSBoundParameters.GetEnumerator()) {
        $name = '-' + $kv.Key
        $val = $kv.Value
        if ($val -is [System.Management.Automation.SwitchParameter]) {
            if ($val.IsPresent) { $passArgs += ' ' + $name }
        } elseif ($null -ne $val -and "$val" -ne '') {
            $s = [string]$val
            if ($s -match '[\s"]') { $passArgs += ' ' + $name + ' "' + ($s -replace '"', '\"') + '"' }
            else { $passArgs += ' ' + $name + ' ' + $s }
        }
    }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = "powershell.exe"
    $psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`"" + $passArgs + ' -AsAdmin'
    $psi.Verb = "runas"
    $psi.UseShellExecute = $true
    try {
        $p = [System.Diagnostics.Process]::Start($psi)
        if (-not ($Test -or $EnableQuiet -or $DisableQuiet -or $Action)) {
            # 双击启动的 GUI 模式：提权后的那份就是用户要的窗口，父进程没必要陪着
            exit 0
        }
        $p.WaitForExit()
        # 提权子进程的输出走它自己的控制台，桌面端抓不到；把失败写在父进程的 stdout 上，
        # 才能落到「CM/Steam 日志」面板里让人看见原因。
        if ($p.ExitCode -ne 0) {
            Write-Output ('STEAM_ERR=提权子进程退出码 ' + $p.ExitCode + '（UAC 被拒绝，或提权没有真正生效）')
        }
        exit $p.ExitCode
    } catch {
        # 典型是用户在 UAC 上点了「否」（1223）
        Write-Output ('STEAM_ERR=提权失败：' + $_.Exception.Message)
        exit 1
    }
}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

# ==================== 全局常量 ====================
$script:Root      = $PSScriptRoot
# S13：运行期产物（hosts 备份）默认落 %LOCALAPPDATA%\SteamUnified，取不到回退 %TEMP%\SteamUnified。
$script:DefaultRuntimeDir = if ($env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA 'SteamUnified' } else { Join-Path ([IO.Path]::GetTempPath()) 'SteamUnified' }
$script:StateDir = if ($StateDir) { $StateDir } else { $script:DefaultRuntimeDir }
$script:LogDir = if ($LogDir) { $LogDir } else { $script:StateDir }
foreach ($d in @($script:StateDir, $script:LogDir)) {
    if ($d -and -not (Test-Path -LiteralPath $d)) { try { New-Item -ItemType Directory -Path $d -Force | Out-Null } catch { } }
}
$script:CaddyExe  = Join-Path $script:Root "caddy.exe"
$script:Caddyfile = Join-Path $script:Root "Caddyfile"
# F17/t27：运行期生成的 Caddy 配置与 access 日志都落运行期目录（默认 %LOCALAPPDATA%\SteamUnified）。
# resources\Caddyfile 只当模板，永远是相对路径 `output file access.log`，不再被 Caddy 直接使用，
# 因此安装目录（可能只读）不会被写脏；read_log 的未知 kind 回落目标也正是 runtime_dir\access.log。
$script:RuntimeCaddyfile = Join-Path $script:StateDir "Caddyfile.runtime"
$script:RuntimeAccessLog = Join-Path $script:StateDir "access.log"
$script:HostsFile = if ($HostsFile) { $HostsFile } else { Join-Path $env:SystemRoot "System32\drivers\etc\hosts" }
$script:CaThumb   = "7267A3CF9810C3C41E2F0F2DF530A07500F3EA4C"
$script:TaskName  = "SteamProxyAutostart"
$script:BeginMark = "# === SteamCommunity BEGIN ==="   # spec §6.1：社区段固定 marker
$script:EndMark   = "# === SteamCommunity END ==="
# 历史 marker：老版本写过 SteamProxy 段，升级后必须顺手清掉，否则出现孤儿块
$script:LegacyBegin = "# === SteamProxy BEGIN ==="
$script:LegacyEnd   = "# === SteamProxy END ==="
$script:OldMarkA  = "# === Steam Community"
$script:OldMarkB  = "# === end Steam Community ==="
$script:Domains   = @("steamcommunity.com", "www.steamcommunity.com")
# F2：CA 回滚结果（供 SteamOne 汇总）；-1 = 本次没做过移除
$script:CaRemoved = -1
$script:CaAfter   = -1
# K3（spec v1.1 §4.5/§6.4）：enable 开始前证书是否已存在。只有 0 才允许 disable 删除，
# 1 一律保留（用户自己装的 / 别的工具装的 / 上次 enable 遗留都算「已存在」）。
$script:CaWasPresent = -1
$script:CaGuardDone  = $false
$script:CaStateFile = Join-Path $env:LOCALAPPDATA 'SteamUnified\ca-state.txt'
$script:CaProbeErr = ''
# F6②：本通道 enable 失败后是否已回滚（1=本进程起的 Caddy/装的证书/写的 hosts 已全部撤掉）
$script:SpRollback = 0
$script:HostsErr = ''
$script:CaWasInstalled = -1
$script:CaddyErr = ''
# spec v1.1.2 §4.5：disable 的可判定结论。SP_CODE 只在验收相关动作里输出。
$script:SpCode = ''
$script:SpHint = ''

# ==================== 日志 ====================
function Log {
    param([string]$Message, [string]$Color = "Gray")
    $ts = Get-Date -Format "HH:mm:ss"
    if ($script:logBox) {
        $script:logBox.SelectionStart = $script:logBox.TextLength
        $script:logBox.SelectionLength = 0
        switch ($Color) {
            "Green"  { $script:logBox.SelectionColor = [System.Drawing.Color]::FromArgb(120, 220, 140) }
            "Red"    { $script:logBox.SelectionColor = [System.Drawing.Color]::FromArgb(255, 120, 120) }
            "Yellow" { $script:logBox.SelectionColor = [System.Drawing.Color]::FromArgb(240, 200, 100) }
            "Cyan"   { $script:logBox.SelectionColor = [System.Drawing.Color]::FromArgb(120, 200, 240) }
            default  { $script:logBox.SelectionColor = [System.Drawing.Color]::FromArgb(200, 200, 205) }
        }
        $script:logBox.AppendText("[$ts] $Message`r`n")
        $script:logBox.SelectionStart = $script:logBox.TextLength
        $script:logBox.ScrollToCaret()
        [System.Windows.Forms.Application]::DoEvents()
    } else {
        $cc = "Gray"
        switch ($Color) {
            "Green"  { $cc = "Green" }
            "Red"    { $cc = "Red" }
            "Yellow" { $cc = "Yellow" }
            "Cyan"   { $cc = "Cyan" }
        }
        Write-Host "[$ts] $Message" -ForegroundColor $cc
    }
}

# ==================== 443 监听归属 ====================

# 环回绑定（127.0.0.0/8、::1）和 IPv6 通配 :: 都不与 Caddy 的 443 抢用：
# 下载中继固定绑 127.0.0.10:443，Caddy 绑通配 :443，两者在 Windows 上可共存（F3）。
function Test-LoopbackListenAddress([string]$Addr) {
    if (-not $Addr) { return $false }
    if ($Addr -eq '::' -or $Addr -eq '::1') { return $true }
    if ($Addr -like '127.*') { return $true }
    return $false
}

# 外部占用：只认非环回、非 IPv6 通配的监听；自家 Caddy / 下载中继都不算冲突
function Get-Foreign443Listeners {
    $out = @()
    foreach ($c in @(Get-NetTCPConnection -LocalPort 443 -State Listen -ErrorAction SilentlyContinue)) {
        if (Test-LoopbackListenAddress ([string]$c.LocalAddress)) { continue }
        $out += $c
    }
    return $out
}

# 只有 caddy 进程自己持有的 443 监听才算「社区 443 就绪」；
# 否则中继的 127.0.0.10:443 会让状态看起来是绿的（t5 的 443=1/Caddy=0 误报来源）。
function Get-Caddy443Listeners {
    $ids = @(Get-Process -Name "caddy" -ErrorAction SilentlyContinue | ForEach-Object { [int]$_.Id })
    if ($ids.Count -eq 0) { return @() }
    return @(Get-NetTCPConnection -LocalPort 443 -State Listen -ErrorAction SilentlyContinue |
             Where-Object { $ids -contains [int]$_.OwningProcess })
}

# ==================== 状态检测 ====================

# F2：原实现用 Get-ChildItem Cert:（在部分会话里静默返回空，导致 SP_CA 恒 0），
# 改用 X509Store 只读枚举，并同时认 Caddy root.crt 自身的指纹（Caddy 重新生成过也能识别）。
function Get-RootCrtThumbprint {
    try {
        $p = Join-Path $env:APPDATA "Caddy\pki\authorities\local\root.crt"
        if (-not (Test-Path -LiteralPath $p)) { return '' }
        $cert = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2($p)
        return [string]$cert.Thumbprint
    } catch { return '' }
}

function Test-RootCaInstalled {
    $want = @($script:CaThumb)
    $rt = Get-RootCrtThumbprint
    if ($rt) { $want += $rt }
    $store = $null
    try {
        $store = New-Object System.Security.Cryptography.X509Certificates.X509Store("Root", "LocalMachine")
        $store.Open([System.Security.Cryptography.X509Certificates.OpenFlags]::ReadOnly)
        foreach ($c in $store.Certificates) {
            foreach ($w in $want) {
                if ($w -and [string]::Equals([string]$c.Thumbprint, [string]$w, [StringComparison]::OrdinalIgnoreCase)) { return $true }
            }
        }
        return $false
    } catch {
        # 商店打不开时退回 Cert: 提供程序（两者结果通常一致）
        try {
            foreach ($c in @(Get-ChildItem Cert:\LocalMachine\Root -ErrorAction SilentlyContinue)) {
                foreach ($w in $want) {
                    if ($w -and [string]::Equals([string]$c.Thumbprint, [string]$w, [StringComparison]::OrdinalIgnoreCase)) { return $true }
                }
            }
        } catch { }
        return $false
    } finally {
        if ($store) { try { $store.Close() } catch { } }
    }
}

# K3：把「enable 前是否已存在」落盘，disable 才知道该不该删（进程间无内存可传）。
function Read-CaWasPresent {
    if (-not (Test-Path -LiteralPath $script:CaStateFile)) { return -1 }
    try {
        $t = ([IO.File]::ReadAllText($script:CaStateFile, [Text.Encoding]::UTF8)).Trim()
        if ($t -eq '0' -or $t -eq '1') { return [int]$t }
    } catch { }
    return -1
}
function Write-CaWasPresent([int]$v) {
    try {
        $dir = Split-Path -Parent $script:CaStateFile
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        [IO.File]::WriteAllText($script:CaStateFile, [string]$v, (New-Object Text.UTF8Encoding($false)))
    } catch { }
}

function Get-ProxyStatus {
    $caddyProc = @(Get-Process -Name "caddy" -ErrorAction SilentlyContinue)
    $listening = (@(Get-Caddy443Listeners).Count -gt 0)
    $hostsOn = $false
    if (Test-Path $script:HostsFile) {
        $raw = Read-HostsTextPreserved
        if ($null -ne $raw) {
            foreach ($d in $script:Domains) {
                if ($raw -match ('(?m)^\s*127\.0\.0\.1\s+' + [regex]::Escape($d) + '\s*$')) { $hostsOn = $true }
            }
        }
    }
    $caOn = Test-RootCaInstalled
    $taskState = "none"
    try {
        $t = Get-ScheduledTask -TaskName $script:TaskName -ErrorAction SilentlyContinue
        if ($t) { $taskState = [string]$t.State }
    } catch { }

    $pidText = ""
    if ($caddyProc.Count -gt 0) { $pidText = ($caddyProc.Id -join ",") }

    [pscustomobject]@{
        CaddyRunning = ($caddyProc.Count -gt 0)
        CaddyPid     = $pidText
        Listening    = $listening
        HostsOn      = $hostsOn
        CaOn         = $caOn
        TaskState    = $taskState
    }
}

function Set-StatusLabel {
    param($Label, [string]$Name, [bool]$Ok, [string]$Detail)
    if ($null -eq $Label) { return }
    $mark = "O"
    if ($Ok) { $mark = "*" }
    $Label.Text = ("{0}  {1}  {2}" -f $mark, $Name, $Detail)
    if ($Ok) { $Label.ForeColor = [System.Drawing.Color]::FromArgb(120, 220, 140) }
    else     { $Label.ForeColor = [System.Drawing.Color]::FromArgb(150, 150, 158) }
}

function Refresh-Status {
    $s = Get-ProxyStatus
    $d1 = if ($s.CaddyRunning) { "运行中 PID " + $s.CaddyPid } else { "未运行" }
    $d2 = if ($s.HostsOn) { "已指向 127.0.0.1" } else { "未生效" }
    $d3 = if ($s.CaOn) { "已信任" } else { "未安装" }
    $d4 = if ($s.Listening) { "监听中" } else { "未监听" }
    Set-StatusLabel $script:lblCaddy "Caddy"  $s.CaddyRunning $d1
    Set-StatusLabel $script:lblHosts "hosts"  $s.HostsOn      $d2
    Set-StatusLabel $script:lblCa    "证书"   $s.CaOn         $d3
    Set-StatusLabel $script:lblPort  "443"    $s.Listening    $d4

    if ($null -ne $script:lblOverall) {
        if ($s.CaddyRunning -and $s.HostsOn -and $s.CaOn -and $s.Listening) {
            $script:lblOverall.Text = "已开启 — 社区走本机直连"
            $script:lblOverall.ForeColor = [System.Drawing.Color]::FromArgb(120, 220, 140)
        } elseif ((-not $s.CaddyRunning) -and (-not $s.HostsOn)) {
            $script:lblOverall.Text = "已关闭 — 社区走系统默认网络"
            $script:lblOverall.ForeColor = [System.Drawing.Color]::FromArgb(150, 150, 158)
        } else {
            $script:lblOverall.Text = "状态不完整 — 建议重新点「开启」或「关闭」"
            $script:lblOverall.ForeColor = [System.Drawing.Color]::FromArgb(240, 200, 100)
        }
    }
    return $s
}

# ==================== Caddy 进程 ====================
# F17/t27：把 resources\Caddyfile 当模板，生成运行期配置：
#   - `output file access.log`（相对）替换成绝对路径 <StateDir>\access.log；
#   - 先写 <RuntimeCaddyfile>.tmp.<pid> 再 Move-Item -Force，并发 enable 也不会读到半截配置；
#   - 模板本身永不改写（resources 下字节不变）。
# 返回生成的配置文件路径；失败时返回 $null 并把原因写进 $script:CaddyErr。
function New-RuntimeCaddyfile {
    $text = ''
    try {
        $text = [IO.File]::ReadAllText($script:Caddyfile, [Text.Encoding]::UTF8)
    } catch {
        $script:CaddyErr = '读取 Caddyfile 模板失败：' + $_.Exception.Message
        Log ('读取 Caddyfile 模板失败：' + $_.Exception.Message) "Red"
        return $null
    }
    # Windows 路径统一成正斜杠并加引号，Caddy 在 Windows 上两种分隔符都认，正斜杠不需要转义。
    $absLog = $script:RuntimeAccessLog.Replace('\', '/')
    $replacement = '${1}"' + $absLog + '"'
    $rx = [regex]'(?m)^([ \t]*output[ \t]+file[ \t]+).*$'
    $hits = $rx.Matches($text).Count
    if ($hits -lt 1) {
        $script:CaddyErr = 'Caddyfile 模板里找不到 "output file" 指令，无法改写到运行期目录'
        Log $script:CaddyErr "Red"
        return $null
    }
    $newText = $rx.Replace($text, $replacement, $hits)
    $tmp = $script:RuntimeCaddyfile + '.tmp.' + $PID
    try {
        $dir = Split-Path -Parent $script:RuntimeCaddyfile
        if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        [IO.File]::WriteAllText($tmp, $newText, (New-Object Text.UTF8Encoding($false)))
        Move-Item -LiteralPath $tmp -Destination $script:RuntimeCaddyfile -Force
    } catch {
        try { if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force } } catch { }
        $script:CaddyErr = '写运行期 Caddyfile 失败：' + $_.Exception.Message
        Log $script:CaddyErr "Red"
        return $null
    }
    Write-SpLog ('runtime caddyfile -> ' + $script:RuntimeCaddyfile + ' (access log ' + $absLog + ')')
    return $script:RuntimeCaddyfile
}

# 清掉生成的运行期配置与历史 .tmp 残留（disable / 回滚时调用）。
function Remove-RuntimeCaddyfile {
    try { if (Test-Path -LiteralPath $script:RuntimeCaddyfile) { Remove-Item -LiteralPath $script:RuntimeCaddyfile -Force } } catch { }
    try {
        $dir = Split-Path -Parent $script:RuntimeCaddyfile
        $leaf = Split-Path -Leaf $script:RuntimeCaddyfile
        if ($dir -and (Test-Path -LiteralPath $dir)) {
            Get-ChildItem -LiteralPath $dir -Filter ($leaf + '.tmp.*') -File -ErrorAction SilentlyContinue |
                Remove-Item -Force -ErrorAction SilentlyContinue
        }
    } catch { }
}

function Start-CaddyService {
    $existing = @(Get-Process -Name "caddy" -ErrorAction SilentlyContinue)
    if ($existing.Count -gt 0) {
        Log ("Caddy 已在运行 (PID " + ($existing.Id -join ",") + ")") "Cyan"
        return $true
    }
    if (-not (Test-Path $script:CaddyExe))  { $script:CaddyErr = '找不到 caddy.exe'; Log ("找不到 caddy.exe：" + $script:CaddyExe) "Red"; return $false }
    if (-not (Test-Path $script:Caddyfile)) { $script:CaddyErr = '找不到 Caddyfile'; Log ("找不到 Caddyfile：" + $script:Caddyfile) "Red"; return $false }

    # F17：先落运行期配置，再起 caddy；起不来时错误原因要可读（CaddyErr）。
    $cfg = New-RuntimeCaddyfile
    if (-not $cfg) {
        if (-not $script:CaddyErr) { $script:CaddyErr = '生成运行期 Caddyfile 失败' }
        return $false
    }

    # F3：只对非自家、非环回地址的 443 监听报冲突；下载中继的 127.0.0.10:443
    # 和 Caddy 的通配 :443 可以共存，不能因为「看到任意 443 监听」就拒绝启动。
    $busy = @(Get-Foreign443Listeners)
    if ($busy.Count -gt 0) {
        $ownerPid = ($busy | Select-Object -First 1).OwningProcess
        $owner = "?"
        try { $owner = (Get-Process -Id $ownerPid -ErrorAction SilentlyContinue).ProcessName } catch { }
        $script:CaddyErr = ('443 被 PID ' + $ownerPid + ' (' + $owner + ') 占用')
        Log ("443 已被其他程序占用：PID " + $ownerPid + " (" + $owner + ")，请先关掉该程序") "Red"
        return $false
    }

    try {
        # 挂起根因：ProcessStartInfo 一旦 RedirectStandardOutput/Error，.NET 会以
        # bInheritHandles=TRUE 起进程，caddy 会顺手继承调用方（SteamOne）的 stdout
        # 管道；SteamOne 的 ReadToEnd 永远等不到 EOF，一键开启就卡死在这里。
        # 改成 ShellExecute 起独立进程：不继承句柄，也不占管道。
        $saved = @{}
        foreach ($k in @("HTTP_PROXY","HTTPS_PROXY","http_proxy","https_proxy","NO_PROXY","no_proxy","ALL_PROXY","all_proxy")) {
            $saved[$k] = [Environment]::GetEnvironmentVariable($k)
            [Environment]::SetEnvironmentVariable($k, $null)
        }
        try {
            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = $script:CaddyExe
            # F17：跑运行期配置；工作目录不再用安装目录（resources 可能只读），改运行期目录。
            $psi.Arguments = "run --config `"$cfg`""
            $psi.WorkingDirectory = $script:StateDir
            $psi.UseShellExecute = $true
            $psi.WindowStyle = 'Hidden'
            $proc = [System.Diagnostics.Process]::Start($psi)
        } finally {
            foreach ($k in $saved.Keys) { [Environment]::SetEnvironmentVariable($k, $saved[$k]) }
        }
        Log ("已启动 Caddy (PID " + $proc.Id + ")，等待就绪 ...") "Cyan"

        for ($i = 0; $i -lt 20; $i++) {
            Start-Sleep -Milliseconds 400
            if ($proc.HasExited) {
                $script:CaddyErr = 'Caddy 启动后立即退出（退出码 ' + $proc.ExitCode + '；配置 ' + $cfg + '）'
                Log ("Caddy 启动后立即退出（退出码 " + $proc.ExitCode + "；独立进程无 stderr 捕获，配置 " + $cfg + "）") "Red"
                return $false
            }
            if (@(Get-Caddy443Listeners).Count -gt 0) {
                Log "443 已监听" "Green"
                return $true
            }
        }
        Log "等待 443 监听超时（进程仍在，可稍后刷新状态）" "Yellow"
        return $true
    } catch {
        $script:CaddyErr = '启动 Caddy 失败：' + $_.Exception.Message
        Log ("启动 Caddy 失败：" + $_.Exception.Message) "Red"
        return $false
    }
}

function Stop-CaddyService {
    $procs = @(Get-Process -Name "caddy" -ErrorAction SilentlyContinue)
    if ($procs.Count -eq 0) { Log "Caddy 未在运行" "Gray"; return $true }
    foreach ($p in $procs) {
        try {
            Stop-Process -Id $p.Id -Force -ErrorAction Stop
            Log ("已停止 Caddy (PID " + $p.Id + ")") "Cyan"
        } catch {
            Log ("停止 PID " + $p.Id + " 失败：" + $_.Exception.Message) "Red"
        }
    }
    try { Stop-ScheduledTask -TaskName $script:TaskName -ErrorAction SilentlyContinue } catch { }
    try { Stop-ScheduledTask -TaskName "SteamCommunityCaddy" -ErrorAction SilentlyContinue } catch { }
    Start-Sleep -Milliseconds 600
    return (@(Get-Process -Name "caddy" -ErrorAction SilentlyContinue).Count -eq 0)
}

# ==================== 根证书 ====================
function Enable-RootCA {
    $caOk = $false
    try {
        $caOk = [bool](Get-ChildItem Cert:\LocalMachine\Root -ErrorAction SilentlyContinue |
                       Where-Object { $_.Thumbprint -eq $script:CaThumb })
    } catch { }
    if ($caOk) { Log "根证书已信任，跳过" "Gray"; return $true }

    $rootCrt = Join-Path $env:APPDATA "Caddy\pki\authorities\local\root.crt"
    if (-not (Test-Path $rootCrt)) {
        Log "未找到 Caddy 根证书，先让 Caddy 生成一次 ..." "Yellow"
        Start-CaddyService | Out-Null
        Start-Sleep -Seconds 2
    }
    if (-not (Test-Path $rootCrt)) {
        Log ("仍找不到 " + $rootCrt + "，无法安装证书") "Red"
        return $false
    }
    try {
        $cert = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2($rootCrt)
        $store = New-Object System.Security.Cryptography.X509Certificates.X509Store("Root", "LocalMachine")
        $store.Open("ReadWrite")
        $store.Add($cert)
        $store.Close()
        Log ("根证书已装入 LocalMachine\Root：" + $cert.Subject) "Green"
        return $true
    } catch {
        Log ("安装根证书失败：" + $_.Exception.Message) "Red"
        return $false
    }
}

function Disable-RootCA {
    # F2：disable 要能真正回滚 CA，且可重入（证书不在时也算成功）。
    # 认两个指纹：脚本内置 CaThumb（安装时的记录）与 Caddy root.crt 当前指纹
    # （Caddy 重新生成过根证书时前者会过期）。
    $script:CaRemoved = 0
    $want = @($script:CaThumb)
    $rt = Get-RootCrtThumbprint
    if ($rt) { $want += $rt }
    $store = $null
    try {
        $store = New-Object System.Security.Cryptography.X509Certificates.X509Store("Root", "LocalMachine")
        $store.Open("ReadWrite")
        $found = @()
        foreach ($c in $store.Certificates) {
            foreach ($w in $want) {
                if ($w -and [string]::Equals([string]$c.Thumbprint, [string]$w, [StringComparison]::OrdinalIgnoreCase)) {
                    $found += $c
                    break
                }
            }
        }
        foreach ($c in $found) {
            try { $store.Remove($c) } catch {
                Log ("删除根证书 " + $c.Thumbprint + " 失败：" + $_.Exception.Message) "Red"
            }
        }
        $script:CaRemoved = $found.Count
        if ($found.Count -gt 0) { Log ("已从系统删除 Caddy 根证书（" + $found.Count + " 张）") "Cyan" }
        else { Log "系统里没有该根证书" "Gray" }
    } catch {
        Log ("删除根证书失败：" + $_.Exception.Message) "Red"
        $script:CaProbeErr = $_.Exception.Message
    } finally {
        if ($store) { try { $store.Close() } catch { } }
    }
    # 回读确认，失败原因随 SP_CA_AFTER 暴露给上层
    $script:CaAfter = 1
    if (-not (Test-RootCaInstalled)) { $script:CaAfter = 0 }
    return ($script:CaAfter -eq 0)
}

# ==================== t49：证书健康检查与自愈 ====================
# 只读：枚举 Root 库里 Subject 含 Caddy 的证书（LocalMachine / CurrentUser 分开取）。
function Get-CaddyRootCerts([string]$Location) {
    $list = @()
    $store = $null
    try {
        $store = New-Object System.Security.Cryptography.X509Certificates.X509Store("Root", $Location)
        $store.Open("ReadOnly")
        foreach ($c in $store.Certificates) {
            if ([string]$c.Subject -match 'Caddy Local Authority') { $list += $c }
        }
    } catch { } finally {
        if ($store) { try { $store.Close() } catch { } }
    }
    return $list
}

# 只读：从本机 443 取叶子证书（SNI 用社区域名），拿到 Issuer / 指纹 / 证书对象。
function Get-LeafProbe([string]$Name) {
    $res = @{ Issuer = ''; Thumb = ''; Cert = $null; ChainCerts = @(); Err = '' }
    $tcp = $null; $ssl = $null
    $script:LeafChainCerts = $null
    try {
        $tcp = New-Object System.Net.Sockets.TcpClient
        $iar = $tcp.BeginConnect('127.0.0.1', 443, $null, $null)
        if (-not $iar.AsyncWaitHandle.WaitOne(1500)) { throw '连接本机 443 超时' }
        $tcp.EndConnect($iar)
        # 回调里把服务端发来的整条链（叶子/中间/根）抄下来：SslStream.RemoteCertificate 只有叶子，
        # 缺中间证书时离线 Build 会 PartialChain（Caddy 的叶子由 ECC Intermediate 签发）。
        $cb = [System.Net.Security.RemoteCertificateValidationCallback]{
            param($sender, $cert, $chain, $errors)
            try {
                if ($chain -and $chain.ChainElements) {
                    $script:LeafChainCerts = @($chain.ChainElements | ForEach-Object { $_.Certificate })
                }
            } catch { }
            return $true
        }
        $ssl = New-Object System.Net.Security.SslStream($tcp.GetStream(), $false, $cb)
        $ssl.AuthenticateAsClient($Name)
        # 用 SslStream.RemoteCertificate 取叶子：回调参数跨线程作用域不可靠（PS5.1 实测取到空 Issuer）。
        $leafObj = [System.Security.Cryptography.X509Certificates.X509Certificate2]$ssl.RemoteCertificate
        if ($leafObj) {
            $res.Issuer = [string]$leafObj.Issuer
            $res.Thumb = [string]$leafObj.Thumbprint
            $res.Cert = $leafObj
            $res.ChainCerts = @($script:LeafChainCerts)
        } else { $res.Err = '未取到叶子证书' }
    } catch { $res.Err = $_.Exception.Message } finally {
        if ($ssl) { try { $ssl.Dispose() } catch { } }
        if ($tcp) { try { $tcp.Close() } catch { } }
    }
    return $res
}

# t49-A：证书健康检查。判定顺序：root.crt 指纹 → LM/CU 是否命中 → 有效期 → 443 叶子链。
# 443 未监听时跳过叶子校验（不把「没开」误判成证书坏），Err 里注明。
function Get-CertHealth {
    $res = @{ Ok = 0; Thumb = ''; Source = 'missing'; Expires = ''; LeafIssuer = ''; Err = '' }
    $rootCrt = Join-Path $env:APPDATA 'Caddy\pki\authorities\local\root.crt'
    $fileThumb = ''
    try { $fileThumb = [string](Get-RootCrtThumbprint) } catch { }
    $lm = @(Get-CaddyRootCerts 'LocalMachine')
    $cu = @(Get-CaddyRootCerts 'CurrentUser')
    $eq = { param($c) ($fileThumb -and [string]::Equals([string]$c.Thumbprint, $fileThumb, [StringComparison]::OrdinalIgnoreCase)) }
    $lmHit = @($lm | Where-Object { & $eq $_ })
    $cuHit = @($cu | Where-Object { & $eq $_ })

    $inst = $null
    if ($lmHit.Count -gt 0) { $res.Source = 'lm'; $inst = $lmHit[0] }
    elseif ($cuHit.Count -gt 0) { $res.Source = 'cu'; $inst = $cuHit[0] }
    elseif (($lm.Count + $cu.Count) -eq 0) { $res.Source = 'missing' }
    else { $res.Source = 'mismatch'; $inst = @($lm + $cu)[0] }

    if ($fileThumb) { $res.Thumb = $fileThumb.Substring(0, [Math]::Min(12, $fileThumb.Length)) }
    elseif ($inst) { $t2 = [string]$inst.Thumbprint; $res.Thumb = $t2.Substring(0, [Math]::Min(12, $t2.Length)) }
    if ($inst) { $res.Expires = $inst.NotAfter.ToString('yyyy-MM-dd') }

    $errs = @()
    if ($res.Source -eq 'missing') { $errs += '系统根证书库中找不到 Caddy 根证书' }
    if ($res.Source -eq 'cu') { $errs += '根证书只在 CurrentUser\Root，其它进程可能不信任' }
    if ($res.Source -eq 'mismatch') { $errs += '系统里的 Caddy 根证书与 root.crt 指纹不一致（Caddy 数据目录可能被重建）' }

    $expOk = $true
    if ($inst) {
        if ($inst.NotAfter -le (Get-Date).AddDays(7)) { $expOk = $false; $errs += ('根证书将在 7 天内过期（' + $res.Expires + '）') }
    }
    $leafOk = $true
    # 只有 127.0.0.1:443 真能连上才做叶子校验：
    # caddy 可能绑在别的环回地址，外部加速器也可能占着 127.x 的其它地址，
    # 连不上就跳过（不把「没在服务」误判成证书坏）。
    $listening = $false
    try {
        $tc = New-Object System.Net.Sockets.TcpClient
        $iar = $tc.BeginConnect('127.0.0.1', 443, $null, $null)
        $listening = $iar.AsyncWaitHandle.WaitOne(600)
        if ($listening) { $tc.EndConnect($iar) }
        $tc.Close()
    } catch { $listening = $false }
    if ($listening -and (@(Get-Caddy443Listeners).Count -eq 0)) {
        # 有东西在 127.0.0.1:443 上，但不是 caddy：取到叶子也只做展示，不影响判定
        $listening = $true
    }
    if ($listening) {
        $probe = Get-LeafProbe 'steamcommunity.com'
        $res.LeafIssuer = $probe.Issuer
        if (-not $probe.Issuer) {
            if ($probe.Err -match '拒绝|refused|超时|timeout') {
                $errs += ('本机 443 无法完成 TLS 握手，已跳过叶子校验：' + $probe.Err)
            } else {
                $leafOk = $false
                $errs += ('无法从本机 443 取到叶子证书：' + $probe.Err)
            }
        } elseif ($probe.Issuer -notmatch 'Caddy Local Authority') {
            $leafOk = $false
            $errs += ('443 叶子证书的签发者不是 Caddy Local Authority（当前：' + $probe.Issuer + '）')
        } elseif ($inst -and $probe.Cert) {
            $chainOk = $false
            $chainWhy = ''
            try {
                $chain = New-Object System.Security.Cryptography.X509Certificates.X509Chain
                $chain.ChainPolicy.RevocationMode = [System.Security.Cryptography.X509Certificates.X509RevocationMode]::NoCheck
                $chain.ChainPolicy.VerificationFlags = [System.Security.Cryptography.X509Certificates.X509VerificationFlags]::AllowUnknownCertificateAuthority
                [void]$chain.ChainPolicy.ExtraStore.Add($inst)
                # 把服务端发来的中间证书也放进 ExtraStore，否则只有叶子时 Build 会因缺中间证书失败。
                $leafThumb = [string]$probe.Thumb
                foreach ($c in @($probe.ChainCerts)) {
                    try {
                        if ($c -and [string]$c.Thumbprint -ne $leafThumb) { [void]$chain.ChainPolicy.ExtraStore.Add($c) }
                    } catch { }
                }
                [void]$chain.Build($probe.Cert)
                foreach ($el in $chain.ChainElements) {
                    if ([string]::Equals([string]$el.Certificate.Thumbprint, $fileThumb, [StringComparison]::OrdinalIgnoreCase)) { $chainOk = $true }
                }
                if (-not $chainOk) {
                    $subs = @($chain.ChainElements | ForEach-Object { [string]$_.Certificate.Subject }) -join ' -> '
                    $chainWhy = '（实际链：' + $subs + '）'
                }
            } catch { $chainWhy = '（构建证书链异常：' + $_.Exception.Message + '）' }
            if (-not $chainOk) { $leafOk = $false; $errs += ('443 叶子证书无法链到系统里的 Caddy 根证书' + $chainWhy) }
        }
    } else {
        $errs += '443 未监听，已跳过叶子证书校验'
    }

    $ok = 0
    if ($res.Source -eq 'lm' -and $expOk -and $leafOk) { $ok = 1 }
    $res.Ok = $ok
    $res.Err = ($errs -join '；')
    return $res
}

# t49-B：修证书（需管理员）。以 root.crt 为准装进 LocalMachine\Root，
# 清掉 LM/CU 里其它 Caddy 根证书（绝不动非 Caddy 证书），再按需重启 Caddy。
# t65（F51）：「缺 ca-state.txt」与「Caddy 未运行 / 证书坏」是两件事，不能混成一个 stale 判据。
# 根证书确实在 LocalMachine 里而状态文件丢了时，补记为「enable 前已存在」（= 保守方向：
# 之后 disable 不会去删一张本来就在的证书），并让 heal 的 certfix 阶段能把它修回来。
function Restore-CaStateIfMissing {
    try {
        if (Test-Path -LiteralPath $script:CaStateFile) { return $false }
        if (-not (Test-RootCaInstalled)) { return $false }
        Write-CaWasPresent 1
        Write-SpLog 'certfix ca-state restored=1'
        Log '已补写 ca-state.txt（记录为 enable 前已存在）' 'Yellow'
        return $true
    } catch { return $false }
}

function Invoke-CertFix {
    $script:CertFixOk = 0
    $script:CertFixDetail = ''
    $h = Get-CertHealth
    if ($h.Ok -eq 1) {
        $script:CertFixOk = 1
        $script:CertFixDetail = '证书健康，无需修复'
        if (Restore-CaStateIfMissing) { $script:CertFixDetail = $script:CertFixDetail + '；已补写 ca-state.txt' }
        return
    }
    $rootCrt = Join-Path $env:APPDATA 'Caddy\pki\authorities\local\root.crt'
    if (-not (Test-Path -LiteralPath $rootCrt)) {
        $script:CertFixDetail = 'root.crt 不存在：' + $rootCrt
        return
    }
    $fileThumb = ''
    try { $fileThumb = [string](Get-RootCrtThumbprint) } catch { }
    if (-not $fileThumb) { $script:CertFixDetail = '无法读取 root.crt 指纹'; return }

    $steps = @()
    $lmHit = @(@(Get-CaddyRootCerts 'LocalMachine') | Where-Object { [string]::Equals([string]$_.Thumbprint, $fileThumb, [StringComparison]::OrdinalIgnoreCase) })
    if ($lmHit.Count -eq 0) {
        try {
            Import-Certificate -FilePath $rootCrt -CertStoreLocation 'Cert:\LocalMachine\Root' -ErrorAction Stop | Out-Null
            $steps += '已把 root.crt 装入 LocalMachine\Root'
        } catch {
            $script:CertFixDetail = '安装根证书失败：' + $_.Exception.Message
            return
        }
    }

    $removed = 0
    $cuBlocked = 0
    foreach ($loc in @('LocalMachine', 'CurrentUser')) {
        $store = $null
        try {
            $store = New-Object System.Security.Cryptography.X509Certificates.X509Store("Root", $loc)
            $store.Open("ReadWrite")
            $kill = @()
            foreach ($c in $store.Certificates) {
                if ([string]$c.Subject -notmatch 'Caddy Local Authority') { continue }
                # LocalMachine 是权威位置：只清指纹不一致的；CurrentUser 里的 Caddy 副本一律清掉，
                # 避免「同一张证书在 CU 叠了多份」继续让部分进程读到旧链。
                if ($loc -eq 'LocalMachine') {
                    if ([string]::Equals([string]$c.Thumbprint, $fileThumb, [StringComparison]::OrdinalIgnoreCase)) { continue }
                }
                $kill += $c
            }
            foreach ($c in $kill) {
                try { $store.Remove($c); $removed++ } catch { if ($loc -eq 'CurrentUser') { $cuBlocked++ } }
            }
        } catch { } finally {
            if ($store) { try { $store.Close() } catch { } }
        }
    }
    if ($removed -gt 0) { $steps += ('已清理其它 Caddy 根证书 ' + $removed + ' 张') }
    if ($cuBlocked -gt 0) { $steps += ('CurrentUser 中 ' + $cuBlocked + ' 张 Caddy 证书删除被系统拒绝（Access denied），LocalMachine 已一致，不影响信任') }

    if (@(Get-Process -Name "caddy" -ErrorAction SilentlyContinue).Count -gt 0) {
        Stop-CaddyService | Out-Null
        if (Start-CaddyService) { $steps += '已重启 Caddy 使新链生效' }
        else { $steps += ('Caddy 重启失败：' + $script:CaddyErr) }
    } else {
        $steps += 'Caddy 未运行，无需重启'
    }

    if (Restore-CaStateIfMissing) { $steps += '已补写 ca-state.txt' }
    $h2 = Get-CertHealth
    $script:CertFixOk = $h2.Ok
    if ($steps.Count -eq 0) { $steps += '无需改动' }
    $script:CertFixDetail = ($steps -join '；')
    if ($h2.Ok -ne 1 -and $h2.Err) { $script:CertFixDetail = $script:CertFixDetail + '；修复后仍不健康：' + $h2.Err }
}
# ==================== hosts ====================
function Get-HostsEncoding([byte[]]$Bytes) {
    if ($Bytes.Length -ge 3 -and $Bytes[0] -eq 239 -and $Bytes[1] -eq 187 -and $Bytes[2] -eq 191) {
        return @{ Enc = (New-Object Text.UTF8Encoding($true)); Skip = 3 }
    }
    if ($Bytes.Length -ge 2 -and $Bytes[0] -eq 255 -and $Bytes[1] -eq 254) {
        return @{ Enc = [Text.Encoding]::Unicode; Skip = 2 }
    }
    if ($Bytes.Length -ge 2 -and $Bytes[0] -eq 254 -and $Bytes[1] -eq 255) {
        return @{ Enc = [Text.Encoding]::BigEndianUnicode; Skip = 2 }
    }
    $enc = $null
    try {
        $acp = [int][Globalization.CultureInfo]::CurrentCulture.TextInfo.ANSICodePage
        if ($acp -gt 0) { $enc = [Text.Encoding]::GetEncoding($acp) }
    } catch { }
    if ($null -eq $enc) { $enc = [Text.Encoding]::UTF8 }
    return @{ Enc = $enc; Skip = 0 }
}

function Read-HostsTextPreserved {
    if (-not (Test-Path $script:HostsFile)) { return "" }
    try {
        $bytes = [IO.File]::ReadAllBytes($script:HostsFile)
        $info = Get-HostsEncoding $bytes
        return $info.Enc.GetString($bytes, [int]$info.Skip, $bytes.Length - [int]$info.Skip)
    } catch { return "" }
}
function Write-HostsFile {
    param([string]$Content)
    # spec H3/H7：按原文件 BOM 判定编码、写同一编码；清只读位、写完恢复
    $enc = New-Object Text.UTF8Encoding($false)
    try {
        if (Test-Path $script:HostsFile) {
            $bytes = [IO.File]::ReadAllBytes($script:HostsFile)
            $enc = (Get-HostsEncoding $bytes).Enc
        }
    } catch { }
    $lastErr = $null
    for ($i = 0; $i -lt 8; $i++) {
        $wasReadOnly = $false
        try {
            $item = Get-Item -LiteralPath $script:HostsFile -Force -ErrorAction Stop
            if ($item.IsReadOnly) { $wasReadOnly = $true; $item.IsReadOnly = $false }
        } catch { }
        try {
            [IO.File]::WriteAllText($script:HostsFile, $Content, $enc)
            return $true
        } catch {
            $lastErr = $_
            Start-Sleep -Milliseconds 500
        } finally {
            if ($wasReadOnly) {
                try { (Get-Item -LiteralPath $script:HostsFile -Force).IsReadOnly = $true } catch { }
            }
        }
    }
    $m = "unknown"
    if ($lastErr) { $m = $lastErr.Exception.Message }
    $script:HostsErr = '写 hosts 失败（8 次重试）：' + $m
    Log ("写 hosts 失败：" + $m) "Red"
    return $false
}

# 中继未就绪时绝不写块（I-7 / H12）：hosts 指向一个没人监听的 443 比不写更糟
function Test-CommunityReady {
    $running = @(Get-Process -Name "caddy" -ErrorAction SilentlyContinue).Count -gt 0
    $listen = (@(Get-Caddy443Listeners).Count -gt 0)
    if (-not $running) { Log "Caddy 未运行：按 I-7 跳过 hosts 写入" "Yellow"; return $false }
    if (-not $listen)  { Log "Caddy 未监听 443：按 I-7 跳过 hosts 写入" "Yellow"; return $false }
    return $true
}

$script:HostsBlockErr = ''
function Remove-MarkerBlock([string]$Text, [string]$Begin, [string]$End, [string]$MetaKind = '', [string]$MetaDir = '', [bool]$ReclaimSeparator = $true) {
    # H11/回归：块外字节必须原样保留。只删「块 + 块尾一个换行 + 块前紧邻的一个
    # 分隔换行」（Set-HostsOn 写入时正好补了一个），不做任何 TrimEnd 归一化。
    # F30：实现统一到 hosts-util.Remove-HostsBlockText；加载不到时退回同规则本地实现。
    $exactCmd = Get-Command Remove-HostsBlockExact -ErrorAction SilentlyContinue
    if ($MetaKind -and $exactCmd) {
        $ex = Remove-HostsBlockExact -Text $Text -Begin $Begin -End $End -Kind $MetaKind -StateDir $MetaDir -ReclaimSeparator:$ReclaimSeparator
        if ($ex.Err) { $script:HostsBlockErr = [string]$ex.Err }
        return ([string]$ex.Text)
    }
    $cmd = Get-Command Remove-HostsBlockText -ErrorAction SilentlyContinue
    if ($cmd) { return (Remove-HostsBlockText -Text $Text -Begin $Begin -End $End -ReclaimSeparator $ReclaimSeparator -ReclaimAtEofOnly $false) }
    $t = $Text
    while ($true) {
        $i = $t.IndexOf($Begin, [StringComparison]::Ordinal)
        if ($i -lt 0) { break }
        $j = $t.IndexOf($End, $i, [StringComparison]::Ordinal)
        if ($j -ge 0) { $e = $j + $End.Length } else { $e = $t.Length }
        if ($e -lt $t.Length -and $t.Substring($e).StartsWith("`r`n")) { $e += 2 }
        elseif ($e -lt $t.Length -and $t[$e] -eq "`n") { $e += 1 }
        $s = $i
        $twoNl = ($s -ge 4 -and $t.Substring($s - 4, 4) -eq "`r`n`r`n") -or ($s -ge 2 -and $t.Substring($s - 2, 2) -eq "`n`n")
        if ($ReclaimSeparator -and ($e -ge $t.Length -or $twoNl)) {
            if ($s -ge 2 -and $t.Substring($s - 2, 2) -eq "`r`n") { $s -= 2 }
            elseif ($s -ge 1 -and $t[$s - 1] -eq "`n") { $s -= 1 }
        }
        $t = $t.Remove($s, $e - $s)
    }
    return $t
}
function Remove-HostsMarkers([string]$Text, [string]$MetaKind = '', [string]$MetaDir = '', [bool]$ReclaimSeparator = $true) {
    $out = $Text
    $first = $true
    foreach ($pair in @(@($script:BeginMark, $script:EndMark), @($script:LegacyBegin, $script:LegacyEnd), @($script:OldMarkA, $script:OldMarkB))) {
        if ($first) {
            $out = Remove-MarkerBlock $out $pair[0] $pair[1] $MetaKind $MetaDir $ReclaimSeparator
            $first = $false
        } else {
            $out = Remove-MarkerBlock $out $pair[0] $pair[1]
        }
    }
    return $out
}

function Backup-HostsFile {
    try {
        if (-not (Test-Path $script:HostsFile)) { return }
        $bak = Join-Path $script:StateDir ("hosts.bak." + (Get-Date -Format "yyyyMMdd-HHmmss"))
        Copy-Item -LiteralPath $script:HostsFile -Destination $bak -Force -ErrorAction SilentlyContinue
        # 只保留最近 5 份
        $all = @(Get-ChildItem -Path (Join-Path $script:StateDir "hosts.bak.*") -File -ErrorAction SilentlyContinue |
                 Sort-Object LastWriteTime -Descending)
        if ($all.Count -gt 5) { $all | Select-Object -Skip 5 | ForEach-Object { Remove-Item $_.FullName -Force -ErrorAction SilentlyContinue } }
    } catch { }
}

function Set-HostsOn {
    # F6②：返回布尔值，让调用方能在「没写成」时回滚刚起的 Caddy 与刚装的证书。
    $script:HostsErr = ''
    if ($DryRun) { Log "DryRun：跳过 hosts 写入（计划写入 127.0.0.1 社区段）" "Yellow"; return $true }
    if (-not (Test-CommunityReady)) {
        $script:HostsErr = '中继未就绪（Caddy 未运行或 443 未监听）'
        return $false
    }
    $raw = ""
    if (Test-Path $script:HostsFile) {
        $raw = Read-HostsTextPreserved
    }
    if ($null -eq $raw) { $raw = "" }

    # H5：写前快照（含兄弟段与块外全部字节），写后逐字节比对
    $rawBefore = $raw
    $script:HostsBlockErr = ''
    $metaOn = $null
    if (Get-Command Read-HostsWriteMeta -ErrorAction SilentlyContinue) { $metaOn = Read-HostsWriteMeta $script:StateDir 'community' }
    $reclaimOn = $true
    if ($metaOn) { $reclaimOn = ([int]$metaOn.SepAdded -eq 1) }
    $raw = Remove-HostsMarkers $raw -MetaKind 'community' -MetaDir $script:StateDir -ReclaimSeparator:$reclaimOn
    if (Get-Command Remove-HostsWriteMeta -ErrorAction SilentlyContinue) { Remove-HostsWriteMeta $script:StateDir 'community' }
    Backup-HostsFile

    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine($script:BeginMark)
    foreach ($d in $script:Domains) { [void]$sb.AppendLine("127.0.0.1 " + $d) }
    [void]$sb.AppendLine($script:EndMark)

    $eol = "`r`n"
    if ($raw -and -not $raw.Contains("`r`n")) { $eol = "`n" }
    # H11：不 TrimEnd，原样保留块外字节；On 固定补一个分隔换行，Off 对称删掉。
    $new = if ($raw) { $raw + $eol + $sb.ToString() } else { $sb.ToString() }
    if (-not (Write-HostsFile $new)) { return $false }
    $back = ''
    try { $back = Read-HostsTextPreserved } catch { }
    if (-not $back -or -not $back.Contains($script:BeginMark)) {
        $script:HostsErr = '写入后回读未见社区段'
        Log "hosts 写入后回读未见社区段" "Red"
        return $false
    }
    # K2 / H5：兄弟段（CM / 下载）必须逐字节不变，否则本通道算失败
    $sib = Test-HostsSiblingUnchanged -Before $rawBefore -After $back -SelfKind 'community'
    if (-not $sib.Ok) {
        $script:HostsErr = $sib.Err
        Log $sib.Err "Red"
        return $false
    }
    if (Get-Command Save-HostsWriteMeta -ErrorAction SilentlyContinue) {
        [void](Save-HostsWriteMeta -StateDir $script:StateDir -Kind 'community' -SepAdded ([bool]($raw.Length -gt 0)) -BaseText $raw)
    }
    Log "hosts 已写入（127.0.0.1 -> steamcommunity.com / www）" "Green"
    try { ipconfig /flushdns | Out-Null } catch { }
    return $true
}

function Set-HostsOff {
    if ($DryRun) { Log "DryRun：跳过 hosts 清理" "Yellow"; return }
    if (-not (Test-Path $script:HostsFile)) { return }
    $raw = Read-HostsTextPreserved
    if ($null -eq $raw) { return }
    $orig = $raw
    $script:HostsBlockErr = ''
    $metaOff = $null
    if (Get-Command Read-HostsWriteMeta -ErrorAction SilentlyContinue) { $metaOff = Read-HostsWriteMeta $script:StateDir 'community' }
    $reclaimOff = $true
    if ($metaOff) { $reclaimOff = ([int]$metaOff.SepAdded -eq 1) }
    $raw = Remove-HostsMarkers $raw -MetaKind 'community' -MetaDir $script:StateDir -ReclaimSeparator:$reclaimOff
    foreach ($d in $script:Domains) {
        # 只删「整行映射」，行尾最多吃掉一个换行，避免把随后的空行也删掉。
        $raw = [regex]::Replace($raw, ('(?m)^[ \t]*127\.0\.0\.1[ \t]+' + [regex]::Escape($d) + '[ \t]*\r?\n?'), '')
    }
    if ($raw -ne $orig) {
        Backup-HostsFile
        if (Write-HostsFile $raw) {
            $backOff = ''
            try { $backOff = Read-HostsTextPreserved } catch { }
            $sibOff = Test-HostsSiblingUnchanged -Before $orig -After $backOff -SelfKind 'community'
            if (-not $sibOff.Ok) {
                $script:HostsErr = $sibOff.Err
                Log $sibOff.Err "Red"
                return
            }
            if ($script:HostsBlockErr) { $script:HostsErr = [string]$script:HostsBlockErr; Log $script:HostsErr "Red" }
            if (Get-Command Remove-HostsWriteMeta -ErrorAction SilentlyContinue) { Remove-HostsWriteMeta $script:StateDir 'community' }
            Log "hosts 中的 Steam 条目已清除" "Cyan"
            try { ipconfig /flushdns | Out-Null } catch { }
        } else {
            Log "hosts 清理失败（详见上面的写入错误）" "Red"
        }
    } else {
        Log "hosts 里没有需要清理的条目" "Gray"
    }
}
# ==================== 开机自启 ====================
function Register-Autostart {
    try {
        foreach ($oldName in @("SteamCommunityCaddy")) {
            $ot = Get-ScheduledTask -TaskName $oldName -ErrorAction SilentlyContinue
            if ($ot) {
                Stop-ScheduledTask -TaskName $oldName -ErrorAction SilentlyContinue
                Unregister-ScheduledTask -TaskName $oldName -Confirm:$false -ErrorAction SilentlyContinue
                Log ("已删除旧版自启任务 " + $oldName) "Cyan"
            }
        }
        $existing = Get-ScheduledTask -TaskName $script:TaskName -ErrorAction SilentlyContinue
        if ($existing) { Log ("自启任务已存在（" + $existing.State + "）") "Gray"; return }
        # F17：自启也跑运行期配置、工作目录也在运行期目录，避免开机第一条日志又写回安装目录。
        $inner = 'cd /d "' + $script:StateDir + '" && "' + $script:CaddyExe + '" run --config "' + $script:RuntimeCaddyfile + '"'
        $action = New-ScheduledTaskAction -Execute "cmd.exe" -Argument ('/c ' + $inner)
        $trigger = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
        $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
                        -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 3 `
                        -RestartInterval (New-TimeSpan -Minutes 1) -MultipleInstances IgnoreNew
        $p = New-ScheduledTaskPrincipal -UserId ($env:USERDOMAIN + "\" + $env:USERNAME) -LogonType Interactive -RunLevel Highest
        Register-ScheduledTask -TaskName $script:TaskName -Action $action -Trigger $trigger -Settings $settings -Principal $p -Force | Out-Null
        Log ("已注册开机自启任务：" + $script:TaskName) "Green"
    } catch {
        Log ("注册自启任务失败：" + $_.Exception.Message) "Yellow"
    }
}

function Unregister-Autostart {
    try {
        $removed = 0
        foreach ($tn in @($script:TaskName, "SteamCommunityCaddy")) {
            $t = Get-ScheduledTask -TaskName $tn -ErrorAction SilentlyContinue
            if ($t) {
                Stop-ScheduledTask -TaskName $tn -ErrorAction SilentlyContinue
                Unregister-ScheduledTask -TaskName $tn -Confirm:$false -ErrorAction SilentlyContinue
                $removed++
                Log ("已删除自启任务：" + $tn) "Cyan"
            }
        }
        if ($removed -eq 0) { Log "没有自启任务" "Gray" }
    } catch {
        Log ("删除自启任务失败：" + $_.Exception.Message) "Yellow"
    }
}

# ==================== 连通性自检 ====================
function Get-CurlPath {
    $c = Get-Command curl.exe -ErrorAction SilentlyContinue
    if ($c) { return $c.Source }
    return (Join-Path $env:SystemRoot "System32\curl.exe")
}

function Invoke-CurlRaw {
    param([string[]]$CurlArgs)
    $curl = Get-CurlPath
    if (-not (Test-Path $curl)) { return @("", "curl not found") }
    $backup = @{}
    foreach ($k in @("HTTP_PROXY","HTTPS_PROXY","http_proxy","https_proxy","ALL_PROXY","all_proxy")) {
        $backup[$k] = [Environment]::GetEnvironmentVariable($k)
        [Environment]::SetEnvironmentVariable($k, $null)
    }
    try {
        $out = & $curl @CurlArgs 2>$null
        return @(($out -join ""), "")
    } catch {
        return @("", $_.Exception.Message)
    } finally {
        foreach ($k in $backup.Keys) { [Environment]::SetEnvironmentVariable($k, $backup[$k]) }
    }
}

# S13：运行期文本日志（默认 %LOCALAPPDATA%\SteamUnified\steam-community.log）。
# 只追加、绝不抛错：日志失败不能影响通道动作。
function Write-SpLog {
    param([string]$Message)
    try {
        $dir = $script:LogDir
        if (-not $dir) { $dir = $script:StateDir }
        if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        $line = '[' + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss.fff') + '] [sp] ' + $Message
        [IO.File]::AppendAllText((Join-Path $dir 'steam-community.log'), $line + [Environment]::NewLine, (New-Object Text.UTF8Encoding($false)))
    } catch { }
}

function Resolve-RealIP {
    param([string]$Domain)
    $r = Invoke-CurlRaw @("-s", "--max-time", "10", "-H", "accept: application/dns-json",
                          ("https://cloudflare-dns.com/dns-query?name={0}&type=A" -f $Domain))
    $txt = $r[0]
    $m = [regex]::Matches($txt, '"data"\s*:\s*"([0-9]{1,3}(\.[0-9]{1,3}){3})"')
    if ($m.Count -gt 0) { return $m[0].Groups[1].Value }
    return $null
}

function Test-SniBlocked {
    $ip = Resolve-RealIP "steamcommunity.com"
    if (-not $ip) { return @{ Blocked = $null; IP = ""; Code = ""; Tls = 0.0; Detail = "DoH 查询失败" } }
    $r = Invoke-CurlRaw @("--noproxy", "*", "-s", "-o", "NUL", "--max-time", "12",
                          "--resolve", ("steamcommunity.com:443:{0}" -f $ip),
                          "-w", "%{http_code}|%{time_appconnect}",
                          "https://steamcommunity.com/")
    $parts = $r[0].Split("|")
    $code = ""
    $tls = 0.0
    if ($parts.Count -ge 1) { $code = $parts[0] }
    if ($parts.Count -ge 2) { [double]::TryParse($parts[1], [ref]$tls) | Out-Null }
    $detail = "TLS 被重置"
    if ($tls -gt 0) { $detail = "TLS 握手成功 " + [math]::Round($tls, 3) + "s" }
    return @{ Blocked = ($tls -le 0); IP = $ip; Code = $code; Tls = $tls; Detail = $detail }
}

function Test-LocalProxyHealth {
    $r = Invoke-CurlRaw @("--noproxy", "*", "--ssl-no-revoke", "-s", "-o", "NUL", "--max-time", "12",
                          "-w", "%{http_code}|%{time_total}", "https://steamcommunity.com/")
    return $r[0]
}

# ==================== 主操作 ====================
# F6②：通道内失败必须回滚自身产物，否则用户得手工再点一次「关闭」才能收拾现场。
function Invoke-EnableRollback([string]$Reason) {
    Write-SpLog ('enable rollback: ' + $Reason)
    $script:SpRollback = 1
    Log ('回滚开始：' + $Reason) "Yellow"
    try { Stop-CaddyService | Out-Null } catch { }
    # 只删「本次 enable 之前不存在」的证书，避免把用户原本就在用的根证书删掉。
    if ($script:CaWasInstalled -eq 0) {
        try { Disable-RootCA | Out-Null } catch { }
    } else {
        Log "根证书在开启前已存在，回滚时保留" "Gray"
    }
    try { Set-HostsOff } catch { }
    # F17：回滚时也要清掉本次生成的运行期配置，别留半截文件（原子写已保证不会写坏模板）。
    try { Remove-RuntimeCaddyfile } catch { }
    $script:SpError = '已回滚：' + $Reason
    $script:SpExit = 1
    Log ('开启失败，已回滚本通道：' + $Reason) "Red"
}

function Invoke-Enable {
    Log "========== 开启 ==========" "Cyan"
    Write-SpLog 'enable begin'
    $script:SpRollback = 0
    $script:CaWasInstalled = 0
    if (Test-RootCaInstalled) { $script:CaWasInstalled = 1 }
    # K3：记录「本次 enable 开始前」是否已有证书，disable 据此决定删不删。
    $script:CaWasPresent = $script:CaWasInstalled
    Write-CaWasPresent $script:CaWasPresent
    $script:CaRemoved = 0
    $script:CaAfter = $script:CaWasPresent

    if (-not (Start-CaddyService)) {
        $why = 'Caddy 未能启动'
        if ($script:CaddyErr) { $why = $why + '：' + $script:CaddyErr }
        $script:SpError = $why
        $script:SpExit = 1
        Log ('开启失败：' + $why) "Red"
        return
    }
    if (-not (Enable-RootCA)) {
        Invoke-EnableRollback '根证书安装失败'
        return
    }
    $script:CaAfter = 0
    if (Test-RootCaInstalled) { $script:CaAfter = 1 }
    if (-not (Set-HostsOn)) {
        $why = 'hosts 写入失败'
        if ($script:HostsErr) { $why = 'hosts 写入失败：' + $script:HostsErr }
        Invoke-EnableRollback $why
        return
    }
    Start-Sleep -Milliseconds 500
    $health = Test-LocalProxyHealth
    $p = $health.Split("|")
    if ($p.Count -ge 1 -and $p[0] -match '^(200|301|302|403)$') {
        Log ("验证通过：HTTP " + $p[0] + "，耗时 " + $p[1] + "s") "Green"
    } else {
        Log ("验证未通过：返回 [" + $health + "]（可能是上游波动，稍后点「自检」再看）") "Yellow"
    }
    # 终检：块必须真的落盘，否则同样回滚（避免「Caddy 起着、hosts 没写」的半成品）
    $finalRaw = ''
    try { $finalRaw = Read-HostsTextPreserved } catch { }
    if (-not $finalRaw -or -not $finalRaw.Contains($script:BeginMark)) {
        Invoke-EnableRollback 'hosts 终检未见社区段'
        return
    }
    Register-Autostart
    Start-Sleep -Milliseconds 900
    if (@(Get-Process -Name "caddy" -ErrorAction SilentlyContinue).Count -eq 0) {
        Log "旧任务清理后 Caddy 已停止，重新启动 ..." "Yellow"
        Start-CaddyService | Out-Null
    }
    Write-SpLog ('enable end rollback=' + $script:SpRollback + ' err=' + $script:SpError)
    Log "========== 完成 ==========" "Cyan"
}

# K3（spec v1.1 §6.4 R1）：disable 只删「本次 enable 新导入」的证书；
# enable 前已存在的一律保留。三值自洽：REMOVED=1 ⇒ WAS_PRESENT=0 ∧ AFTER=0；
# WAS_PRESENT=1 ⇒ REMOVED=0 ∧ AFTER=1。
function Invoke-CaDisableGuard {
    # 幂等：dispatch 与 Invoke-Disable 都会调，第二次直接返回，避免把 REMOVED=1 重新算成 0。
    if ($script:CaGuardDone) { return }
    $script:CaGuardDone = $true
    $script:CaWasPresent = Read-CaWasPresent
    if ($script:CaWasPresent -lt 0) {
        # spec v1.1.2 §4.5：记录缺失 ⇒ WAS_PRESENT=-1、不删、SP_CODE=partial、给 SP_HINT。
        # 不能静默当成「已存在」：那会让「为什么没删」永远查不到。
        $script:CaRemoved = 0
        $script:CaAfter = 0
        if (Test-RootCaInstalled) { $script:CaAfter = 1 }
        $script:SpCode = 'partial'
        $script:SpHint = '缺少 ca-state.txt，无法判定根证书来源；已保留（重新 enable 再 disable，或手动删除 LocalMachine\Root 里的 Caddy 根证书）'
        # F25：partial 必须用非零退出码表达，否则 CLI/上层只能靠解析 SP_CODE 才能发现没删干净。
        $script:SpExit = 1
        Log $script:SpHint 'Yellow'
        return
    }
    if ($script:CaWasPresent -eq 0) {
        $hadNow = Test-RootCaInstalled
        try { Disable-RootCA | Out-Null } catch {
            if (-not $script:SpError) { $script:SpError = $_.Exception.Message }
        }
        # 回读为准：Disable-RootCA 内部已把 CaAfter 置成证书库的真实状态。
        if ($script:CaAfter -lt 0) {
            $script:CaAfter = 0
            if (Test-RootCaInstalled) { $script:CaAfter = 1 }
        }
        if ($script:CaAfter -eq 0) {
            # 原来在、现在没有，才算本次真的撤掉了。
            if ($hadNow) { $script:CaRemoved = 1 } else { $script:CaRemoved = 0 }
            $script:SpCode = 'ok'
        } else {
            $script:CaRemoved = 0
            # 撤销失败：不能报 ok，必须给出可读原因让上层判 partial。
            $script:SpError = '根证书仍在系统根证书库中（可能权限不足）：请以管理员身份运行后重试关闭'
            $script:SpCode = 'partial'
            $script:SpHint = $script:SpError
            $script:SpExit = 1
            Log $script:SpError "Red"
        }
    } else {
        $script:CaRemoved = 0
        $script:CaAfter = 0
        if (Test-RootCaInstalled) { $script:CaAfter = 1 }
        # WAS_PRESENT=1 ⇒ REMOVED=0 ∧ AFTER=1（保留分支不产生 partial）。
        $script:SpCode = 'ok'
        Log '根证书在 enable 前已存在，按 I-13 保留（彻底清理用 uninstall）' 'Gray'
    }
    if ($script:CaAfter -lt 0) {
        $script:CaAfter = 0
        if (Test-RootCaInstalled) { $script:CaAfter = 1 }
    }
}

function Invoke-Disable {
    Write-SpLog 'disable begin'
    Log "========== 关闭 ==========" "Cyan"
    Stop-CaddyService | Out-Null
    Set-HostsOff
    # t65（F51）：-KeepTask 时保留 SteamProxyAutostart / SteamCommunityCaddy。
    # heal 走 disable 只为了「停 caddy + 清社区段」，不能顺手把恢复钩子摘掉
    # （qa 现场：heal 后 SteamProxyAutostart 由 EXISTS 变 NOT_FOUND，用户失去自恢复能力）。
    if ($KeepTask) {
        Log "保留开机自启任务（-KeepTask）：" $script:TaskName
        Write-SpLog 'disable keep-task=1'
    } else {
        Unregister-Autostart
    }
    # F17：disable 后删掉生成的运行期配置（下次 enable 会重新生成并原子覆盖）。
    Remove-RuntimeCaddyfile
    # F18（spec v1.1 §4.5/§6.4 K3）：四步清理之后必须走证书守卫。
    # 读 ca-state.txt 判定 enable 前是否存在：0 才删，1 一律保留；删除失败置 SpError/SpExit 让上层判 partial。
    try { Invoke-CaDisableGuard } catch {
        if (-not $script:SpError) { $script:SpError = $_.Exception.Message }
        if ($script:SpExit -eq 0) { $script:SpExit = 1 }
    }
    Write-SpLog 'disable end'
    Log "========== 已回到系统默认网络 ==========" "Cyan"
}

function Invoke-SelfTest {
    Log "========== 自检 ==========" "Cyan"
    $s = Get-ProxyStatus
    $v1 = if ($s.CaddyRunning) { "运行中 PID " + $s.CaddyPid } else { "未运行" }
    $v2 = if ($s.Listening) { "是" } else { "否" }
    $v3 = if ($s.HostsOn) { "127.0.0.1" } else { "未指向" }
    $v4 = if ($s.CaOn) { "已信任" } else { "未安装" }
    Log ("Caddy 进程：" + $v1)
    Log ("443 监听：" + $v2)
    Log ("hosts 指向：" + $v3)
    Log ("根证书：" + $v4)

    Log "--- 探测 SNI 封禁状态（Cloudflare DoH + 直连真实 IP）---"
    $sni = Test-SniBlocked
    if ($null -eq $sni.Blocked) {
        Log ("SNI 探测失败：" + $sni.Detail) "Yellow"
    } elseif ($sni.Blocked) {
        Log ("SNI 已被封：真实 IP " + $sni.IP + "，HTTP " + $sni.Code + "，" + $sni.Detail) "Red"
        Log "本工具的反代路径正是为这个场景准备的，请保持「开启」。" "Yellow"
    } else {
        Log ("SNI 未封：真实 IP " + $sni.IP + "，HTTP " + $sni.Code + "，" + $sni.Detail) "Green"
        Log "当前直连即可；保留本工具开启也不会变慢，只多一跳本地转发。" "Gray"
    }

    Log "--- 本机反代连通性 ---"
    if (-not $s.CaddyRunning) {
        Log "Caddy 未运行，跳过" "Yellow"
    } else {
        $h = Test-LocalProxyHealth
        $p = $h.Split("|")
        if ($p.Count -ge 1 -and $p[0] -match '^(200|301|302|403)$') {
            Log ("通过：HTTP " + $p[0] + "，耗时 " + $p[1] + "s") "Green"
        } else {
            Log ("未通过：[" + $h + "]") "Red"
        }
    }

    Log "--- 浏览器加载测试（Edge 无头，约 5 秒）---"
    $edgeList = @(
        (Join-Path ${env:ProgramFiles(x86)} "Microsoft\Edge\Application\msedge.exe"),
        (Join-Path $env:ProgramFiles "Microsoft\Edge\Application\msedge.exe")
    ) | Where-Object { $_ -and (Test-Path $_) }
    if ($edgeList.Count -eq 0) {
        Log "未找到 Edge，跳过" "Gray"
    } elseif (-not $s.CaddyRunning) {
        Log "Caddy 未运行，跳过" "Gray"
    } else {
        $edge = @($edgeList)[0]
        $tmp = Join-Path $env:TEMP ("sp_edge_" + [guid]::NewGuid().ToString("N").Substring(0,8))
        try {
            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = $edge
            $psi.Arguments = "--headless=new --disable-gpu --no-first-run --no-default-browser-check --user-data-dir=`"" + $tmp + "`" --virtual-time-budget=12000 --dump-dom https://steamcommunity.com/"
            $psi.UseShellExecute = $false
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $psi.CreateNoWindow = $true
            foreach ($k in @("HTTP_PROXY","HTTPS_PROXY","http_proxy","https_proxy","NO_PROXY","no_proxy")) {
                try { $psi.EnvironmentVariables.Remove($k) } catch { }
            }
            $p2 = [System.Diagnostics.Process]::Start($psi)
            $dom = $p2.StandardOutput.ReadToEnd()
            $p2.WaitForExit(30000) | Out-Null
            $title = [regex]::Match($dom, '<title[^>]*>(.*?)</title>', 'IgnoreCase,Singleline').Groups[1].Value.Trim()
            if ($dom.Length -gt 1000) {
                Log ("浏览器加载：DOM " + $dom.Length + " 字符，title=[" + $title + "]") "Green"
            } else {
                Log ("浏览器加载异常：DOM " + $dom.Length + " 字符，title=[" + $title + "]") "Red"
            }
        } catch {
            Log ("浏览器测试失败：" + $_.Exception.Message) "Yellow"
        } finally {
            Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    Log "========== 自检结束 ==========" "Cyan"
}

function Invoke-Uninstall {
    $msg = "将执行：" + [Environment]::NewLine +
           "  1) 停止 Caddy 并关闭自启" + [Environment]::NewLine +
           "  2) 清除 hosts 里的 Steam 条目" + [Environment]::NewLine +
           "  3) 从系统移除 Caddy 根证书" + [Environment]::NewLine + [Environment]::NewLine +
           "（不会删除本目录文件）继续？"
    $ans = [System.Windows.Forms.MessageBox]::Show($msg, "确认卸载", "YesNo", "Warning")
    if ($ans -ne "Yes") { Log "已取消" "Gray"; return }
    Log "========== 卸载 ==========" "Red"
    Stop-CaddyService | Out-Null
    Set-HostsOff
    Unregister-Autostart
    Remove-RuntimeCaddyfile
    Disable-RootCA
    Log "已清理系统改动。要彻底删除请手动删除本目录。" "Cyan"
    Log "========== 卸载完成 ==========" "Red"
}

# ==================== 无界面模式（spec §4.5：SteamOne.ps1 调用） ====================

function Write-SpKV([string]$Key, [string]$Value) {
    Write-Output ($Key + '=' + $Value)
}

# 社区块三态：0 不存在 / 1 与期望一致 / 2 存在但内容不符（含历史裸映射行）
function Get-SpHostsTri {
    $raw = Read-HostsTextPreserved
    if (-not $raw) { return 0 }
    $m = [regex]::Match($raw, '(?s)' + [regex]::Escape($script:BeginMark) + '.*?' + [regex]::Escape($script:EndMark))
    if (-not $m.Success) {
        foreach ($d in $script:Domains) {
            if ($raw -match ('(?m)^\s*127\.0\.0\.1\s+' + [regex]::Escape($d) + '\s*$')) { return 2 }
        }
        return 0
    }
    $want = @($script:Domains | ForEach-Object { '127.0.0.1 ' + $_ })
    $inner = @()
    foreach ($l in ($m.Value -split '\r\n|\n|\r')) {
        $x = $l.Trim()
        if (-not $x) { continue }
        if ($x -eq $script:BeginMark -or $x -eq $script:EndMark) { continue }
        $inner += $x
    }
    if ($inner.Count -ne $want.Count) { return 2 }
    for ($i = 0; $i -lt $want.Count; $i++) { if ($inner[$i] -ne $want[$i]) { return 2 } }
    return 1
}

function Write-SpStatus {
    $s = Get-ProxyStatus
    $hosts = Get-SpHostsTri
    $detailParts = @()
    if ($s.CaddyRunning) { $detailParts += ('Caddy PID ' + $s.CaddyPid) } else { $detailParts += 'Caddy 未运行' }
    if ($s.Listening) { $detailParts += '443 监听中' } else { $detailParts += '443 未监听' }
    switch ($hosts) {
        0 { $detailParts += 'hosts 无社区块' }
        1 { $detailParts += 'hosts 已指向 127.0.0.1' }
        2 { $detailParts += 'hosts 社区块与期望不一致' }
    }
    if ($s.CaOn) { $detailParts += '根证书已信任' } else { $detailParts += '根证书未安装' }
    if ($DryRun) { $detailParts += 'DryRun 未执行' }

    $pidText = 0
    if ($s.CaddyPid) {
        $first = ([string]$s.CaddyPid).Split(',')[0]
        [void][int]::TryParse($first, [ref]$pidText)
    }
    $actName = 'status'
    if ($Action) { $actName = $Action }
    Write-SpLog ('status caddy=' + $(if ($s.CaddyRunning) { 1 } else { 0 }) + ' port443=' + $(if ($s.Listening) { 1 } else { 0 }) + ' ca=' + $(if ($s.CaOn) { 1 } else { 0 }) + ' hosts=' + $hosts)
    Write-SpKV 'SP_ACTION' $actName
    Write-SpKV 'SP_CADDY' $(if ($s.CaddyRunning) { 1 } else { 0 })
    Write-SpKV 'SP_PID' $pidText
    Write-SpKV 'SP_PORT443' $(if ($s.Listening) { 1 } else { 0 })
    Write-SpKV 'SP_CA' $(if ($s.CaOn) { 1 } else { 0 })
    # t49：证书健康 KV（status / test / certfix 都带，前端忽略即可）
    $certHealth = Get-CertHealth
    Write-SpKV 'CERT_OK' $certHealth.Ok
    Write-SpKV 'CERT_THUMB' $certHealth.Thumb
    Write-SpKV 'CERT_SOURCE' $certHealth.Source
    Write-SpKV 'CERT_EXPIRES' $certHealth.Expires
    if ($certHealth.LeafIssuer) { Write-SpKV 'CERT_LEAF_ISSUER' $certHealth.LeafIssuer }
    if ($certHealth.Err) { Write-SpKV 'CERT_ERR' $certHealth.Err }    Write-SpKV 'SP_HOSTS' $hosts
    Write-SpKV 'SP_HOSTS_PATH' $script:HostsFile
    Write-SpKV 'SP_DETAIL' ($detailParts -join '；')
    # K2 / H5：hosts 写入或兄弟段断言失败时，把原因单独回传（SteamOne 会转成 CH_COMMUNITY_ERR）
    if ($script:HostsErr) { Write-SpKV 'SP_HOSTS_ERR' $script:HostsErr }
    # K3 / spec v1.1 §4.5：三值只在 enable / disable 输出，status 省略。
    if ($Action -eq 'enable' -or $Action -eq 'disable') {
        $was = $script:CaWasPresent
        if ($was -lt 0) { $was = -1 }
        $rm = $script:CaRemoved
        if ($rm -lt 0) { $rm = 0 }
        $aft = $script:CaAfter
        if ($aft -lt 0) { $aft = 0; if ($s.CaOn) { $aft = 1 } }
        Write-SpKV 'SP_CA_WAS_PRESENT' ([int]$was)
        Write-SpKV 'SP_CA_REMOVED' ([int]$rm)
        Write-SpKV 'SP_CA_AFTER' ([int]$aft)
        # spec v1.1.2 §4.5：SP_CODE/SP_HINT 只在 disable 验收时给（enable 由 SpExit 表达）。
        if ($Action -eq 'disable') {
            $code = $script:SpCode
            if (-not $code) { $code = $(if ($script:SpExit -eq 0) { 'ok' } else { 'partial' }) }
            Write-SpKV 'SP_CODE' $code
            if ($script:SpHint) { Write-SpKV 'SP_HINT' $script:SpHint }
        }
    }
    # F6②：enable 内部失败时是否已回滚（1=现场已清干净，可直接重试）
    if ($script:SpRollback -eq 1) { Write-SpKV 'SP_ROLLBACK' 1 }
    if ($script:SpError) { Write-SpKV 'SP_ERR' $script:SpError }
}

function Invoke-SpTestProbe {
    $sni = 'unknown'
    $ip = ''
    $http = 0
    $ms = 0
    try {
        $r = Test-SniBlocked
        if ($null -ne $r.Blocked) { if ($r.Blocked) { $sni = 'blocked' } else { $sni = 'open' } }
        if ($r.IP) { $ip = [string]$r.IP }
    } catch { }
    try {
        $h = Test-LocalProxyHealth
        $parts = ([string]$h).Split('|')
        if ($parts.Count -ge 1) { [void][int]::TryParse($parts[0], [ref]$http) }
        $sec = 0.0
        if ($parts.Count -ge 2) { [void][double]::TryParse($parts[1], [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$sec) }
        $ms = [int]($sec * 1000)
    } catch { }
    $ok = 0
    if ($http -ge 200 -and $http -lt 500) { $ok = 1 }
    Write-SpKV 'SP_TEST_SNI' $sni
    if ($ip) { Write-SpKV 'SP_TEST_IP' $ip }
    Write-SpKV 'SP_TEST_HTTP' $http
    Write-SpKV 'SP_TEST_TLS_MS' $ms
    Write-SpKV 'SP_TEST_OK' $ok
}

$script:SpError = ''
$script:SpExit = 0

if ($Action) {
    switch ($Action) {
        'status' {
            Write-SpStatus
        }
        'enable' {
            if ($DryRun) {
                Log 'DryRun：不写 hosts、不启动 Caddy、不装证书' 'Yellow'
            } else {
                try { Invoke-Enable } catch { $script:SpError = $_.Exception.Message; $script:SpExit = 1 }
                if ($script:SpError -and $script:SpExit -eq 0) { $script:SpExit = 1 }
            }
            Write-SpStatus
        }
        'disable' {
            if ($DryRun) {
                Log 'DryRun：不清理 hosts、不停止 Caddy' 'Yellow'
            } else {
                try { Invoke-Disable } catch { $script:SpError = $_.Exception.Message }
                # K3：只有 enable 前不存在的证书才删，既有证书保留；三值写进状态。
                Invoke-CaDisableGuard
            }
            Write-SpStatus
        }
        'certfix' {
            if ($DryRun) {
                Log 'DryRun：不安装、不删除证书' 'Yellow'
            } else {
                try { Invoke-CertFix } catch { $script:SpError = $_.Exception.Message; $script:SpExit = 1 }
                if ($script:CertFixOk -ne 1 -and $script:SpExit -eq 0) { $script:SpExit = 1 }
            }
            Write-SpStatus
            Write-SpKV 'CERTFIX_OK' $script:CertFixOk
            Write-SpKV 'CERTFIX_DETAIL' $script:CertFixDetail
        }        'test' {
            Write-SpStatus
            if (-not $DryRun) { Invoke-SpTestProbe }
            Write-SpLog 'test end'
        }
    }
    [Environment]::Exit([int]$script:SpExit)
}

# ==================== 旧开关（保留为别名，桌面端旧版仍在用） ====================
if ($Test -or $EnableQuiet -or $DisableQuiet) {
    if ($Test)             { Invoke-SelfTest }
    elseif ($EnableQuiet)  { Invoke-Enable }
    elseif ($DisableQuiet) { Invoke-Disable }
    [Environment]::Exit(0)
}
# ==================== 界面 ====================
[System.Windows.Forms.Application]::EnableVisualStyles()
$form = New-Object System.Windows.Forms.Form
$form.Text = "Steam 社区直连工具"
$form.Size = New-Object System.Drawing.Size(660, 620)
$form.StartPosition = "CenterScreen"
$form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedSingle
$form.MaximizeBox = $false
$form.BackColor = [System.Drawing.Color]::FromArgb(24, 24, 28)
$form.ForeColor = [System.Drawing.Color]::White
$form.Font = New-Object System.Drawing.Font("Microsoft YaHei UI", 9)
try { $form.Icon = [System.Drawing.Icon]::ExtractAssociatedIcon($script:CaddyExe) } catch { }

$lblTitle = New-Object System.Windows.Forms.Label
$lblTitle.Text = "Steam 社区直连（Caddy 域前置）"
$lblTitle.Location = New-Object System.Drawing.Point(16, 14)
$lblTitle.Size = New-Object System.Drawing.Size(600, 26)
$lblTitle.Font = New-Object System.Drawing.Font("Microsoft YaHei UI", 11, [System.Drawing.FontStyle]::Bold)
$lblTitle.ForeColor = [System.Drawing.Color]::FromArgb(230, 230, 235)
$form.Controls.Add($lblTitle)

$lblSub = New-Object System.Windows.Forms.Label
$lblSub.Text = "SNI 被墙时照样可用：本机终结 TLS，再转发到 Valve 白名单域名"
$lblSub.Location = New-Object System.Drawing.Point(18, 40)
$lblSub.Size = New-Object System.Drawing.Size(600, 20)
$lblSub.ForeColor = [System.Drawing.Color]::FromArgb(140, 140, 148)
$form.Controls.Add($lblSub)

$script:lblOverall = New-Object System.Windows.Forms.Label
$script:lblOverall.Text = "正在读取状态 ..."
$script:lblOverall.Location = New-Object System.Drawing.Point(16, 68)
$script:lblOverall.Size = New-Object System.Drawing.Size(600, 24)
$script:lblOverall.Font = New-Object System.Drawing.Font("Microsoft YaHei UI", 10, [System.Drawing.FontStyle]::Bold)
$form.Controls.Add($script:lblOverall)

$yy = 100
$script:lblCaddy = New-Object System.Windows.Forms.Label
$script:lblHosts = New-Object System.Windows.Forms.Label
$script:lblCa    = New-Object System.Windows.Forms.Label
$script:lblPort  = New-Object System.Windows.Forms.Label
foreach ($lb in @($script:lblCaddy, $script:lblHosts, $script:lblCa, $script:lblPort)) {
    $lb.Location = New-Object System.Drawing.Point(20, $yy)
    $lb.Size = New-Object System.Drawing.Size(600, 20)
    $lb.Text = "..."
    $form.Controls.Add($lb)
    $yy += 22
}

function New-FlatButton {
    param([string]$Text, [int]$X, [int]$W, [System.Drawing.Color]$Back, [System.Drawing.Color]$Fore)
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $Text
    $b.Location = New-Object System.Drawing.Point($X, 196)
    $b.Size = New-Object System.Drawing.Size($W, 36)
    $b.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $b.BackColor = $Back
    $b.ForeColor = $Fore
    $b.FlatAppearance.BorderSize = 0
    $b.Cursor = [System.Windows.Forms.Cursors]::Hand
    return $b
}

$btnOn   = New-FlatButton "开  启"   20  120 ([System.Drawing.Color]::FromArgb(46, 110, 72))  ([System.Drawing.Color]::White)
$btnOff  = New-FlatButton "关  闭"   150 120 ([System.Drawing.Color]::FromArgb(72, 72, 80))   ([System.Drawing.Color]::White)
$btnTest = New-FlatButton "自  检"   280 120 ([System.Drawing.Color]::FromArgb(48, 82, 120))  ([System.Drawing.Color]::White)
$btnDir  = New-FlatButton "打开目录" 410 100 ([System.Drawing.Color]::FromArgb(50, 50, 56))   ([System.Drawing.Color]::FromArgb(210,210,215))
$btnUn   = New-FlatButton "卸  载"   520 110 ([System.Drawing.Color]::FromArgb(96, 44, 44))   ([System.Drawing.Color]::White)
foreach ($b in @($btnOn, $btnOff, $btnTest, $btnDir, $btnUn)) { $form.Controls.Add($b) }

$script:logBox = New-Object System.Windows.Forms.RichTextBox
$script:logBox.Location = New-Object System.Drawing.Point(20, 248)
$script:logBox.Size = New-Object System.Drawing.Size(610, 300)
$script:logBox.BackColor = [System.Drawing.Color]::FromArgb(16, 16, 20)
$script:logBox.ForeColor = [System.Drawing.Color]::FromArgb(200, 200, 205)
$script:logBox.BorderStyle = [System.Windows.Forms.BorderStyle]::None
$script:logBox.ReadOnly = $true
$script:logBox.Font = New-Object System.Drawing.Font("Consolas", 9)
$script:logBox.ScrollBars = [System.Windows.Forms.RichTextBoxScrollBars]::Vertical
$form.Controls.Add($script:logBox)

$lblFoot = New-Object System.Windows.Forms.Label
$lblFoot.Text = "改动：hosts 2 行 / 本地根证书 / 443 本地监听 / 可选开机自启。全部可用「卸载」还原。"
$lblFoot.Location = New-Object System.Drawing.Point(20, 556)
$lblFoot.Size = New-Object System.Drawing.Size(610, 18)
$lblFoot.ForeColor = [System.Drawing.Color]::FromArgb(120, 120, 128)
$form.Controls.Add($lblFoot)

$btnOn.Add_Click({
    $btnOn.Enabled = $false; $btnOff.Enabled = $false; $btnTest.Enabled = $false
    try { Invoke-Enable } catch { Log ("异常：" + $_.Exception.Message) "Red" }
    finally {
        $btnOn.Enabled = $true; $btnOff.Enabled = $true; $btnTest.Enabled = $true
        Refresh-Status | Out-Null
    }
})
$btnOff.Add_Click({
    $btnOn.Enabled = $false; $btnOff.Enabled = $false; $btnTest.Enabled = $false
    try { Invoke-Disable } catch { Log ("异常：" + $_.Exception.Message) "Red" }
    finally {
        $btnOn.Enabled = $true; $btnOff.Enabled = $true; $btnTest.Enabled = $true
        Refresh-Status | Out-Null
    }
})
$btnTest.Add_Click({
    $btnOn.Enabled = $false; $btnOff.Enabled = $false; $btnTest.Enabled = $false
    try { Invoke-SelfTest } catch { Log ("异常：" + $_.Exception.Message) "Red" }
    finally {
        $btnOn.Enabled = $true; $btnOff.Enabled = $true; $btnTest.Enabled = $true
        Refresh-Status | Out-Null
    }
})
$btnDir.Add_Click({ Start-Process explorer.exe $script:Root })
$btnUn.Add_Click({
    try { Invoke-Uninstall } catch { Log ("异常：" + $_.Exception.Message) "Red" }
    finally { Refresh-Status | Out-Null }
})

$form.Add_Shown({
    Log "Steam 社区直连工具已启动" "Cyan"
    Log ("工作目录：" + $script:Root)
    $caddyState = "缺失！"
    if (Test-Path $script:CaddyExe) { $caddyState = "存在" }
    Log ("caddy.exe：" + $caddyState)
    Refresh-Status | Out-Null
    Log "点「开启」启用反代，点「自检」查看 SNI 是否被墙。" "Gray"
})

[void]$form.ShowDialog()
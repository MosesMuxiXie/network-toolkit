#requires -Version 5.1
<#
t65（F50）：打包资源同步断言。
比较 desktop\resources\* 与 Tauri 实际打包暂存区 target\release\_up_\resources\* 的 sha256 集合，
输出 RESOURCES_SYNC=1/0。旧版脚本把 target\release\resources\ 当成打包目录；Tauri 2 的
bundle 资源实际从 _up_\resources 读取，那里才可能残留上一次构建的无 BOM 脚本。
不一致时打印差异清单（MISSING_IN_RELEASE / MISSING_IN_DESKTOP / DIFF），并以非 0 退出。
用法：pwsh -File tools\check-resources-sync.ps1 [-DesktopDir <p>] [-ReleaseDir <p>]
#>
[CmdletBinding()]
param(
    [string]$DesktopDir = '',
    [string]$ReleaseDir = ''
)

$ErrorActionPreference = 'Stop'

# t67（F52）：编码自检。本文件必须存成 UTF-8 with BOM —— Windows PowerShell 5.1 在没有 BOM 时
# 会按系统 ANSI 代码页解释中文，直接抛解析错误，连一行 RESOURCES_* 都输出不到。
$selfBom = $false
try {
    $selfPath = $PSCommandPath
    if (-not $selfPath) { $selfPath = $MyInvocation.MyCommand.Path }
    if ($selfPath -and (Test-Path -LiteralPath $selfPath)) {
        $head = [System.IO.File]::ReadAllBytes($selfPath)
        $selfBom = ($head.Length -ge 3 -and $head[0] -eq 0xEF -and $head[1] -eq 0xBB -and $head[2] -eq 0xBF)
    }
} catch { }
$psMajor = [int]$PSVersionTable.PSVersion.Major
if ($selfBom) {
    Write-Output ('RESOURCES_ENCODING=BOM_OK PS=' + $psMajor)
} else {
    Write-Output 'RESOURCES_ENCODING=NO_BOM'
    Write-Output ('RESOURCES_ENCODING_HINT=本文件缺少 UTF-8 BOM；Windows PowerShell ' + $psMajor + '.x 会按 ANSI 代码页解析其中的中文并报解析错误，请用 UTF-8 with BOM 保存。')
}

$root = Split-Path -Parent $PSScriptRoot
if (-not $DesktopDir) { $DesktopDir = Join-Path $root 'desktop\resources' }
if (-not $ReleaseDir) {
    # Tauri 2 的 bundle 暂存目录是 target\release\_up_\resources；部分旧版本/手拷流程会直接
    # 使用 target\release\resources。优先校验前者，两者都不存在时给出原先的明确报错。
    $candidates = @(
        (Join-Path $root 'desktop\src-tauri\target\release\_up_\resources'),
        (Join-Path $root 'desktop\src-tauri\target\release\resources'),
        (Join-Path $root 'target\release\resources')
    )
    $ReleaseDir = $candidates[1]
    foreach ($c in $candidates) { if (Test-Path -LiteralPath $c) { $ReleaseDir = $c; break } }
}

# 不用 Get-FileHash：Windows PowerShell 5.1 若 PSModulePath 被外部环境改坏（例如从 pwsh 里
# 拉起 powershell.exe 时继承了 PS7 的模块路径），Utility 模块自动加载会失败，整个断言直接崩。
# 直接用 .NET 算 SHA256，两个 shell 行为一致。
function Get-Sha256Hex([string]$path) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $fs = [System.IO.File]::Open($path, 'Open', 'Read', 'ReadWrite')
    try {
        $bytes = $sha.ComputeHash($fs)
    } finally {
        $fs.Dispose(); $sha.Dispose()
    }
    $sb = New-Object System.Text.StringBuilder
    foreach ($b in $bytes) { [void]$sb.Append($b.ToString('x2')) }
    return $sb.ToString()
}
function Get-ShaMap([string]$dir) {
    $map = [ordered]@{}
    if (-not (Test-Path -LiteralPath $dir)) { return $map }
    foreach ($f in Get-ChildItem -LiteralPath $dir -File -Recurse -ErrorAction Stop) {
        $rel = $f.FullName.Substring($dir.Length).TrimStart('\', '/').Replace('\', '/')
        $map[$rel] = (Get-Sha256Hex $f.FullName).ToUpperInvariant()
    }
    return $map
}

Write-Output ("RESOURCES_DESKTOP=" + $DesktopDir)
Write-Output ("RESOURCES_RELEASE=" + $ReleaseDir)

if (-not (Test-Path -LiteralPath $DesktopDir)) {
    Write-Output 'RESOURCES_SYNC=0'
    Write-Output ('RESOURCES_ERR=' + $DesktopDir + ' 不存在')
    exit 2
}
if (-not (Test-Path -LiteralPath $ReleaseDir)) {
    Write-Output 'RESOURCES_SYNC=0'
    Write-Output ('RESOURCES_ERR=' + $ReleaseDir + ' 不存在（先 cargo build --release，或把 desktop\resources 拷到打包目录）')
    exit 1
}

$d = Get-ShaMap $DesktopDir
$r = Get-ShaMap $ReleaseDir

# 打包侧独有的文件：icon.ico 是 tauri 打包用的图标，本来就不在 desktop\resources 里，
# 不算不同步（其余只出现在 release 的文件仍按 MISSING_IN_DESKTOP 报）。
$packagingOnly = @('icon.ico')

$missingInRelease = @()
$missingInDesktop = @()
$diff = @()
foreach ($k in $d.Keys) {
    if (-not $r.Contains($k)) { $missingInRelease += $k; continue }
    if ($r[$k] -ne $d[$k]) { $diff += ($k + ' desktop=' + $d[$k].Substring(0, 8) + ' release=' + $r[$k].Substring(0, 8)) }
}
foreach ($k in $r.Keys) {
    if ($d.Contains($k)) { continue }
    if ($packagingOnly -contains $k) { Write-Output ('RESOURCES_PACKAGING_ONLY=' + $k); continue }
    $missingInDesktop += $k
}

Write-Output ('RESOURCES_COUNT_DESKTOP=' + $d.Count)
Write-Output ('RESOURCES_COUNT_RELEASE=' + $r.Count)
foreach ($x in $missingInRelease) { Write-Output ('RESOURCES_MISSING_IN_RELEASE=' + $x) }
foreach ($x in $missingInDesktop) { Write-Output ('RESOURCES_MISSING_IN_DESKTOP=' + $x) }
foreach ($x in $diff) { Write-Output ('RESOURCES_DIFF=' + $x) }

$bad = ($missingInRelease.Count + $missingInDesktop.Count + $diff.Count)
if ($bad -eq 0) {
    Write-Output 'RESOURCES_SYNC=1'
    exit 0
}
Write-Output ('RESOURCES_MISMATCH=' + $bad)
Write-Output 'RESOURCES_SYNC=0'
exit 1

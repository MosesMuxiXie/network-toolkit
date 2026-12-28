[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet("status", "enable", "disable")]
    [string]$Action,
    [switch]$Child,
    [string]$ResultFile = ""
)

$ErrorActionPreference = "Stop"
$script:ServiceName = "NetworkToolkitUU"
$script:ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$script:Root = Join-Path (Join-Path $env:ProgramData "NetworkToolkit") "UU"
$script:BinDir = Join-Path $script:Root "bin"
$script:Exe = Join-Path $script:BinDir "goodbyedpi.exe"
$script:Dll = Join-Path $script:BinDir "WinDivert.dll"
$script:Sys = Join-Path $script:BinDir "WinDivert64.sys"
$script:List = Join-Path $script:Root "uu163-blacklist.txt"
$script:Fields = [ordered]@{
    UU_ACTION   = $Action
    UU_OK       = "0"
    UU_SUPPORTED = "0"
    UU_ADMIN    = "0"
    UU_ENABLED  = "0"
    UU_SERVICE  = "absent"
    UU_PROCESS  = "0"
    UU_PROCESS_OWNED = "0"
    UU_DRIVER   = "0"
    UU_DRIVER_OWNED = "0"
    UU_INSTALLED = "0"
    UU_STATE    = "unsupported"
    UU_CODE     = "unsupported"
    UU_ERROR    = ""
    UU_ENGINE   = "GoodbyeDPI 0.2.3rc3"
    UU_MODE     = "-3 -e 48 --wrong-chksum"
}

function Set-Field {
    param([string]$Name, [AllowNull()][object]$Value)
    $text = [string]$Value
    $text = ($text -replace "[\r\n]+", " ").Trim()
    $script:Fields[$Name] = $text
}

function Test-Administrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Test-Supported {
    $windows = ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT)
    return ($windows -and ($env:PROCESSOR_ARCHITECTURE -eq "AMD64") -and ([Environment]::OSVersion.Version.Major -ge 10))
}

function Invoke-Sc {
    param([string[]]$ScArgs)
    $lines = @(& sc.exe @ScArgs 2>&1 | ForEach-Object { $_.ToString() })
    $code = $LASTEXITCODE
    $text = (($lines -join " ") -replace "\s+", " ").Trim()
    return @{ Code = $code; Text = $text }
}

function Get-ServiceInfo {
    $svc = $null
    try {
        $svc = Get-CimInstance -ClassName Win32_Service -Filter "Name='NetworkToolkitUU'" -ErrorAction SilentlyContinue
    } catch {
        $svc = $null
    }
    if ($null -eq $svc) {
        return @{ Present = $false; State = "absent"; Owned = $false; ProcessId = 0 }
    }
    $path = [string]$svc.PathName
    $owned = ($path.IndexOf($script:Root, [StringComparison]::OrdinalIgnoreCase) -ge 0)
    return @{ Present = $true; State = ([string]$svc.State).ToLowerInvariant(); Owned = $owned; ProcessId = [int]$svc.ProcessId }
}

function Get-RepairProcesses {
    try {
        return @(Get-CimInstance -ClassName Win32_Process -Filter "Name='goodbyedpi.exe'" -ErrorAction SilentlyContinue)
    } catch {
        return @()
    }
}

function Get-RepairDrivers {
    try {
        return @(Get-CimInstance -ClassName Win32_SystemDriver -ErrorAction SilentlyContinue | Where-Object {
            $_.Name -in @("WinDivert", "WinDivert1.4")
        } | ForEach-Object {
            $path = [string]$_.PathName
            [pscustomobject]@{
                Name = [string]$_.Name
                State = ([string]$_.State).ToLowerInvariant()
                Owned = ($path.IndexOf($script:BinDir, [StringComparison]::OrdinalIgnoreCase) -ge 0)
            }
        })
    } catch {
        return @()
    }
}

function Test-OwnedPath {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return $false }
    return ($Path.IndexOf($script:BinDir, [StringComparison]::OrdinalIgnoreCase) -ge 0)
}

function Update-State {
    $installed = (Test-Path -LiteralPath $script:Exe) -and (Test-Path -LiteralPath $script:Dll) -and (Test-Path -LiteralPath $script:Sys) -and (Test-Path -LiteralPath $script:List)
    $svc = Get-ServiceInfo
    $processes = @(Get-RepairProcesses)
    $ownedProcesses = @($processes | Where-Object { Test-OwnedPath ([string]$_.ExecutablePath) })
    if ($svc.Present -and $svc.State -eq "running" -and $svc.ProcessId -gt 0) {
        $serviceProcessSeen = @($ownedProcesses | Where-Object { [int]$_.ProcessId -eq $svc.ProcessId }).Count -gt 0
        if (-not $serviceProcessSeen) {
            $ownedProcesses += [pscustomobject]@{ ProcessId = $svc.ProcessId; ExecutablePath = $script:Exe }
        }
    }
    $drivers = @(Get-RepairDrivers)
    $runningDrivers = @($drivers | Where-Object { $_.State -eq "running" })
    $ownedDrivers = @($runningDrivers | Where-Object { $_.Owned })
    $enabled = ($svc.Present -and $svc.Owned -and $svc.State -eq "running" -and $ownedProcesses.Count -gt 0 -and $runningDrivers.Count -gt 0)
    Set-Field "UU_INSTALLED" @(1, 0)[-not $installed]
    Set-Field "UU_SERVICE" $svc.State
    Set-Field "UU_PROCESS" @(1, 0)[-not ($processes.Count -gt 0)]
    Set-Field "UU_PROCESS_OWNED" @(1, 0)[-not ($ownedProcesses.Count -gt 0)]
    Set-Field "UU_DRIVER" @(1, 0)[-not ($runningDrivers.Count -gt 0)]
    Set-Field "UU_DRIVER_OWNED" @(1, 0)[-not ($ownedDrivers.Count -gt 0)]
    if (-not (Test-Supported)) {
        Set-Field "UU_SUPPORTED" "0"
        Set-Field "UU_ENABLED" "0"
        Set-Field "UU_STATE" "unsupported"
        return
    }
    Set-Field "UU_SUPPORTED" "1"
    Set-Field "UU_ENABLED" @(0, 1)[$enabled]
    if ($enabled) {
        Set-Field "UU_STATE" "ready"
    } elseif ($svc.Present -or $ownedProcesses.Count -gt 0 -or ($ownedDrivers.Count -gt 0 -and $processes.Count -eq $ownedProcesses.Count)) {
        Set-Field "UU_STATE" "degraded"
    } else {
        Set-Field "UU_STATE" "off"
    }
}

function Write-Result {
    $lines = @()
    foreach ($key in $script:Fields.Keys) {
        $lines += ("{0}={1}" -f $key, $script:Fields[$key])
    }
    $text = ($lines -join "`r`n") + "`r`n"
    if ($ResultFile) {
        $utf8 = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::WriteAllText($ResultFile, $text, $utf8)
    }
    [Console]::Out.Write($text)
}

function Start-ElevatedSelf {
    $safeScript = $script:ScriptDir.Replace("'", "''")
    $scriptPath = Join-Path $script:ScriptDir "uu-ctl.ps1"
    $scriptPath = $scriptPath.Replace("'", "''")
    $temp = Join-Path ([System.IO.Path]::GetTempPath()) ("network-toolkit-uu-" + [Guid]::NewGuid().ToString("N") + ".kv")
    $command = "& '" + $scriptPath + "' -Action " + $Action + " -Child -ResultFile '" + $temp + "'"
    $encoded = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($command))
    try {
        $proc = Start-Process -FilePath "powershell.exe" -ArgumentList ("-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -EncodedCommand " + $encoded) -Verb RunAs -PassThru -Wait -ErrorAction Stop
    } catch {
        return @{ Success = $false; Message = $_.Exception.Message; Temp = $temp }
    }
    if (Test-Path -LiteralPath $temp) {
        return @{ Success = $true; Temp = $temp; ExitCode = $proc.ExitCode }
    }
    return @{ Success = $false; Message = ("Elevated helper exited without a result (code " + $proc.ExitCode + ")."); Temp = $temp }
}

function Wait-ServiceState {
    param([string]$Wanted, [int]$Attempts)
    for ($i = 0; $i -lt $Attempts; $i++) {
        $svc = Get-ServiceInfo
        if ((-not $svc.Present -and $Wanted -eq "absent") -or ($svc.Present -and $svc.State -eq $Wanted)) {
            return $true
        }
        Start-Sleep -Milliseconds 400
    }
    return $false
}

function Stop-And-RemoveOwnedService {
    $svc = Get-ServiceInfo
    if (-not $svc.Present) { return $true }
    if (-not $svc.Owned) {
        Set-Field "UU_ERROR" "A different service named NetworkToolkitUU is already installed; it was left untouched."
        return $false
    }
    if ($svc.State -ne "stopped") {
        $stop = Invoke-Sc @("stop", $script:ServiceName)
        if (-not (Wait-ServiceState -Wanted "stopped" -Attempts 25)) {
            Set-Field "UU_ERROR" ("Could not stop NetworkToolkitUU: " + $stop.Text)
            return $false
        }
    }
    $delete = Invoke-Sc @("delete", $script:ServiceName)
    if (-not (Wait-ServiceState -Wanted "absent" -Attempts 25)) {
        Set-Field "UU_ERROR" ("Could not remove NetworkToolkitUU: " + $delete.Text)
        return $false
    }
    return $true
}

function Stop-OwnedDriversIfUnused {
    # WinDivert is a shared kernel driver: if any goodbyedpi is still running,
    # leave the driver loaded instead of disrupting that process. Otherwise
    # unload only a driver whose image lives in this tool's runtime directory.
    if (@(Get-Process -Name "goodbyedpi" -ErrorAction SilentlyContinue).Count -gt 0) {
        return $true
    }
    $owned = @(Get-RepairDrivers | Where-Object { $_.Owned -and $_.State -eq "running" })
    foreach ($drv in $owned) {
        $stop = Invoke-Sc @("stop", $drv.Name)
        $stopped = $false
        for ($i = 0; $i -lt 25; $i++) {
            $running = @(Get-RepairDrivers | Where-Object { $_.Name -eq $drv.Name -and $_.State -eq "running" })
            if ($running.Count -eq 0) {
                $stopped = $true
                break
            }
            Start-Sleep -Milliseconds 240
        }
        if (-not $stopped) {
            Set-Field "UU_ERROR" ("Could not stop the owned WinDivert driver: " + $stop.Text)
            return $false
        }
        $delete = Invoke-Sc @("delete", $drv.Name)
        $removed = $false
        for ($i = 0; $i -lt 25; $i++) {
            $present = @(Get-RepairDrivers | Where-Object { $_.Name -eq $drv.Name })
            if ($present.Count -eq 0) {
                $removed = $true
                break
            }
            Start-Sleep -Milliseconds 240
        }
        if (-not $removed) {
            Set-Field "UU_ERROR" ("Could not remove the owned WinDivert driver service: " + $delete.Text)
            return $false
        }
    }
    return $true
}

function Invoke-Enable {
    Update-State
    if ($script:Fields.UU_ENABLED -eq "1") {
        Set-Field "UU_OK" "1"
        Set-Field "UU_CODE" "already_on"
        Set-Field "UU_ERROR" ""
        return
    }
    if (-not (Stop-And-RemoveOwnedService)) {
        Update-State
        Set-Field "UU_OK" "0"
        Set-Field "UU_CODE" "cleanup_failed"
        return
    }
    if (-not (Stop-OwnedDriversIfUnused)) {
        Update-State
        Set-Field "UU_OK" "0"
        Set-Field "UU_CODE" "cleanup_failed"
        return
    }
    Update-State

    $sources = @{
        "uu-goodbyedpi.exe"    = $script:Exe
        "uu-WinDivert.dll"     = $script:Dll
        "uu-WinDivert64.sys"   = $script:Sys
        "uu-uu163-blacklist.txt" = $script:List
    }
    try {
        [void][System.IO.Directory]::CreateDirectory($script:BinDir)
        foreach ($name in $sources.Keys) {
            $from = Join-Path $script:ScriptDir $name
            if (-not (Test-Path -LiteralPath $from -PathType Leaf)) {
                throw ("Missing bundled resource: " + $name)
            }
            [System.IO.File]::Copy($from, $sources[$name], $true)
        }
    } catch {
        Update-State
        Set-Field "UU_OK" "0"
        Set-Field "UU_CODE" "install_failed"
        Set-Field "UU_ERROR" $_.Exception.Message
        return
    }

    $binPath = '"' + $script:Exe + '" -3 -e 48 --wrong-chksum --blacklist "' + $script:List + '"'
    $create = Invoke-Sc @("create", $script:ServiceName, "binPath=", $binPath, "start=", "demand", "DisplayName=", "Network Toolkit UU Local Compatibility")
    if ($create.Code -ne 0) {
        Update-State
        Set-Field "UU_OK" "0"
        Set-Field "UU_CODE" "service_failed"
        Set-Field "UU_ERROR" ("Could not create NetworkToolkitUU: " + $create.Text)
        return
    }
    $start = Invoke-Sc @("start", $script:ServiceName)
    $ready = $false
    for ($i = 0; $i -lt 18; $i++) {
        Start-Sleep -Milliseconds 400
        Update-State
        if ($script:Fields.UU_ENABLED -eq "1") { $ready = $true; break }
    }
    if ($ready) {
        Set-Field "UU_OK" "1"
        Set-Field "UU_CODE" "ok"
        Set-Field "UU_ERROR" ""
        return
    }
    $detail = ("Engine did not become ready (service=" + $script:Fields.UU_SERVICE + ", process=" + $script:Fields.UU_PROCESS + ", driver=" + $script:Fields.UU_DRIVER + "). " + $start.Text).Trim()
    [void](Stop-And-RemoveOwnedService)
    Update-State
    Set-Field "UU_OK" "0"
    Set-Field "UU_CODE" "verify_failed"
    Set-Field "UU_ERROR" $detail
}

function Invoke-Disable {
    Update-State
    $hadService = (Get-ServiceInfo).Present
    $hadOwnedDriver = @(Get-RepairDrivers | Where-Object { $_.Owned -and $_.State -eq "running" }).Count -gt 0
    if (-not $hadService -and -not $hadOwnedDriver) {
        Set-Field "UU_OK" "1"
        Set-Field "UU_CODE" "already_off"
        Set-Field "UU_ERROR" ""
        return
    }
    if ($hadService -and -not (Stop-And-RemoveOwnedService)) {
        $code = "stop_failed"
        if ((Get-ServiceInfo).State -eq "stopped") { $code = "cleanup_failed" }
        Update-State
        Set-Field "UU_OK" "0"
        Set-Field "UU_CODE" $code
        return
    }
    if (-not (Stop-OwnedDriversIfUnused)) {
        Update-State
        Set-Field "UU_OK" "0"
        Set-Field "UU_CODE" "cleanup_failed"
        return
    }
    Start-Sleep -Milliseconds 300
    Update-State
    if ($script:Fields.UU_STATE -eq "degraded") {
        Set-Field "UU_OK" "0"
        Set-Field "UU_CODE" "cleanup_failed"
        return
    }
    Set-Field "UU_OK" "1"
    Set-Field "UU_CODE" "ok"
    Set-Field "UU_ERROR" ""
}

try {
    $supported = Test-Supported
    $admin = Test-Administrator
    Set-Field "UU_ADMIN" @(0, 1)[$admin]

    if (-not $supported) {
        Update-State
        Set-Field "UU_CODE" "unsupported"
        Set-Field "UU_ERROR" "UU local repair requires Windows 10/11 x64."
        if ($Action -eq "status") { Set-Field "UU_OK" "1" }
        Write-Result
        exit 0
    }

    if ($Action -eq "status") {
        Update-State
        Set-Field "UU_OK" "1"
        if ($script:Fields.UU_STATE -eq "degraded") {
            Set-Field "UU_CODE" "degraded"
            Set-Field "UU_ERROR" "NetworkToolkitUU is present but its process or WinDivert driver is not fully running."
        } else {
            Set-Field "UU_CODE" "ok"
            Set-Field "UU_ERROR" ""
        }
        Write-Result
        exit 0
    }

    if (-not $admin) {
        if ($Child) {
            Update-State
            Set-Field "UU_OK" "0"
            Set-Field "UU_CODE" "elevation_failed"
            Set-Field "UU_ERROR" "The elevated helper is not running with administrator rights."
            Write-Result
            exit 0
        }
        $elevated = Start-ElevatedSelf
        if ($elevated.Success) {
            try {
                $raw = [System.IO.File]::ReadAllText($elevated.Temp, [System.Text.Encoding]::UTF8)
                Remove-Item -LiteralPath $elevated.Temp -Force -ErrorAction SilentlyContinue
                [Console]::Out.Write($raw)
                exit 0
            } catch {
                Set-Field "UU_ERROR" ("Could not read the elevated helper result: " + $_.Exception.Message)
            }
        } else {
            Set-Field "UU_ERROR" ("Administrator approval was cancelled or unavailable. " + $elevated.Message)
        }
        Update-State
        Set-Field "UU_OK" "0"
        Set-Field "UU_CODE" "cancelled"
        Write-Result
        exit 0
    }

    Set-Field "UU_ADMIN" "1"
    if ($Action -eq "enable") {
        Invoke-Enable
    } else {
        Invoke-Disable
    }
    Write-Result
    exit 0
} catch {
    try { Update-State } catch { }
    Set-Field "UU_OK" "0"
    Set-Field "UU_CODE" "unexpected"
    Set-Field "UU_ERROR" $_.Exception.Message
    Write-Result
    exit 0
}

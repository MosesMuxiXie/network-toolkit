# hosts 三段「兄弟段字节不变」共用校验（K2 / spec §6.2 H5）。
#
# 语义：某个通道写完自己那段之后，另外两段的 BEGIN…END 必须逐字节不变；
#       兄弟段写前不存在 ⇒ 写后也不得出现；违反时要指明是哪一段被动过。
# 本文件只放纯函数（不读写 hosts、不产生副作用），由 SteamProxy.ps1 /
# cm-splitter.ps1 / steam-download.ps1 通过 dot-source 复用。

$script:SuHostsSegments = @(
    @{ Kind = 'community'; Name = '社区段'; Begin = '# === SteamCommunity BEGIN ==='; End = '# === SteamCommunity END ===' },
    @{ Kind = 'cm';        Name = 'CM 段';  Begin = '# === SteamCM BEGIN ===';        End = '# === SteamCM END ===' },
    @{ Kind = 'download';  Name = '下载段'; Begin = '# === SteamDownload BEGIN ===';  End = '# === SteamDownload END ===' }
)

function Get-HostsSegmentList {
    return $script:SuHostsSegments
}

# 取一段的「全行原文」：从 BEGIN 所在行首到 END 行尾（含行尾换行）。
# 段不存在返回 $null（不是空串，调用方要能区分「没有」和「空段」）。
function Get-HostsBlockRaw {
    param([string]$Text, [string]$Begin, [string]$End)
    if ($null -eq $Text) { return $null }
    $i = $Text.IndexOf($Begin, [StringComparison]::Ordinal)
    if ($i -lt 0) { return $null }
    # marker 本身就在行首，$i 即该行首；不能往前多吃上一行的换行，
    # 否则兄弟段比对会把「前一段有无结尾换行」也算进来。
    $s = $i
    $j = $Text.IndexOf($End, $i, [StringComparison]::Ordinal)
    if ($j -ge 0) { $e = $j + $End.Length } else { $e = $Text.Length }
    if ($e -lt $Text.Length -and $Text.Substring($e).StartsWith("`r`n")) { $e += 2 }
    elseif ($e -lt $Text.Length -and $Text[$e] -eq "`n") { $e += 1 }
    return $Text.Substring($s, $e - $s)
}

# $Before/$After 是写入前后的整份 hosts 文本；$SelfKind 是本次写的那一段。
# 返回 @{ Ok = $true/$false; Err = '哪段被动过' }。
function Test-HostsSiblingUnchanged {
    param([string]$Before, [string]$After, [string]$SelfKind)
    $bad = New-Object 'System.Collections.Generic.List[string]'
    foreach ($seg in $script:SuHostsSegments) {
        if ($seg.Kind -eq $SelfKind) { continue }
        $b = Get-HostsBlockRaw $Before $seg.Begin $seg.End
        $a = Get-HostsBlockRaw $After $seg.Begin $seg.End
        if ($null -eq $b -and $null -eq $a) { continue }
        if ($null -eq $b -and $null -ne $a) { $bad.Add($seg.Name + ' 在本通道写入时被新增'); continue }
        if ($null -ne $b -and $null -eq $a) { $bad.Add($seg.Name + ' 在本通道写入时被删除'); continue }
        if ($b -cne $a) { $bad.Add($seg.Name + ' 字节被改动') }
    }
    if ($bad.Count -eq 0) { return @{ Ok = $true; Err = '' } }
    return @{ Ok = $false; Err = ('hosts 兄弟段校验失败：' + ($bad -join '；')) }
}

# 只校验某一段：写前不存在 ⇒ 写后不得出现；存在 ⇒ 逐字节相等。
function Test-HostsBlockUnchanged {
    param([string]$Before, [string]$After, [string]$Begin, [string]$End, [string]$Name)
    $b = Get-HostsBlockRaw $Before $Begin $End
    $a = Get-HostsBlockRaw $After $Begin $End
    if ($null -eq $b -and $null -eq $a) { return @{ Ok = $true; Err = '' } }
    if ($null -eq $b -and $null -ne $a) { return @{ Ok = $false; Err = ($Name + ' 被新增') } }
    if ($null -ne $b -and $null -eq $a) { return @{ Ok = $false; Err = ($Name + ' 被删除') } }
    if ($b -cne $a) { return @{ Ok = $false; Err = ($Name + ' 字节被改动') } }
    return @{ Ok = $true; Err = '' }
}

# 删除一段（含残缺段）。默认只删「段自身行 + 段自己的行终止符」，段前字节一律不动
# （F30/H1：段在 EOF 且段前没有分隔空行时，段前那一行换行属于原文件，必须保留）。
# 只有本通道写入时确实补过分隔换行（各脚本自己记账）才置 -ReclaimSeparator=true，
# 对称回收那一个换行，保证 enable→disable 逐字节可逆。
function Remove-HostsBlockText {
    param([string]$Text, [string]$Begin, [string]$End, [bool]$ReclaimSeparator = $false)
    if ($null -eq $Text) { return '' }
    $t = $Text
    while ($true) {
        $i = $t.IndexOf($Begin, [StringComparison]::Ordinal)
        if ($i -lt 0) { break }
        $j = $t.IndexOf($End, $i, [StringComparison]::Ordinal)
        if ($j -ge 0) { $e = $j + $End.Length } else { $e = $t.Length }
        if ($e -lt $t.Length -and $t.Substring($e).StartsWith("`r`n")) { $e += 2 }
        elseif ($e -lt $t.Length -and $t[$e] -eq "`n") { $e += 1 }
        $s = $i
        # 只有段块一直延伸到文件末尾，块前那个换行才可能是追加时插入的分隔；
        # 段在文件中间时，块前换行属于上一行自己的行终止符，必须原样保留。
        if ($ReclaimSeparator -and $e -ge $t.Length) {
            if ($s -ge 2 -and $t.Substring($s - 2, 2) -eq "`r`n") { $s -= 2 }
            elseif ($s -ge 1 -and $t[$s - 1] -eq "`n") { $s -= 1 }
        }
        $t = $t.Remove($s, $e - $s)
    }
    return $t
}
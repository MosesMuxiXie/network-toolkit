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
    param([string]$Text, [string]$Begin, [string]$End, [bool]$ReclaimSeparator = $false, [bool]$ReclaimAtEofOnly = $true)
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
        if ($ReclaimSeparator) {
            # F38-heal：本产品写段一律是「base + 一个换行 + 段块」，因此段前出现两个连续换行
            # 就说明其中一个是自己补的分隔空行，可以确定性地回收——与段在中间还是末尾无关。
            # 只有一个换行时，段是直接贴在上一行之后（旧版本或手工插入），那个换行属于原文件。
            $nlLen = 1
            if ($t.IndexOf("`r`n", [StringComparison]::Ordinal) -ge 0) { $nlLen = 2 }
            $twoNl = $false
            if ($s -ge ($nlLen * 2)) {
                $a1 = $t.Substring($s - $nlLen, $nlLen)
                $a2 = $t.Substring($s - ($nlLen * 2), $nlLen)
                if (($a1 -eq "`r`n" -or $a1 -eq "`n") -and ($a2 -eq "`r`n" -or $a2 -eq "`n")) { $twoNl = $true }
            }
            # 带 meta 的精确回收（ReclaimAtEofOnly=$false）允许段在 EOF 时按单换行回收。
            if ($twoNl -or ($e -ge $t.Length -and (-not $ReclaimAtEofOnly))) {
                if ($s -ge 2 -and $t.Substring($s - 2, 2) -eq "`r`n") { $s -= 2 }
                elseif ($s -ge 1 -and $t[$s - 1] -eq "`n") { $s -= 1 }
            }
        }
        $t = $t.Remove($s, $e - $s)
    }
    return $t
}

# ==================== F38：写段记账与「逐字节还原」判定 ====================
# 每个通道写段前把 base（也就是 disable 之后应该还原成的那份 hosts）的字节数
# 与 SHA256 记进 StateDir；删除段时同时算两个候选：
#   A = 回收本通道写入时补的分隔换行    B = 不回收
# 与 base 指纹相等的那一个胜出。只有「删完之后文件里已经没有别的 Steam 段」
# （本通道是最后一段）时，两个候选都不等才报错——多通道串联时，中间那段本来
# 就不等于自己 enable 时的 base，靠 A/B 与调用顺序无关地取到正确字节。
function Get-HostsTextFingerprint {
    param([string]$Text)
    if ($null -eq $Text) { $Text = '' }
    $bytes = [Text.Encoding]::UTF8.GetBytes($Text)
    $sha = [Security.Cryptography.SHA256]::Create()
    try { $h = $sha.ComputeHash($bytes) } finally { $sha.Dispose() }
    $hex = ($h | ForEach-Object { $_.ToString('x2') }) -join ''
    return @{ Size = $bytes.Length; Sha256 = $hex }
}

function Get-HostsMetaPath {
    param([string]$StateDir, [string]$Kind)
    return (Join-Path $StateDir ('hosts-meta-' + $Kind + '.json'))
}

# 返回 $true 表示记账成功；失败不抛（记账失败不能连累 hosts 写入）。
function Save-HostsWriteMeta {
    param([string]$StateDir, [string]$Kind, [bool]$SepAdded, [string]$BaseText)
    try {
        if (-not $StateDir) { return $false }
        if (-not (Test-Path -LiteralPath $StateDir)) { New-Item -ItemType Directory -Path $StateDir -Force | Out-Null }
        if ($null -eq $BaseText) { $BaseText = '' }
        $fp = Get-HostsTextFingerprint $BaseText
        $json = (@{ kind = $Kind; sep_added = [int]$SepAdded; base_size = [int]$fp.Size; base_sha256 = [string]$fp.Sha256; written = (Get-Date).ToString('o') } | ConvertTo-Json -Compress)
        $path = Get-HostsMetaPath $StateDir $Kind
        $tmp = $path + '.tmp'
        [IO.File]::WriteAllText($tmp, $json, (New-Object Text.UTF8Encoding($false)))
        Move-Item -LiteralPath $tmp -Destination $path -Force
        return $true
    } catch { return $false }
}

function Read-HostsWriteMeta {
    param([string]$StateDir, [string]$Kind)
    try {
        if (-not $StateDir) { return $null }
        $path = Get-HostsMetaPath $StateDir $Kind
        if (-not (Test-Path -LiteralPath $path)) { return $null }
        $raw = [IO.File]::ReadAllText($path, (New-Object Text.UTF8Encoding($false)))
        if (-not $raw -or -not $raw.Trim()) { return $null }
        $o = $raw | ConvertFrom-Json
        return @{ SepAdded = [int]$o.sep_added; BaseSize = [int]$o.base_size; BaseSha256 = [string]$o.base_sha256 }
    } catch { return $null }
}

function Remove-HostsWriteMeta {
    param([string]$StateDir, [string]$Kind)
    try {
        if (-not $StateDir) { return }
        Remove-Item -LiteralPath (Get-HostsMetaPath $StateDir $Kind) -Force -ErrorAction SilentlyContinue
    } catch { }
}

function Test-HostsHasOtherSegment {
    param([string]$Text, [string]$SelfKind)
    if ($null -eq $Text) { return $false }
    foreach ($seg in $script:SuHostsSegments) {
        if ($seg.Kind -eq $SelfKind) { continue }
        if ($Text.IndexOf($seg.Begin, [StringComparison]::Ordinal) -ge 0) { return $true }
    }
    return $false
}

# 返回 @{ Text; Which; Matched; HasMeta; Err }
function Remove-HostsBlockExact {
    param([string]$Text, [string]$Begin, [string]$End, [string]$Kind, [string]$StateDir, [bool]$ReclaimSeparator = $false)
    $meta = Read-HostsWriteMeta $StateDir $Kind
    if (-not $meta) {
        $legacy = Remove-HostsBlockText -Text $Text -Begin $Begin -End $End -ReclaimSeparator $ReclaimSeparator
        return @{ Text = $legacy; Which = 'legacy'; Matched = $false; HasMeta = $false; Err = '' }
    }
    $reclaim = ([int]$meta.SepAdded -eq 1)
    $a = Remove-HostsBlockText -Text $Text -Begin $Begin -End $End -ReclaimSeparator $reclaim -ReclaimAtEofOnly $false
    $b = Remove-HostsBlockText -Text $Text -Begin $Begin -End $End -ReclaimSeparator $false
    $fa = Get-HostsTextFingerprint $a
    $fb = Get-HostsTextFingerprint $b
    if ($fa.Size -eq $meta.BaseSize -and $fa.Sha256 -eq $meta.BaseSha256) { return @{ Text = $a; Which = 'A'; Matched = $true; HasMeta = $true; Err = '' } }
    if ($fb.Size -eq $meta.BaseSize -and $fb.Sha256 -eq $meta.BaseSha256) { return @{ Text = $b; Which = 'B'; Matched = $true; HasMeta = $true; Err = '' } }
    $err = ''
    if (-not (Test-HostsHasOtherSegment $b $Kind)) {
        $bs = [string]$meta.BaseSha256
        if ($bs.Length -gt 8) { $bs = $bs.Substring(0, 8) }
        $ns = [string]$fa.Sha256
        if ($ns.Length -gt 8) { $ns = $ns.Substring(0, 8) }
        $err = '无法逐字节还原（base=' + [int]$meta.BaseSize + 'B/' + $bs + '，now=' + [int]$fa.Size + 'B/' + $ns + '）'
    }
    return @{ Text = $a; Which = 'A'; Matched = $false; HasMeta = $true; Err = $err }
}
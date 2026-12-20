<#
.SYNOPSIS
  Ryzen_CO_AutoTune Core Pure Module (v1.6)
  Zero hardware/SMU/Win32/GUI dependencies. Designed for direct Pester/unit testing
  and 1:1 mapping to a future Rust `co-core` crate.
#>

Set-StrictMode -Off

$script:CoreSchemaVersion = 1
$script:StructuralMinCO   = -100
$script:StructuralMaxCO   = 100
$script:ValidScreenTests  = @('Pi', 'BKT', 'VT3', 'BBP', 'N63', 'SFTv4', 'FFTv4')
$script:InvariantCulture  = [System.Globalization.CultureInfo]::InvariantCulture

function Get-CoreSchemaVersion {
    return $script:CoreSchemaVersion
}

function Get-ValidScreenTests {
    return [string[]]$script:ValidScreenTests
}

function Resolve-CanonicalScreenTest {
    param([string]$InputName)
    if ([string]::IsNullOrWhiteSpace($InputName)) { return $null }
    $trimmed = $InputName.Trim()
    if ([string]::Equals($trimmed, 'FFT', [System.StringComparison]::OrdinalIgnoreCase)) { return 'FFTv4' }
    if ([string]::Equals($trimmed, 'NTT63', [System.StringComparison]::OrdinalIgnoreCase)) { return 'N63' }
    if ([string]::Equals($trimmed, 'VSTv3', [System.StringComparison]::OrdinalIgnoreCase)) { return 'VT3' }
    foreach ($t in $script:ValidScreenTests) {
        if ([string]::Equals($t, $trimmed, [System.StringComparison]::OrdinalIgnoreCase)) {
            return $t
        }
    }
    return $null
}

<#
.SYNOPSIS
  Picks the largest y-cruncher Pi benchmark size that fits comfortably in free physical RAM.
  Returns $null when free RAM is too low for even Pi 1B (caller can fall back to stress BKT).
#>
function Resolve-PiBenchTier {
    param([double]$FreeRamGiB)
    if ($FreeRamGiB -ge 23.8) {
        return [pscustomobject]@{ SizeArg = '5b'; Label = 'Pi 5B'; ApproxGiB = 22.3; TimeoutSec = 420 }
    }
    if ($FreeRamGiB -ge 13.3) {
        return [pscustomobject]@{ SizeArg = '2.5b'; Label = 'Pi 2.5B'; ApproxGiB = 11.8; TimeoutSec = 240 }
    }
    if ($FreeRamGiB -ge 6.0) {
        return [pscustomobject]@{ SizeArg = '1b'; Label = 'Pi 1B'; ApproxGiB = 4.72; TimeoutSec = 150 }
    }
    return $null
}

<#
.SYNOPSIS
  Resolves single-CCD active physical core slot indices from ZenStates-Core topology object.
  Rejects multi-CCD / multi-CCX CPUs explicitly in v1.5.
#>
function Resolve-SingleCcdTopology {
    param($Topology)
    if ($null -eq $Topology) {
        return [pscustomobject]@{ Supported = $false; Reason = '无法读取 CPU 拓扑信息'; CoreCount = 0; CoreSlots = @(); CCDs = 0; CCXs = 0 }
    }
    $ccds = [int]$Topology.ccds
    $ccxs = [int]$Topology.ccxs
    $physCores = [int]$Topology.physicalCores
    if ($physCores -le 0) { $physCores = [int]$Topology.cores }
    $coresPerCcx = [int]$Topology.coresPerCcx
    if ($coresPerCcx -le 0) { $coresPerCcx = $physCores }

    if ($ccds -ne 1) {
        return [pscustomobject]@{
            Supported = $false
            Reason    = "检测到 $ccds 个 CCD，当前 v1.5 仅支持单 CCD 处理器"
            CoreCount = $physCores
            CoreSlots = @()
            CCDs      = $ccds
            CCXs      = $ccxs
        }
    }
    if ($ccxs -ne 1) {
        return [pscustomobject]@{
            Supported = $false
            Reason    = "检测到 $ccxs 个 CCX，当前 v1.5 仅支持单 CCD 单 CCX 处理器"
            CoreCount = $physCores
            CoreSlots = @()
            CCDs      = $ccds
            CCXs      = $ccxs
        }
    }
    if ($physCores -le 0 -or $physCores -gt 16) {
        return [pscustomobject]@{
            Supported = $false
            Reason    = "检测到异常物理核心数: $physCores"
            CoreCount = $physCores
            CoreSlots = @()
            CCDs      = $ccds
            CCXs      = $ccxs
        }
    }

    # Build active slot indices honoring coreDisableMap[0] (handles fused-off cores on 6-core SKUs like 7600X/9600X)
    $disableMask = [uint32]0
    if ($null -ne $Topology.coreDisableMap -and @($Topology.coreDisableMap).Count -gt 0) {
        $rawMask = @($Topology.coreDisableMap)[0]
        $tmpMask = [uint32]0
        if ($rawMask -is [uint32] -or $rawMask -is [uint16] -or $rawMask -is [byte]) {
            $disableMask = [uint32]$rawMask
        } elseif ($rawMask -is [int] -or $rawMask -is [long] -or $rawMask -is [int16]) {
            if ([long]$rawMask -ge 0 -and [long]$rawMask -le [uint32]::MaxValue) { $disableMask = [uint32]$rawMask }
        } elseif ([uint32]::TryParse([string]$rawMask, [ref]$tmpMask)) {
            $disableMask = $tmpMask
        }
    }
    $scanCount = [Math]::Max($coresPerCcx, $physCores)
    if ($scanCount -gt 16) { $scanCount = 16 }

    $slots = New-Object System.Collections.Generic.List[int]
    for ($bit = 0; $bit -lt $scanCount; $bit++) {
        $isDisabled = (($disableMask -band ([uint32]1 -shl $bit)) -ne 0)
        if (-not $isDisabled) {
            [void]$slots.Add($bit)
        }
    }

    if ($slots.Count -ne $physCores) {
        # Fallback cleanly if firmware leaves disableMap empty/unexpected
        $slots.Clear()
        for ($i = 0; $i -lt $physCores; $i++) { [void]$slots.Add($i) }
    }

    return [pscustomobject]@{
        Supported = $true
        Reason    = ''
        CoreCount = $slots.Count
        CoreSlots = [int[]]$slots.ToArray()
        CCDs      = $ccds
        CCXs      = $ccxs
    }
}

function Sanitize-CsvText {
    param([string]$Text)
    if ($null -eq $Text) { return '' }
    return (($Text -replace '[\r\n"]+', ' ') -replace ',', ';').Trim()
}

function Test-StrictIntValue {
    param($Value, [ref]$OutInt)
    if ($null -eq $Value) { return $false }
    if ($Value -is [bool] -or $Value -is [double] -or $Value -is [float] -or $Value -is [decimal]) {
        return $false
    }
    if ($Value -is [int] -or $Value -is [long] -or $Value -is [int16] -or $Value -is [byte]) {
        if ([long]$Value -lt [int]::MinValue -or [long]$Value -gt [int]::MaxValue) { return $false }
        $OutInt.Value = [int]$Value
        return $true
    }
    if ($Value -is [string]) {
        # Reject leading/trailing whitespace, signs other than '-', decimals
        if ($Value -notmatch '^(0|-?[1-9]\d*)$') { return $false }
        return [int]::TryParse($Value, [System.Globalization.NumberStyles]::AllowLeadingSign, $script:InvariantCulture, $OutInt)
    }
    return $false
}

<#
.SYNOPSIS
  Structural CO validation (independent of user tuning MinCO/MaxCO so history is never dropped).
#>
function Test-StructuralCO {
    param(
        $CO,
        [int]$ExpectedCount = 0
    )
    if ($null -eq $CO) { return $false }
    if ($CO -is [string] -or $CO -is [System.Collections.IDictionary] -or ($CO -isnot [System.Collections.IEnumerable])) {
        return $false
    }
    $arr = @($CO)
    if ($arr.Count -le 0) { return $false }
    if ($ExpectedCount -gt 0 -and $arr.Count -ne $ExpectedCount) { return $false }

    $v = 0
    foreach ($item in $arr) {
        if (-not (Test-StrictIntValue $item ([ref]$v))) { return $false }
        if ($v -lt $script:StructuralMinCO -or $v -gt $script:StructuralMaxCO) { return $false }
    }
    return $true
}

<#
.SYNOPSIS
  Tuning-bounds CO validation (enforces user's active MinCO..MaxCO range before applying to SMU).
#>
function Test-TuningCO {
    param(
        $CO,
        [int]$ExpectedCount = 0,
        [int]$MinCO = -50,
        [int]$MaxCO = 0
    )
    if (-not (Test-StructuralCO -CO $CO -ExpectedCount $ExpectedCount)) { return $false }
    foreach ($item in @($CO)) {
        $v = [int]$item
        if ($v -lt $MinCO -or $v -gt $MaxCO) { return $false }
    }
    return $true
}

function ConvertTo-IntArray {
    param($CO)
    $list = New-Object System.Collections.Generic.List[int]
    foreach ($item in @($CO)) { [void]$list.Add([int]$item) }
    return [int[]]$list.ToArray()
}

function Format-CO {
    param([int[]]$CO)
    if ($null -eq $CO -or $CO.Count -eq 0) { return 'N/A' }
    $parts = for ($i = 0; $i -lt $CO.Count; $i++) { 'C{0}:{1}' -f $i, $CO[$i] }
    return ($parts -join ' ')
}

function Get-RelSignature {
    param([int[]]$CO)
    if ($null -eq $CO -or $CO.Count -eq 0) { return '' }
    $c0 = $CO[0]
    $diffs = for ($i = 0; $i -lt $CO.Count; $i++) { $CO[$i] - $c0 }
    return ($diffs -join ',')
}

function Get-COSum {
    param([int[]]$CO)
    $s = 0
    foreach ($v in $CO) { $s += $v }
    return $s
}

function Format-TimeSpanSec {
    param([int]$Seconds)
    if ($Seconds -lt 0) { $Seconds = 0 }
    $m = [int][Math]::Floor($Seconds / 60)
    $s = [int]($Seconds % 60)
    return ('{0:D2}:{1:D2}' -f $m, $s)
}

function Format-InvariantDouble {
    param([double]$Value, [int]$Decimals = 4, [switch]$Signed)
    $fmt = if ($Signed) { "+0.$('0'*$Decimals);-0.$('0'*$Decimals);0.$('0'*$Decimals)" } else { "F$Decimals" }
    return $Value.ToString($fmt, $script:InvariantCulture)
}

function Parse-UtcRoundtrip {
    param([string]$Text)
    return [datetime]::Parse($Text, $script:InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
}

function Test-RebootBetweenSentinel {
    param(
        [string]$StartTimeUtc,
        [string]$BootTimeUtc,
        [datetime]$NowUtc,
        [double]$CurUptimeSec,
        [double]$StartUptimeSec = -1
    )
    try {
        $startUtc = Parse-UtcRoundtrip $StartTimeUtc
        $savedBootUtc = Parse-UtcRoundtrip $BootTimeUtc
        $wallElapsed = ($NowUtc - $startUtc).TotalSeconds
        # Fast reboot after start (uptime reset or shorter than wall elapsed minus small jitter)
        if (($CurUptimeSec + 5.0) -lt $wallElapsed) { return $true }
        if ($StartUptimeSec -ge 0 -and $CurUptimeSec -lt ($StartUptimeSec - 5.0)) { return $true }
        # Boot timestamp changed by >60s
        if ([Math]::Abs(($NowUtc.AddSeconds(-$CurUptimeSec) - $savedBootUtc).TotalSeconds) -gt 60.0) { return $true }
    } catch {}
    return $false
}

function Get-CompletedIterCount {
    param(
        [string]$Text,
        [string]$TestName
    )
    if ([string]::IsNullOrEmpty($Text) -or [string]::IsNullOrEmpty($TestName)) { return 0 }
    $count = 0
    $curIter = -1
    $passPattern = if ($TestName -eq 'COMBO' -or $TestName -match '\s') {
        '^\s*Running\s+[A-Za-z0-9]+:\s+Passed\b'
    } else {
        $escaped = [regex]::Escape($TestName)
        "^\s*Running\s+${escaped}:\s+Passed\b"
    }
    foreach ($line in ($Text -split "`r?`n")) {
        if ($line -match '^\s*Iteration:\s*(\d+)\b') {
            $curIter = [int]$Matches[1]
        } elseif ($curIter -ge 1 -and $line -match $passPattern) {
            $count++
            # Keep $curIter only when counting multi-component rotation inside a single Iteration block
            if ($TestName -ne 'COMBO' -and $TestName -notmatch '\s') { $curIter = -1 }
        }
    }
    return $count
}

<#
.SYNOPSIS
  Checks only lines emitted AFTER y-cruncher starts stress testing so exe paths containing
  "Exception"/"Failed"/"Mismatch" never cause false kills.
#>
function Find-YcStressErrors {
    param([string]$Text)
    if ([string]::IsNullOrEmpty($Text)) { return @() }
    $lines = $Text -split "`r?`n"
    $started = $false
    $errs = New-Object System.Collections.Generic.List[string]
    foreach ($ln in $lines) {
        if (-not $started) {
            if ($ln -match 'Start Stress-Testing!|Allocating Memory\.\.\.|^\s*Iteration:\s*\d+|Begin Computation:|Working Memory\.\.\.') {
                $started = $true
            }
            continue
        }
        if ($ln -match '^\s*(Exception Encountered:|StressTestFailedException|AlgorithmFailedException|ConvolutionFailedException|Coefficient is too large|Bottom word mismatch|Error\(s\) encountered on logical core|Running\s+\S+:\s+Failed\b)') {
            [void]$errs.Add($ln.Trim())
            if ($errs.Count -ge 4) { break }
        }
    }
    return [string[]]$errs.ToArray()
}

function Test-AidaErrorText {
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return $false }
    return ($Text -match 'Hardware failure|failure detected|Warning:\s+Hardware|硬件故障|检测到硬件|警告[:：]\s*硬件|已停止')
}

function Parse-COInputStrict {
    param(
        [string]$InputStr,
        [int[]]$CurrentCO,
        [int]$MinCO = -50,
        [int]$MaxCO = 0
    )
    if ($null -eq $CurrentCO -or $CurrentCO.Count -eq 0) {
        throw '当前 CO 列表为空。'
    }
    if ($null -eq $InputStr) { return [int[]]$CurrentCO }
    $s = $InputStr.Trim()
    if ($s -eq '') { return [int[]]$CurrentCO }

    # Explicit signed delta (+N / -N)
    if ($s -match '^([+-])(\d+)$') {
        $delta = 0
        if (-not [int]::TryParse($s, [ref]$delta) -or $delta -lt -100 -or $delta -gt 100) {
            throw "偏移量超出范围或格式无效: $s"
        }
        $out = New-Object System.Collections.Generic.List[int]
        foreach ($v in $CurrentCO) {
            [void]$out.Add([Math]::Max($MinCO, [Math]::Min($MaxCO, $v + $delta)))
        }
        return [int[]]$out.ToArray()
    }

    # Explicit list (ASCII comma or whitespace only; reject leading/trailing/empty comma tokens)
    if ($s -match '(^,)|(,$)|(,,)') {
        throw "输入格式无效（存在多余或缺失的逗号）: $s"
    }
    $rawParts = @($s -split '[,\s]+' | Where-Object { $_ -ne '' })
    if ($rawParts.Count -ne $CurrentCO.Count) {
        throw "请输入 $($CurrentCO.Count) 个半角逗号/空格分隔的整数，或带正负号偏移量（如 +2 / -2）。"
    }
    $parsed = New-Object System.Collections.Generic.List[int]
    foreach ($p in $rawParts) {
        $iv = 0
        if (-not (Test-StrictIntValue $p ([ref]$iv)) -or $iv -lt $MinCO -or $iv -gt $MaxCO) {
            throw "CO 数值无效或超出范围 ($MinCO~$MaxCO): $p"
        }
        [void]$parsed.Add($iv)
    }
    return [int[]]$parsed.ToArray()
}

function Find-FreezeHazardFromRecords {
    param(
        $Records,
        [int]$TargetFmax,
        [int[]]$TargetCO
    )
    if ($null -eq $Records -or $null -eq $TargetCO -or $TargetCO.Count -eq 0) { return $null }
    $tLen = $TargetCO.Count
    $tSig = Get-RelSignature $TargetCO
    $tSum = Get-COSum $TargetCO
    $matched = $null
    $matchedSum = [int]::MinValue

    foreach ($r in @($Records)) {
        if ($r.fmax_mhz -ne $TargetFmax -or $r.status -notmatch '^FAIL_.*_FREEZE$') { continue }
        $fCO = [int[]]$r.co
        if ($fCO.Count -ne $tLen) { continue }
        $fSig = Get-RelSignature $fCO
        $fSum = Get-COSum $fCO
        $sameSigRisk = ($fSig -eq $tSig) -and ($tSum -le $fSum)
        $allCoreRisk = $true
        for ($i = 0; $i -lt $tLen; $i++) {
            if ($TargetCO[$i] -gt $fCO[$i]) { $allCoreRisk = $false; break }
        }
        if ($sameSigRisk -or $allCoreRisk) {
            if ($fSum -gt $matchedSum) {
                $matchedSum = $fSum
                $matched = $r
            }
        }
    }
    return $matched
}

function Find-SafeFallbackCOFromRecords {
    param(
        $Records,
        [int]$TargetFmax,
        [int[]]$FreezeCO
    )
    if ($null -eq $Records -or $null -eq $FreezeCO -or $FreezeCO.Count -eq 0) { return $null }
    $len = $FreezeCO.Count
    $fSum = Get-COSum $FreezeCO
    $fSig = Get-RelSignature $FreezeCO
    $rows = @($Records | Where-Object { $_.fmax_mhz -eq $TargetFmax -and @($_.co).Count -eq $len })
    $best = $null
    $bestSum = [int]::MaxValue

    # 1) Prefer strictly safer FINAL_STABLE or PASS_* in the same relative signature
    foreach ($r in $rows) {
        if ($r.status -notin @('FINAL_STABLE','PASS_BKT','PASS_VT3','PASS_BBP','PASS_N63','PASS_SFTv4')) { continue }
        $rCO = [int[]]$r.co
        $rSum = Get-COSum $rCO
        if ((Get-RelSignature $rCO) -eq $fSig -and $rSum -gt $fSum -and $rSum -lt $bestSum) {
            $bestSum = $rSum
            $best = $rCO
        }
    }
    if ($null -ne $best) { return $best }

    # 2) ALIGNED_BASE fallback ONLY if EVERY core is >= FreezeCO[i] (never deeper on any core)
    $aligned = @($rows | Where-Object { $_.status -eq 'ALIGNED_BASE' })
    for ($idx = $aligned.Count - 1; $idx -ge 0; $idx--) {
        $aCO = [int[]]$aligned[$idx].co
        $allSaferOrEq = $true
        $anyStrictlySafer = $false
        for ($i = 0; $i -lt $len; $i++) {
            if ($aCO[$i] -lt $FreezeCO[$i]) { $allSaferOrEq = $false; break }
            if ($aCO[$i] -gt $FreezeCO[$i]) { $anyStrictlySafer = $true }
        }
        if ($allSaferOrEq -and $anyStrictlySafer) {
            return $aCO
        }
    }
    return $null
}

function Get-RecommendedBaselineFromRecords {
    param(
        $Records,
        [int]$TargetFmax,
        [string]$ScreenTest,
        [int]$CoreCount,
        [int]$StepVal = 2,
        [int]$MinCO = -50
    )
    $res = [ordered]@{
        TargetFmax        = $TargetFmax
        ScreenTest        = $ScreenTest
        HasAlignedBase    = $false
        AlignedCO         = $null
        AlignedTime       = $null
        AlignedSig        = $null
        HasBestPass       = $false
        BestPassCO        = $null
        BestPassStatus    = $null
        BestPassTime      = $null
        NextDeeperCO      = $null
        NextAlreadyFailed = $false
        NextFailStatus    = ''
    }
    $rows = @($Records | Where-Object { $_.fmax_mhz -eq $TargetFmax -and @($_.co).Count -eq $CoreCount })
    if ($rows.Count -eq 0) { return [pscustomobject]$res }

    $alignedRows = @($rows | Where-Object { $_.status -eq 'ALIGNED_BASE' })
    if ($alignedRows.Count -gt 0) {
        $lastAligned = $alignedRows[-1]
        $res.HasAlignedBase = $true
        $res.AlignedCO      = [int[]]$lastAligned.co
        $res.AlignedTime    = $lastAligned.timestamp
        $res.AlignedSig     = Get-RelSignature $lastAligned.co
    }

    $passStatusSet = @("PASS_${ScreenTest}", 'FINAL_STABLE')
    $failRecords = New-Object System.Collections.Generic.List[object]
    $bestPassRow = $null
    $bestPassSum = [int]::MaxValue

    foreach ($r in $rows) {
        $rco = [int[]]$r.co
        $rSig = Get-RelSignature $rco
        $rsum = Get-COSum $rco
        if ($r.status -match '^FAIL_') {
            [void]$failRecords.Add([pscustomobject]@{ Status=$r.status; CO=$rco; Sig=$rSig; Sum=$rsum; Time=$r.timestamp })
            continue
        }
        if ($res.AlignedSig -and ($rSig -ne $res.AlignedSig)) { continue }
        if ($passStatusSet -contains $r.status) {
            if ($rsum -le $bestPassSum) {
                $bestPassSum = $rsum
                $bestPassRow = $r
            }
        }
    }

    if ($null -ne $bestPassRow) {
        $res.HasBestPass    = $true
        $res.BestPassCO     = [int[]]$bestPassRow.co
        $res.BestPassStatus = $bestPassRow.status
        $res.BestPassTime   = $bestPassRow.timestamp

        $deeper = [int[]]@(for ($i = 0; $i -lt $CoreCount; $i++) { [Math]::Max($MinCO, $bestPassRow.co[$i] - $StepVal) })
        $deeperSum = Get-COSum $deeper
        if ($deeperSum -lt $bestPassSum) {
            $res.NextDeeperCO = $deeper
            $deeperSig = Get-RelSignature $deeper
            foreach ($fr in $failRecords) {
                $sameSigHit = ($fr.Sig -eq $deeperSig) -and ($deeperSum -le $fr.Sum)
                $allCoreDom = $true
                for ($i = 0; $i -lt $CoreCount; $i++) {
                    if ($deeper[$i] -gt $fr.CO[$i]) { $allCoreDom = $false; break }
                }
                if ($sameSigHit -or $allCoreDom) {
                    $res.NextAlreadyFailed = $true
                    $res.NextFailStatus = $fr.Status
                    break
                }
            }
        }
    }
    return [pscustomobject]$res
}

function Get-RecommendedSafeParkCO {
    param(
        $Records,
        [int]$TargetFmax,
        [int]$DefaultParkCO = -35,
        [int]$CoreCount = 8
    )
    $rows = @($Records | Where-Object { $_.fmax_mhz -eq $TargetFmax -and $_.status -match '^FAIL_.*_FREEZE$' -and @($_.co).Count -eq $CoreCount })
    if ($rows.Count -eq 0) { return $DefaultParkCO }
    # Find shallowest core value among recorded freeze rows; keep parkCO strictly safer by +5 (capped at -15)
    $maxSeen = -100
    foreach ($r in $rows) {
        foreach ($v in @($r.co)) {
            if ([int]$v -gt $maxSeen) { $maxSeen = [int]$v }
        }
    }
    $suggested = [Math]::Min(-15, $maxSeen + 5)
    if ($suggested -gt $DefaultParkCO) { return $suggested }
    return $DefaultParkCO
}

function Format-StatusCn {
    param([string]$Status)
    switch -Regex ($Status) {
        '^ALIGNED_BASE$'        { return '初始对齐基线' }
        '^FINAL_STABLE$'        { return '终测已通过' }
        '^FAIL_FINAL_FREEZE$'   { return '终测硬冻屏' }
        '^FAIL_AIDA64_FREEZE$'  { return '终测硬冻屏' }
        '^FAIL_(.+)_FREEZE$'    { return ($Matches[1] + ' 硬冻屏') }
        '^PASS_(.+)$'           { return ($Matches[1] + ' 初筛通过') }
        '^FAIL_FINAL$'          { return '终测未通过' }
        '^FAIL_AIDA64$'         { return '终测未通过' }
        '^FAIL_(.+)$'           { return ($Matches[1] + ' 初筛未通过') }
        default                 { return $Status }
    }
}

function Format-ProfileNameCn {
    param([string]$FileName)
    $base = [System.IO.Path]::GetFileNameWithoutExtension($FileName)
    switch -Regex ($base) {
        '^aligned_base$'   { return "初始对齐基线 ($base)" }
        '^best_screened$'  { return "初筛最深安全值 ($base)" }
        '^last_applied$'   { return "上次已应用 ($base)" }
        '^stable_(.+)$'    { return "终测稳定快照 ($base)" }
        default            { return $base }
    }
}

function Format-NoteCn {
    param([string]$Note)
    if ([string]::IsNullOrWhiteSpace($Note)) { return '' }
    if ($Note -match '^Aligned to Core(\d+)=(-?\d+) V_ref=([\d\.,]+V)$') {
        return "以最差核 C$($Matches[1])=$($Matches[2]) 为基准对齐（基准电压 $($Matches[3])）"
    }
    if ($Note -match '^Worst=C(\d+) V_ref=([\d\.,]+V)$') {
        return "最差核 C$($Matches[1])，基准电压 $($Matches[2])"
    }
    if ($Note -match '^Last SMU applied$') { return '最近一次写入 CPU 的参数' }
    if ($Note -match '^Last Fmax applied$') { return '最近一次调整目标频率时的参数' }
    if ($Note -match '^Round\s+(\d+)\b') { return "第 $($Matches[1]) 轮，已通过测试" }
    if ($Note -match '^PASSED AIDA64\s+(\d+)m$') { return "已通过 AIDA64 三项 $($Matches[1]) 分钟终测" }
    if ($Note -match '^Best PASS_(\S+)') { return "$($Matches[1]) 最深已通过测试" }
    return $Note
}

Export-ModuleMember -Function @(
    'Get-CoreSchemaVersion',
    'Get-ValidScreenTests',
    'Resolve-CanonicalScreenTest',
    'Resolve-PiBenchTier',
    'Resolve-SingleCcdTopology',
    'Sanitize-CsvText',
    'Test-StrictIntValue',
    'Test-StructuralCO',
    'Test-TuningCO',
    'ConvertTo-IntArray',
    'Format-CO',
    'Get-RelSignature',
    'Get-COSum',
    'Format-TimeSpanSec',
    'Format-InvariantDouble',
    'Parse-UtcRoundtrip',
    'Test-RebootBetweenSentinel',
    'Get-CompletedIterCount',
    'Find-YcStressErrors',
    'Test-AidaErrorText',
    'Parse-COInputStrict',
    'Find-FreezeHazardFromRecords',
    'Find-SafeFallbackCOFromRecords',
    'Get-RecommendedBaselineFromRecords',
    'Get-RecommendedSafeParkCO',
    'Format-StatusCn',
    'Format-ProfileNameCn',
    'Format-NoteCn'
)

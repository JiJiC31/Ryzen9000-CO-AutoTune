<#
.SYNOPSIS
  Ryzen 9000 (Zen 5) Portable Interactive & CLI CO Auto-Tuner
  Menu:
    [1] 一键自动调优（自动对齐电压 -> BKT 试错 -> AIDA64 三项终测）
    [2] 分核负压对齐电压（最差核 -20 基准，基于 SMU PowerTable VDDCR_VDD_VID 0.1mV 精度）
    [3] 自定义模式（手动调参 / 选测试项 / 加载 profile / 单跑终测 / 查看日志）
#>
param(
    [switch]$NonInteractive,
    [string]$StartCO = '',
    [int]$TargetFreqMHz = 0,
    [ValidateSet('BKT','VT3','BBP','N63','SFTv4')]
    [string]$ScreenTest = 'BKT',
    [int]$ScreenIters = 4,
    [int]$FinalMinutes = 30,
    [int]$Step = 2,
    [int]$MinCO = -50,
    [int]$MaxCO = 0,
    [int]$HeartbeatSec = 240
)

$ErrorActionPreference = 'Continue'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$Host.UI.RawUI.WindowTitle = 'Ryzen 9000 CO 自动调优工具 (一键全自动版)'

# --- Portable Relative Paths ---
$rootDir        = Split-Path -Parent $PSScriptRoot
$profileDir     = Join-Path $rootDir 'profile'
$logDir         = Join-Path $rootDir 'log'
$ycLogDir       = Join-Path $logDir  'yc_runs'
$toolsDir       = Join-Path $rootDir 'tools'

$DllPath        = Join-Path $toolsDir   'SMUDebugTool\ZenStates-Core.dll'
$YcExe          = Join-Path $toolsDir   'y-cruncher\y-cruncher.exe'
$AidaExe        = Join-Path $toolsDir   'AIDA64\aida64.exe'
$LogPath        = Join-Path $logDir     'autotune.log'
$HistCsv        = Join-Path $profileDir 'history_profiles.csv'
$AlignedProfile = Join-Path $profileDir 'aligned_base.json'
$BestScreenFile = Join-Path $profileDir 'best_screened.json'

foreach ($d in @($profileDir, $logDir, $ycLogDir)) {
    New-Item -ItemType Directory -Path $d -Force | Out-Null
}

# --- 1. Crash-Safe WriteThrough Disk Helpers (<10KB total SSD write, zero-loss on freeze) ---
function Write-SyncFile([string]$path, [string]$content, [bool]$append = $false) {
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($content)
    $mode = if ($append) { [System.IO.FileMode]::Append } else { [System.IO.FileMode]::Create }
    $fs = New-Object System.IO.FileStream(
        $path, $mode, [System.IO.FileAccess]::Write, [System.IO.FileShare]::ReadWrite,
        4096, [System.IO.FileOptions]::WriteThrough
    )
    try {
        $fs.Write($bytes, 0, $bytes.Length)
        $fs.Flush($true)
    } finally {
        $fs.Dispose()
    }
}

function Write-SyncLog([string]$msg, [ConsoleColor]$color = [ConsoleColor]::Gray) {
    $line = '[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $msg
    Write-Host $line -ForegroundColor $color
    Write-SyncFile -path $LogPath -content ($line + "`r`n") -append $true
}

function Save-Profile([string]$fileName, [int]$fmaxMHz, [int[]]$co, [string]$note) {
    $obj = [ordered]@{
        timestamp = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
        fmax_mhz  = $fmaxMHz
        co        = $co
        co_text   = (Format-CO $co)
        note      = $note
    }
    $json = $obj | ConvertTo-Json -Depth 3
    Write-SyncFile -path (Join-Path $profileDir $fileName) -content ($json + "`r`n") -append $false
}

function Append-ProfileHistory([int]$fmaxMHz, [int[]]$co, [string]$status, [string]$note) {
    if (-not (Test-Path $HistCsv)) {
        Write-SyncFile -path $HistCsv -content "Timestamp,Status,Fmax_MHz,C0,C1,C2,C3,C4,C5,C6,C7,Note`r`n" -append $false
    }
    $row = '{0},{1},{2},{3},{4}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $status, $fmaxMHz, ($co -join ','), ($note -replace ',',';')
    Write-SyncFile -path $HistCsv -content ($row + "`r`n") -append $true
}

function Get-RelSignature([int[]]$co) {
    $c0 = $co[0]
    $diffs = for ($i = 0; $i -lt 8; $i++) { $co[$i] - $c0 }
    return ($diffs -join ',')
}

function Get-COSum([int[]]$co) {
    $s = 0
    foreach ($v in $co) { $s += $v }
    return $s
}

function Get-RecommendedBaseline([int]$targetFmax, [string]$screenTest, [int]$stepVal = 2) {
    $res = [ordered]@{
        TargetFmax        = $targetFmax
        ScreenTest        = $screenTest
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
    }
    if (-not (Test-Path $HistCsv)) { return [pscustomobject]$res }

    try {
        $rows = @(Import-Csv -Path $HistCsv -ErrorAction Stop | Where-Object { [int]$_.Fmax_MHz -eq $targetFmax })
    } catch {
        return [pscustomobject]$res
    }
    if ($rows.Count -eq 0) { return [pscustomobject]$res }

    $parseRowCO = {
        param($r)
        return [int[]]@([int]$r.C0,[int]$r.C1,[int]$r.C2,[int]$r.C3,[int]$r.C4,[int]$r.C5,[int]$r.C6,[int]$r.C7)
    }

    # Pick latest ALIGNED_BASE for this exact Fmax
    $alignedRows = @($rows | Where-Object { $_.Status -eq 'ALIGNED_BASE' })
    if ($alignedRows.Count -gt 0) {
        $lastAligned = $alignedRows[-1]
        $aCO = & $parseRowCO $lastAligned
        $res.HasAlignedBase = $true
        $res.AlignedCO      = $aCO
        $res.AlignedTime    = $lastAligned.Timestamp
        $res.AlignedSig     = Get-RelSignature $aCO
    }

    # Match PASS/FINAL_STABLE/FAIL rows with the exact same Fmax AND same per-core offset signature (if aligned exists)
    $passStatusSet = @("PASS_${screenTest}", 'FINAL_STABLE')
    $failStatusSet = @("FAIL_${screenTest}", 'FAIL_AIDA64')

    $bestPassRow = $null
    $bestPassCO  = $null
    $bestPassSum = [int]::MaxValue
    $failSums    = @()

    foreach ($r in $rows) {
        $rco = & $parseRowCO $r
        if ($res.AlignedSig -and ((Get-RelSignature $rco) -ne $res.AlignedSig)) {
            continue
        }
        $rsum = Get-COSum $rco
        if ($passStatusSet -contains $r.Status) {
            if ($rsum -le $bestPassSum) {
                $bestPassSum = $rsum
                $bestPassRow = $r
                $bestPassCO  = $rco
            }
        } elseif ($failStatusSet -contains $r.Status) {
            $failSums += $rsum
        }
    }

    if ($null -ne $bestPassRow) {
        $res.HasBestPass    = $true
        $res.BestPassCO     = $bestPassCO
        $res.BestPassStatus = $bestPassRow.Status
        $res.BestPassTime   = $bestPassRow.Timestamp

        $deeper = for ($i = 0; $i -lt 8; $i++) { [Math]::Max($MinCO, $bestPassCO[$i] - $stepVal) }
        $deeperSum = Get-COSum $deeper
        if ($deeperSum -lt $bestPassSum) {
            $res.NextDeeperCO = [int[]]$deeper
            if ($failSums -contains $deeperSum) {
                $res.NextAlreadyFailed = $true
            }
        }
    }

    return [pscustomobject]$res
}

# --- 2. Prevent System Sleep & Lightweight Memory Load Helper (Zero Disk I/O) ---
Add-Type -TypeDefinition @'
using System;
using System.Threading;
using System.Runtime.InteropServices;

public static class PowerKeepAwake {
    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern uint SetThreadExecutionState(uint esFlags);
    public const uint ES_CONTINUOUS = 0x80000000;
    public const uint ES_SYSTEM_REQUIRED = 0x00000001;
}

public static class SteadyMemLoader {
    private static volatile bool _running = false;
    private static Thread[] _threads = null;

    // Allocates ~5% RAM (~1.5 GB total across 8 threads) and performs steady memory read/write
    public static void Start(int threadCount, int mbPerThread) {
        if (_running) return;
        _running = true;
        _threads = new Thread[threadCount];
        for (int t = 0; t < threadCount; t++) {
            int idx = t;
            _threads[t] = new Thread(() => {
                int len = mbPerThread * 256 * 1024; // int32 count
                int[] buf = new int[len];
                for (int i = 0; i < len; i += 1024) buf[i] = i;
                int step = 16; // 64-byte cache line stride
                long acc = 0;
                while (_running) {
                    for (int i = 0; i < len && _running; i += step) {
                        acc += buf[i];
                        buf[i] = (int)(acc ^ idx);
                    }
                }
            });
            _threads[t].IsBackground = true;
            _threads[t].Start();
        }
    }

    public static void Stop() {
        _running = false;
        if (_threads != null) {
            foreach (var th in _threads) {
                try { th.Join(1500); } catch {}
            }
            _threads = null;
        }
        GC.Collect();
    }
}
'@ -ErrorAction SilentlyContinue

Add-Type -AssemblyName UIAutomationClient -ErrorAction SilentlyContinue
Add-Type -AssemblyName UIAutomationTypes -ErrorAction SilentlyContinue

# --- 3. SMU Helpers (Log-First -> Retry 3x -> Forced Readback -> Save Profile) ---
function To-Signed32([uint32]$u) {
    if ($u -ge 2147483648) { return [int]([int64]$u - 4294967296) }
    return [int]$u
}

function Format-CO([int[]]$arr) {
    $parts = for ($i = 0; $i -lt 8; $i++) { 'C{0}:{1}' -f $i, $arr[$i] }
    return ($parts -join ' ')
}

function Read-AllCO($cpu) {
    $arr = @()
    for ($i = 0; $i -lt 8; $i++) {
        $arr += (To-Signed32 ($cpu.GetPsmMarginSingleCore([uint32]$i, [uint32]0, [uint32]0)))
    }
    return $arr
}

function Set-AllCOVerified($cpu, [int[]]$target, [int]$maxRetries = 3, [bool]$silentLog = $false) {
    if (-not $silentLog) { Write-SyncLog ('SMU_WRITE_ATTEMPT -> ' + (Format-CO $target)) ([ConsoleColor]::DarkCyan) }
    for ($attempt = 1; $attempt -le $maxRetries; $attempt++) {
        $writeOk = $true
        for ($i = 0; $i -lt 8; $i++) {
            $ok = $cpu.SetPsmMarginSingleCore([uint32]$i, [uint32]0, [uint32]0, $target[$i])
            if (-not $ok) {
                $writeOk = $false
                Write-SyncLog ("SMU_WRITE_ERR attempt=$attempt Core=$i target=$($target[$i]) returned False") ([ConsoleColor]::Red)
            }
        }
        Start-Sleep -Milliseconds 250
        $rb = Read-AllCO $cpu
        $match = $true
        for ($i = 0; $i -lt 8; $i++) {
            if ($rb[$i] -ne $target[$i]) { $match = $false }
        }
        if ($writeOk -and $match) {
            if (-not $silentLog) {
                Write-SyncLog ('SMU_WRITE_OK (verified) -> ' + (Format-CO $rb)) ([ConsoleColor]::Green)
                Save-Profile -fileName 'last_applied.json' -fmaxMHz ($cpu.GetFMax()) -co $rb -note 'Last SMU applied'
            }
            return $rb
        }
        Write-SyncLog ("SMU_READBACK_MISMATCH attempt=$attempt got=(" + (Format-CO $rb) + ') retrying...') ([ConsoleColor]::Yellow)
        Start-Sleep -Seconds 1
    }
    Write-SyncLog 'SMU_FATAL: Failed to apply and verify CO after 3 attempts. Aborting safely.' ([ConsoleColor]::Red)
    throw 'SMU write verification failed after 3 retries'
}

function Set-FMaxVerified($cpu, [uint32]$targetMHz, [int]$maxRetries = 3) {
    $before = $cpu.GetFMax()
    Write-SyncLog ("SMU_FMAX_ATTEMPT -> before=${before}MHz target=${targetMHz}MHz") ([ConsoleColor]::DarkCyan)
    for ($attempt = 1; $attempt -le $maxRetries; $attempt++) {
        $ok = $cpu.SetFMax($targetMHz)
        Start-Sleep -Milliseconds 300
        $rb = $cpu.GetFMax()
        if ($ok -and $rb -eq $targetMHz) {
            Write-SyncLog ("SMU_FMAX_OK (verified) -> ${rb}MHz") ([ConsoleColor]::Green)
            Save-Profile -fileName 'last_applied.json' -fmaxMHz $rb -co (Read-AllCO $cpu) -note 'Last Fmax applied'
            return $rb
        }
        Write-SyncLog ("SMU_FMAX_MISMATCH attempt=$attempt ok=$ok readback=${rb}MHz retrying...") ([ConsoleColor]::Yellow)
        Start-Sleep -Seconds 1
    }
    Write-SyncLog "SMU_FATAL: Failed to set/verify FMax=${targetMHz}MHz after 3 attempts. Aborting safely." ([ConsoleColor]::Red)
    throw 'SMU SetFMax verification failed'
}

function Measure-SteadyVid($cpu, [int]$samples = 7, [int]$intervalMs = 200) {
    Start-Sleep -Milliseconds 450
    $vals = @()
    for ($k = 0; $k -lt $samples; $k++) {
        [void]$cpu.RefreshPowerTable()
        $v = [double]$cpu.powerTable.VDDCR_VDD_VID
        if ($v -gt 0.5 -and $v -lt 1.7) { $vals += $v }
        Start-Sleep -Milliseconds $intervalMs
    }
    if ($vals.Count -eq 0) { throw 'Unable to read valid VDDCR_VDD_VID from PowerTable' }
    # Trim min & max to eliminate single-sample jitter
    $sorted = $vals | Sort-Object
    if ($sorted.Count -ge 5) { $sorted = $sorted[1..($sorted.Count - 2)] }
    return ($sorted | Measure-Object -Average).Average
}

function Get-WheaCount([datetime]$since) {
    $ev = Get-WinEvent -FilterHashtable @{ LogName='System'; ProviderName='Microsoft-Windows-WHEA-Logger'; StartTime=$since } -ErrorAction SilentlyContinue
    if ($null -eq $ev) { return 0 }
    return @($ev).Count
}

function Format-TimeSpanSec([int]$sec) {
    $m = [int][Math]::Floor($sec / 60)
    $s = [int]($sec % 60)
    return ('{0:D2}:{1:D2}' -f $m, $s)
}

function Get-CompletedIterCount([string]$text, [string]$testName) {
    if ([string]::IsNullOrEmpty($text)) { return 0 }
    $count = 0
    $curIter = -1
    $passPattern = "^\s*Running\s+${testName}:\s+Passed\b"
    foreach ($line in ($text -split "`r?`n")) {
        if ($line -match '^\s*Iteration:\s*(\d+)\b') {
            $curIter = [int]$Matches[1]
        } elseif ($curIter -ge 1 -and $line -match $passPattern) {
            $count++
            $curIter = -1
        }
    }
    return $count
}

# --- Interactive Abort Guard (Intercepts Ctrl+C / Q cleanly; N/n resumes, Y/y aborts to menu) ---
function Set-CtrlCIntercept([bool]$enable) {
    if ($script:IsInteractiveConsole) {
        try { [Console]::TreatControlCAsInput = $enable } catch {}
    }
}

function Clear-PendingKeys {
    if (-not $script:IsInteractiveConsole) { return }
    try {
        while ([Console]::KeyAvailable) { [void][Console]::ReadKey($true) }
    } catch {}
}

function Test-UserAbortRequested([string]$stageLabel) {
    if (-not $script:IsInteractiveConsole) { return $false }
    try {
        while ([Console]::KeyAvailable) {
            $k = [Console]::ReadKey($true)
            $isCtrlC = ($k.Key -eq [ConsoleKey]::C) -and (($k.Modifiers -band [ConsoleModifiers]::Control) -ne 0)
            $isQ     = ($k.Key -eq [ConsoleKey]::Q) -and (($k.Modifiers -band ([ConsoleModifiers]::Control -bor [ConsoleModifiers]::Alt)) -eq 0)
            if ($isCtrlC -or $isQ) {
                Clear-PendingKeys
                Write-Host ''
                Write-Host "  [中断确认] 检测到中止请求，是否停止当前「$stageLabel」并返回主菜单？(Y/N): " -NoNewline -ForegroundColor Yellow
                while ($true) {
                    $ans = [Console]::ReadKey($true)
                    $ch = [char]::ToUpperInvariant($ans.KeyChar)
                    if ($ch -eq 'Y') {
                        Write-Host 'Y' -ForegroundColor Red
                        return $true
                    } elseif ($ch -eq 'N') {
                        Write-Host 'N（继续测试）' -ForegroundColor Green
                        Clear-PendingKeys
                        return $false
                    }
                }
            }
        }
    } catch {}
    return $false
}

# --- 4. Automatic Per-Core VID Voltage Alignment (Worst Core = -20 Baseline) ---
function Invoke-AutoVidAlign($cpu, [int]$baseWorstCO = -20, [int]$parkCO = -35) {
    $curFmax = $cpu.GetFMax()
    $origCO  = Read-AllCO $cpu
    Write-SyncLog ("ALIGN_START Fmax=${curFmax}MHz BaseWorstCO=$baseWorstCO SafeParkCO=$parkCO") ([ConsoleColor]::Cyan)
    Write-Host '  正在启动内置 5% 恒定内存访存负载（纯内存读写，零盘伤）...' -ForegroundColor DarkGray

    [void][PowerKeepAwake]::SetThreadExecutionState([PowerKeepAwake]::ES_CONTINUOUS -bor [PowerKeepAwake]::ES_SYSTEM_REQUIRED)
    [SteadyMemLoader]::Start(8, 180)
    Start-Sleep -Seconds 4

    try {
        # Step 1: Probe each core at CO=0 while parking the other 7 cores at $parkCO (-35)
        Write-Host '  [1/3] 探测 8 核原始体质（寻找 VID 最高的最差核）...' -ForegroundColor Cyan
        $rawVids = @(0.0) * 8
        for ($c = 0; $c -lt 8; $c++) {
            $probe = for ($i = 0; $i -lt 8; $i++) { if ($i -eq $c) { 0 } else { $parkCO } }
            [void](Set-AllCOVerified $cpu $probe 3 $true)
            $v = Measure-SteadyVid $cpu 9 200
            $rawVids[$c] = $v
            Write-Host ('        Core {0} (CO=0): VID = {1:N4} V' -f $c, $v)
        }

        $worstCore = 0
        for ($c = 1; $c -lt 8; $c++) {
            if ($rawVids[$c] -gt $rawVids[$worstCore]) { $worstCore = $c }
        }
        Write-SyncLog ('ALIGN_WORST_CORE -> Core {0} (Raw VID={1:N4}V)' -f $worstCore, $rawVids[$worstCore]) ([ConsoleColor]::Yellow)

        # Step 2: Set worst core to -20 (other 7 parked at -35) and measure V_ref
        Write-Host ("  [2/3] 锁定最差核 Core $worstCore = $baseWorstCO，读取基准电压 V_ref...") -ForegroundColor Cyan
        $refProbe = for ($i = 0; $i -lt 8; $i++) { if ($i -eq $worstCore) { $baseWorstCO } else { $parkCO } }
        [void](Set-AllCOVerified $cpu $refProbe 3 $true)
        $vRef = Measure-SteadyVid $cpu 9 200
        Write-SyncLog ('ALIGN_VREF -> Core {0} @ {1} : V_ref = {2:N4} V' -f $worstCore, $baseWorstCO, $vRef) ([ConsoleColor]::Green)

        # Step 3: Binary search each remaining core's CO so its VID matches V_ref within <=0.002V
        Write-Host ('  [3/3] 逐核二分对齐至 V_ref = {0:N4} V（误差 <= 2 mV）...' -f $vRef) -ForegroundColor Cyan
        $alignedCO  = @(0) * 8
        $alignedVid = @(0.0) * 8
        $alignedCO[$worstCore]  = $baseWorstCO
        $alignedVid[$worstCore] = $vRef

        for ($c = 0; $c -lt 8; $c++) {
            if ($c -eq $worstCore) { continue }
            $lo = -42
            $hi = 0
            $bestCO  = $baseWorstCO
            $bestVid = 0.0
            $bestDiff = 99.0

            while ($lo -le $hi) {
                $mid = [int][Math]::Floor(($lo + $hi) / 2)
                # Keep other 7 cores parked low so target core c drives VDDCR_VDD_VID cleanly
                $safePark = [Math]::Min($parkCO, $mid - 6)
                if ($safePark -lt -42) { $safePark = -42 }
                $probe = for ($i = 0; $i -lt 8; $i++) { if ($i -eq $c) { $mid } else { $safePark } }
                [void](Set-AllCOVerified $cpu $probe 3 $true)
                $v = Measure-SteadyVid $cpu 6 180
                $diff = [Math]::Abs($v - $vRef)

                if ($diff -lt $bestDiff) {
                    $bestDiff = $diff
                    $bestCO   = $mid
                    $bestVid  = $v
                }
                if ($diff -le 0.0015) { break }

                if ($v -gt $vRef) {
                    # Core voltage still too high -> need more negative CO
                    $hi = $mid - 1
                } else {
                    # Core voltage too low -> need less negative CO
                    $lo = $mid + 1
                }
            }

            $alignedCO[$c]  = $bestCO
            $alignedVid[$c] = $bestVid
            $deltaMv = ($bestVid - $vRef) * 1000.0
            Write-Host ('        Core {0} -> CO={1,3} | VID={2:N4} V (误差 {3:+0.0;-0.0;0.0} mV)' -f $c, $bestCO, $bestVid, $deltaMv) -ForegroundColor Green
        }

        [SteadyMemLoader]::Stop()
        Start-Sleep -Milliseconds 500

        # Apply final aligned 8-core CO and persist profile
        $finalCO = Set-AllCOVerified $cpu $alignedCO 3 $false
        Save-Profile -fileName 'aligned_base.json' -fmaxMHz $curFmax -co $finalCO -note ("Aligned to Core${worstCore}=${baseWorstCO} V_ref={0:N4}V" -f $vRef)
        Append-ProfileHistory -fmaxMHz $curFmax -co $finalCO -status 'ALIGNED_BASE' -note ("Worst=C${worstCore} V_ref={0:N4}V" -f $vRef)
        Write-SyncLog ('ALIGN_DONE -> ' + (Format-CO $finalCO) + ' (已存至 profile\aligned_base.json)') ([ConsoleColor]::Green)
        return $finalCO
    } catch {
        [SteadyMemLoader]::Stop()
        Write-SyncLog ('ALIGN_ERROR: ' + $_.Exception.Message + ' -> 正在还原对齐前 CO') ([ConsoleColor]::Red)
        try { [void](Set-AllCOVerified $cpu $origCO 3 $false) } catch {}
        throw
    } finally {
        [SteadyMemLoader]::Stop()
        [void][PowerKeepAwake]::SetThreadExecutionState([PowerKeepAwake]::ES_CONTINUOUS)
    }
}

# --- 5. Phase 1 Runner: y-cruncher Screening (Stop on Target Completed Iterations, Excl. Iter 0) ---
function Run-YcScreen([int]$round, [int[]]$co, [string]$testName, [int]$targetIters, [int]$heartbeatSec) {
    $stamp       = Get-Date -Format 'yyyyMMdd_HHmmss'
    $outFile     = Join-Path $ycLogDir "${stamp}_${testName}_r${round}.txt"
    $errFile     = Join-Path $ycLogDir "${stamp}_${testName}_r${round}.err.txt"
    $iterSec     = 120
    $ycTotalSec  = ($targetIters * $iterSec) + 60
    $hardMaxSec  = ($targetIters * $iterSec) + 240

    Write-SyncLog ("PHASE1_START Round=$round Test=$testName TargetIters=$targetIters (excl. Iter0, ${iterSec}s/iter) Heartbeat=${heartbeatSec}s | " + (Format-CO $co)) ([ConsoleColor]::Cyan)
    $start = Get-Date
    $argsStr = "pause:-2 skip-warnings stress -D:$iterSec -TL:$ycTotalSec $testName"
    $proc = Start-Process -FilePath $YcExe -ArgumentList $argsStr -WorkingDirectory (Split-Path $YcExe) `
        -RedirectStandardOutput $outFile -RedirectStandardError $errFile -PassThru -WindowStyle Hidden

    $lastSize = -1
    $lastChange = Get-Date
    $killReason = $null
    $reachedTarget = $false
    $userAborted = $false
    $tick = 0

    Set-CtrlCIntercept $true
    Clear-PendingKeys
    try {
        while (-not $proc.HasExited) {
            Start-Sleep -Seconds 2
            $tick++
            $promptBefore = Get-Date
            if (Test-UserAbortRequested "试错 $testName") {
                $userAborted = $true
                $killReason = 'USER_ABORTED'
                & taskkill.exe /F /T /PID $proc.Id 2>&1 | Out-Null
                break
            }
            $promptElapsed = ((Get-Date) - $promptBefore).TotalSeconds
            if ($promptElapsed -gt 1) {
                $lastChange = $lastChange.AddSeconds($promptElapsed)
            }
            $now = Get-Date
            $elapsed = [int]($now - $start).TotalSeconds
            $liveTxt = ''
            if (Test-Path $outFile) {
                $sz = (Get-Item $outFile).Length
                if ($sz -ne $lastSize) {
                    $lastSize = $sz
                    $lastChange = $now
                }
                $liveTxt = Get-Content $outFile -Raw -ErrorAction SilentlyContinue
            }
            $stale = [int]($now - $lastChange).TotalSeconds
            $iterDone = Get-CompletedIterCount $liveTxt $testName

            # Immediate fail check on y-cruncher math/exception error
            if ($liveTxt -match 'Exception|Error\(s\)|Failed|Coefficient|mismatch') {
                $killReason = 'YC_ERROR_DETECTED'
                & taskkill.exe /F /T /PID $proc.Id 2>&1 | Out-Null
                break
            }

            if ($tick % 5 -eq 0 -or $iterDone -ge $targetIters) {
                $wheaLive = Get-WheaCount $start
                Write-Host ("`r  [试错 $testName] 耗时 $(Format-TimeSpanSec $elapsed) | 完整迭代: $iterDone/$targetIters | 心跳间隔: ${stale}s/${heartbeatSec}s | WHEA: $wheaLive | 按 Ctrl+C/Q 可中止   ") -NoNewline -ForegroundColor DarkGray
                if ($wheaLive -gt 0) {
                    $killReason = "WHEA_LIVE (count=$wheaLive at t=${elapsed}s)"
                    & taskkill.exe /F /T /PID $proc.Id 2>&1 | Out-Null
                    break
                }
                if ($iterDone -ge $targetIters) {
                    $reachedTarget = $true
                    & taskkill.exe /F /T /PID $proc.Id 2>&1 | Out-Null
                    break
                }
            }

            if ($stale -ge $heartbeatSec) {
                $killReason = "HEARTBEAT_HANG (no output for ${stale}s at t=${elapsed}s)"
                & taskkill.exe /F /T /PID $proc.Id 2>&1 | Out-Null
                break
            }
            if ($elapsed -ge $hardMaxSec) {
                $killReason = "HARD_TIMEOUT (${elapsed}s)"
                & taskkill.exe /F /T /PID $proc.Id 2>&1 | Out-Null
                break
            }
        }
    } finally {
        Set-CtrlCIntercept $false
        if ($proc -and -not $proc.HasExited) {
            & taskkill.exe /F /T /PID $proc.Id 2>&1 | Out-Null
        }
    }
    Write-Host ''

    Start-Sleep -Milliseconds 500
    $elapsed = [int]((Get-Date) - $start).TotalSeconds
    if ($userAborted) {
        Write-SyncLog ("PHASE1_ABORTED Round=$round Test=$testName Elapsed=${elapsed}s (用户主动中止，未改动 CO) | " + (Format-CO $co)) ([ConsoleColor]::Yellow)
        return 'ABORTED'
    }
    $whea = Get-WheaCount $start
    $txt = if (Test-Path $outFile) { Get-Content $outFile -Raw -ErrorAction SilentlyContinue } else { '' }
    $errLines = @($txt -split "`r?`n" | Where-Object { $_ -match 'Exception|Error\(s\)|Failed|Coefficient|mismatch' } | Select-Object -First 4)
    $completedIters = Get-CompletedIterCount $txt $testName
    $speeds = @($txt -split "`r?`n" | Where-Object { $_ -match 'Test Speed:' } | ForEach-Object { $_.Trim() })
    $speedNote = if ($speeds.Count -gt 0) { $speeds[-1] } else { 'N/A' }

    $passed = ($reachedTarget -or $completedIters -ge $targetIters) -and (-not $killReason) -and ($errLines.Count -eq 0) -and ($whea -eq 0)
    if ($passed) {
        Write-SyncLog ("PHASE1_PASS Round=$round Elapsed=${elapsed}s Iters=$completedIters/$targetIters WHEA=0 | Speed=[$speedNote] (info only) | " + (Format-CO $co)) ([ConsoleColor]::Green)
        return 'PASS'
    } else {
        $detail = if ($killReason -and $killReason -ne 'YC_ERROR_DETECTED') { $killReason } elseif ($errLines.Count -gt 0) { $errLines -join ' | ' } elseif ($whea -gt 0) { "WHEA=$whea" } else { "ExitedEarly(${elapsed}s,Iters=$completedIters/$targetIters)" }
        Write-SyncLog ("PHASE1_FAIL Round=$round Elapsed=${elapsed}s Iters=$completedIters/$targetIters WHEA=$whea | Reason=$detail | Speed=[$speedNote] | " + (Format-CO $co)) ([ConsoleColor]::Red)
        return 'FAIL'
    }
}

# --- 6. Phase 2 Runner: AIDA64 Business CPU+FPU+Cache with 3x Error Detection ---
function Check-AidaUiFailure([int]$pidVal) {
    try {
        $cond = New-Object System.Windows.Automation.PropertyCondition(
            [System.Windows.Automation.AutomationElement]::ProcessIdProperty, $pidVal
        )
        $wins = [System.Windows.Automation.AutomationElement]::RootElement.FindAll(
            [System.Windows.Automation.TreeScope]::Children, $cond
        )
        foreach ($w in $wins) {
            $texts = $w.FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition)
            foreach ($el in $texts) {
                $n = $el.Current.Name
                if ($n -and ($n -match 'Hardware failure|failure detected|Warning:\s+Hardware')) {
                    return $n
                }
            }
        }
    } catch {}
    return $null
}

function Run-AidaFinal([int]$round, [int[]]$co, [int]$durationMin) {
    $durationSec = $durationMin * 60
    Stop-Process -Name 'aida64' -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 1

    Write-SyncLog ("PHASE2_FINAL_START Round=$round Test=AIDA64(CPU+FPU+Cache) Duration=${durationMin}m | " + (Format-CO $co)) ([ConsoleColor]::Magenta)
    $start = Get-Date
    $proc = Start-Process -FilePath $AidaExe -ArgumentList "/SST CPU,FPU,Cache /SSTDUR $durationMin /SSTDELAY 2" `
        -WorkingDirectory (Split-Path $AidaExe) -PassThru

    Start-Sleep -Seconds 15
    $lowLoadStreak = 0
    $failReason = $null
    $userAborted = $false
    $tick = 0

    Set-CtrlCIntercept $true
    Clear-PendingKeys
    try {
        while ($true) {
            $elapsed = [int]((Get-Date) - $start).TotalSeconds
            if ($elapsed -ge $durationSec) { break }

            if (Test-UserAbortRequested 'AIDA64 三项终测') {
                $userAborted = $true
                break
            }

            if ($proc.HasExited) {
                $failReason = "AIDA64_EXITED_EARLY (at t=${elapsed}s, Exit=$($proc.ExitCode))"
                break
            }

            $whea = Get-WheaCount $start
            if ($whea -gt 0) {
                $failReason = "WHEA_DETECTED (count=$whea at t=${elapsed}s)"
                break
            }

            $cpuLoad = 100.0
            try {
                $cpuLoad = (Get-Counter '\Processor(_Total)\% Processor Time' -ErrorAction Stop).CounterSamples[0].CookedValue
            } catch {}

            $tick++
            if ($tick % 5 -eq 0) {
                Write-Host ("`r  [终测 AIDA64三项] 进度 $(Format-TimeSpanSec $elapsed)/$(Format-TimeSpanSec $durationSec) | CPU占用: {0:N1}% | WHEA: $whea | 按 Ctrl+C/Q 可中止   " -f $cpuLoad) -NoNewline -ForegroundColor DarkGray
            }

            if ($cpuLoad -lt 30.0 -and $elapsed -lt ($durationSec - 20)) {
                $lowLoadStreak++
                if ($lowLoadStreak -ge 7) {
                    $failReason = ("AIDA64_STRESS_STOPPED (CPU load dropped to {0:N1}% for 15s at t={1}s - Hardware Failure)" -f $cpuLoad, $elapsed)
                    break
                }
            } else {
                $lowLoadStreak = 0
            }

            if ($tick % 7 -eq 0) {
                $uiErr = Check-AidaUiFailure $proc.Id
                if ($uiErr) {
                    $failReason = "AIDA64_UI_FAILURE ($uiErr at t=${elapsed}s)"
                    break
                }
            }

            Start-Sleep -Seconds 2
        }
    } finally {
        Set-CtrlCIntercept $false
    }
    Write-Host ''

    $finalElapsed = [int]((Get-Date) - $start).TotalSeconds
    if ($userAborted) {
        Stop-Process -Name 'aida64' -Force -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 1
        Write-SyncLog ("PHASE2_FINAL_ABORTED Round=$round Elapsed=${finalElapsed}s (用户主动中止，未改动 CO) | " + (Format-CO $co)) ([ConsoleColor]::Yellow)
        return 'ABORTED'
    }
    $finalWhea = Get-WheaCount $start
    if (-not $failReason -and $finalWhea -gt 0) { $failReason = "WHEA_DETECTED (count=$finalWhea)" }
    if (-not $failReason) {
        $uiErr = Check-AidaUiFailure $proc.Id
        if ($uiErr) { $failReason = "AIDA64_UI_FAILURE ($uiErr)" }
    }

    Stop-Process -Name 'aida64' -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 1

    if (-not $failReason) {
        Write-SyncLog ("PHASE2_FINAL_PASS Round=$round Elapsed=${finalElapsed}s WHEA=0 | " + (Format-CO $co)) ([ConsoleColor]::Green)
        return 'PASS'
    } else {
        Write-SyncLog ("PHASE2_FINAL_FAIL Round=$round Elapsed=${finalElapsed}s WHEA=$finalWhea | Reason=$failReason | " + (Format-CO $co)) ([ConsoleColor]::Red)
        return 'FAIL'
    }
}

function Parse-COInput([string]$inputStr, [int[]]$currentCO) {
    $s = $inputStr.Trim()
    if ($s -eq '') { return $currentCO }
    if ($s -match '^[+-]\d+$') {
        $delta = [int]$s
        $res = for ($i = 0; $i -lt 8; $i++) { [Math]::Max($MinCO, [Math]::Min($MaxCO, $currentCO[$i] + $delta)) }
        return $res
    }
    $parts = @($s -split '[,\s]+' | Where-Object { $_ -ne '' } | ForEach-Object { [int]$_ })
    if ($parts.Count -eq 8) { return $parts }
    throw '输入格式无效：请输入 8 个逗号分隔整数（如 -27,-20,...）或整体偏移（如 +5 / -2），或直接回车沿用当前值。'
}

# --- 7. Two-Phase Stress Pipeline (Screen -> Final) ---
function Invoke-AutoTunePipeline($cpu, [int[]]$initCO, [int]$targetMHz, [string]$sTest, [int]$sIters, [int]$fMin, [int]$stepVal) {
    [void][PowerKeepAwake]::SetThreadExecutionState([PowerKeepAwake]::ES_CONTINUOUS -bor [PowerKeepAwake]::ES_SYSTEM_REQUIRED)
    try {
        $curFmax = $cpu.GetFMax()
        Write-SyncLog '=============================================================='
        Write-SyncLog ("START Stress Pipeline | Fmax=${curFmax}MHz | TargetFreq=${targetMHz}MHz | Screen=${sTest}(${sIters}iters,Heartbeat=${HeartbeatSec}s) | Final=AIDA64_CPU+FPU+Cache(${fMin}m) | Step=$stepVal") ([ConsoleColor]::White)

        if ($targetMHz -gt 0 -and $targetMHz -ne $curFmax) {
            $curFmax = Set-FMaxVerified $cpu ([uint32]$targetMHz)
        }

        $curCO = Set-AllCOVerified $cpu $initCO

        $round = 0
        while ($true) {
            $round++
            $res = Run-YcScreen -round $round -co $curCO -testName $sTest -targetIters $sIters -heartbeatSec $HeartbeatSec
            if ($res -eq 'ABORTED') {
                Write-SyncLog 'PIPELINE_ABORTED_BY_USER (保持当前 CO，返回主菜单)' ([ConsoleColor]::Yellow)
                return
            }
            if ($res -ne 'PASS') {
                Append-ProfileHistory -fmaxMHz $curFmax -co $curCO -status "FAIL_${sTest}" -note "Round $round"
                $nextCO = for ($i = 0; $i -lt 8; $i++) { [Math]::Min($MaxCO, $curCO[$i] + $stepVal) }
                Write-SyncLog ("Screen failed -> Backing off +$stepVal and entering Phase 2 (AIDA64 ${fMin}m Final Test)") ([ConsoleColor]::Yellow)
                $curCO = Set-AllCOVerified $cpu $nextCO
                break
            }

            Append-ProfileHistory -fmaxMHz $curFmax -co $curCO -status "PASS_${sTest}" -note "Round $round (${sIters} iters)"
            $blNow = Get-RecommendedBaseline $curFmax $sTest $stepVal
            if ($blNow.HasBestPass -and (Get-COSum $curCO) -le (Get-COSum $blNow.BestPassCO)) {
                Save-Profile -fileName 'best_screened.json' -fmaxMHz $curFmax -co $curCO -note "Best PASS_${sTest} (${sIters} iters, sig=$($blNow.AlignedSig))"
            }
            $wouldBreach = $false
            $nextCO = @()
            for ($i = 0; $i -lt 8; $i++) {
                $v = $curCO[$i] - $stepVal
                if ($v -lt $MinCO) { $wouldBreach = $true }
                $nextCO += $v
            }
            if ($wouldBreach) {
                Write-SyncLog ("Reached MinCO floor ($MinCO) -> Entering Phase 2 (AIDA64 ${fMin}m Final Test) on current CO") ([ConsoleColor]::Yellow)
                break
            }
            $curCO = Set-AllCOVerified $cpu $nextCO
        }

        $finalRound = 0
        while ($true) {
            $finalRound++
            $res = Run-AidaFinal -round $finalRound -co $curCO -durationMin $fMin
            if ($res -eq 'ABORTED') {
                Write-SyncLog 'PIPELINE_ABORTED_BY_USER (保持当前 CO，返回主菜单)' ([ConsoleColor]::Yellow)
                return
            }
            if ($res -eq 'PASS') {
                $stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
                Save-Profile -fileName "stable_${stamp}.json" -fmaxMHz $curFmax -co $curCO -note "PASSED AIDA64 ${fMin}m"
                Append-ProfileHistory -fmaxMHz $curFmax -co $curCO -status 'FINAL_STABLE' -note "PASSED AIDA64 ${fMin}m"
                Write-SyncLog '================ CONVERGED! ALL TESTS PASSED ================' ([ConsoleColor]::Green)
                Write-SyncLog ("FINAL Fmax: ${curFmax}MHz | FINAL STABLE CO (请抄进 BIOS): " + (Format-CO $curCO)) ([ConsoleColor]::Green)
                Write-SyncLog ("已归档至 profile\stable_${stamp}.json 与 profile\history_profiles.csv") ([ConsoleColor]::Green)
                Write-SyncLog '=============================================================' ([ConsoleColor]::Green)
                break
            }

            Append-ProfileHistory -fmaxMHz $curFmax -co $curCO -status 'FAIL_AIDA64' -note "FinalRound $finalRound"
            if (($curCO | Where-Object { $_ -lt $MaxCO }).Count -eq 0) {
                Write-SyncLog 'STOP: Even CO=0 failed AIDA64 Final Test! Check RAM/VSOC/BIOS.' ([ConsoleColor]::Red)
                break
            }

            $nextCO = for ($i = 0; $i -lt 8; $i++) { [Math]::Min($MaxCO, $curCO[$i] + $stepVal) }
            Write-SyncLog ("Final test failed -> Backing off +$stepVal and re-running ${fMin}m AIDA64 Final Test") ([ConsoleColor]::Yellow)
            $curCO = Set-AllCOVerified $cpu $nextCO
        }
    } finally {
        Stop-Process -Name 'aida64' -Force -ErrorAction SilentlyContinue
        [void][PowerKeepAwake]::SetThreadExecutionState([PowerKeepAwake]::ES_CONTINUOUS)
    }
}

# --- Main Entry ---
if (-not (Test-Path $DllPath)) { Write-Host "找不到 tools\SMUDebugTool\ZenStates-Core.dll" -ForegroundColor Red; Read-Host '按回车退出'; exit 1 }
if (-not (Test-Path $YcExe))   { Write-Host "找不到 tools\y-cruncher\y-cruncher.exe" -ForegroundColor Red; Read-Host '按回车退出'; exit 1 }
if (-not (Test-Path $AidaExe)) { Write-Host "找不到 tools\AIDA64\aida64.exe" -ForegroundColor Red; Read-Host '按回车退出'; exit 1 }

Unblock-File -Path $DllPath -ErrorAction SilentlyContinue
[System.Reflection.Assembly]::LoadFrom($DllPath) | Out-Null
$cpu = [ZenStates.Core.Cpu]::new($null)
$script:IsInteractiveConsole = (-not $NonInteractive) -and [string]::IsNullOrWhiteSpace($StartCO) -and ($TargetFreqMHz -le 0)

try {
    if ($NonInteractive -or (-not [string]::IsNullOrWhiteSpace($StartCO)) -or ($TargetFreqMHz -gt 0)) {
        $base = Read-AllCO $cpu
        $init = Parse-COInput $StartCO $base
        Invoke-AutoTunePipeline $cpu $init $TargetFreqMHz $ScreenTest $ScreenIters $FinalMinutes $Step
        exit 0
    }

    # --- Clean 3-Option Main Menu ---
    while ($true) {
        Clear-Host
        $curFmax = $cpu.GetFMax()
        $curCO   = Read-AllCO $cpu
        $blInfo  = Get-RecommendedBaseline $curFmax 'BKT' 2
        Write-Host '================================================================' -ForegroundColor Cyan
        Write-Host '   Ryzen 9000 (Zen 5) CO 自动调优工具' -ForegroundColor Cyan
        Write-Host '================================================================' -ForegroundColor Cyan
        Write-Host ("  CPU 型号  : $($cpu.info.cpuName) ($($cpu.info.codeName))")
        Write-Host ("  当前 Fmax : ${curFmax} MHz") -ForegroundColor Yellow
        Write-Host ('  当前 CO   : ' + (Format-CO $curCO)) -ForegroundColor Green
        if ($blInfo.HasBestPass) {
            Write-Host ('  推荐基线  : ' + (Format-CO $blInfo.BestPassCO) + "  [$($blInfo.BestPassStatus) @ $($blInfo.BestPassTime)]") -ForegroundColor Yellow
        } elseif ($blInfo.HasAlignedBase) {
            Write-Host ('  对齐基线  : ' + (Format-CO $blInfo.AlignedCO) + "  [Fmax=${curFmax}MHz 尚无 BKT 通过记录]") -ForegroundColor DarkGray
        } else {
            Write-Host ("  推荐基线  : 当前 Fmax=${curFmax}MHz 无匹配基线（选择[1]时将自动执行对齐）") -ForegroundColor DarkGray
        }
        Write-Host '----------------------------------------------------------------'
        Write-Host '  [1] 一键自动调优     （自动对齐电压 -> BKT 4轮迭代探底 -> AIDA64 三项 30m 终测）' -ForegroundColor White
        Write-Host '  [2] 分核负压对齐电压 （最差核 -20 基准，自动对齐 8 核 VID 并保存基线）'
        Write-Host '  [3] 自定义模式       （手动改参 / 选测试项 / 加载 profile / 单跑终测 / 看日志）'
        Write-Host '  [0] 退出'
        Write-Host '----------------------------------------------------------------'
        $choice = (Read-Host '请选择 [0-3]').Trim()

        switch ($choice) {
            '1' {
                try {
                    Write-Host ''
                    $inFreq = Read-Host "目标最高频率 Fmax MHz [直接回车保持当前 ${curFmax}]"
                    $tFreq = if ([string]::IsNullOrWhiteSpace($inFreq)) { 0 } else { [int]$inFreq }
                    if ($tFreq -gt 0 -and $tFreq -ne $curFmax) {
                        $curFmax = Set-FMaxVerified $cpu ([uint32]$tFreq)
                    }

                    [int[]]$autoStartCO = $null
                    $bl = Get-RecommendedBaseline $curFmax 'BKT' 2
                    if ($bl.HasBestPass) {
                        Write-Host ("  检测到同频 (Fmax=${curFmax}MHz) 同对齐比例下 BKT 已通过的最深安全值:") -ForegroundColor Yellow
                        Write-Host ('    [安全基线] ' + (Format-CO $bl.BestPassCO) + "  ($($bl.BestPassStatus) @ $($bl.BestPassTime))") -ForegroundColor Green
                        if ($bl.HasAlignedBase) {
                            Write-Host ('    [初始对齐] ' + (Format-CO $bl.AlignedCO) + "  (ALIGNED_BASE @ $($bl.AlignedTime))") -ForegroundColor DarkGray
                        }
                        if ($null -ne $bl.NextDeeperCO) {
                            if ($bl.NextAlreadyFailed) {
                                Write-Host ('    [提示] 再深一档 ' + (Format-CO $bl.NextDeeperCO) + ' 历史记录已失败，建议回车从安全基线起步。') -ForegroundColor DarkYellow
                                $opt = (Read-Host '  回车=沿用安全基线 | B=回初始对齐值 | R=重新电压对齐').Trim().ToUpper()
                            } else {
                                Write-Host ('    [再深一档] ' + (Format-CO $bl.NextDeeperCO)) -ForegroundColor DarkCyan
                                $opt = (Read-Host '  回车=沿用安全基线 | N=直接从再深一档(-2)开跑 | B=回初始对齐值 | R=重新电压对齐').Trim().ToUpper()
                            }
                        } else {
                            $opt = (Read-Host '  回车=沿用安全基线 | B=回初始对齐值 | R=重新电压对齐').Trim().ToUpper()
                        }

                        if ($opt -eq 'R') {
                            [int[]]$autoStartCO = Invoke-AutoVidAlign $cpu -20 -35
                        } elseif ($opt -eq 'B' -and $bl.HasAlignedBase) {
                            [int[]]$autoStartCO = [int[]]$bl.AlignedCO
                        } elseif ($opt -eq 'N' -and $null -ne $bl.NextDeeperCO -and -not $bl.NextAlreadyFailed) {
                            [int[]]$autoStartCO = [int[]]$bl.NextDeeperCO
                        } else {
                            [int[]]$autoStartCO = [int[]]$bl.BestPassCO
                        }
                    } elseif ($bl.HasAlignedBase) {
                        Write-Host ("  检测到同频 (Fmax=${curFmax}MHz) 初始对齐基线: " + (Format-CO $bl.AlignedCO)) -ForegroundColor Yellow
                        $realign = (Read-Host '  直接回车沿用该基线开跑，输入 R 重新执行分核电压对齐').Trim().ToUpper()
                        if ($realign -eq 'R') {
                            [int[]]$autoStartCO = Invoke-AutoVidAlign $cpu -20 -35
                        } else {
                            [int[]]$autoStartCO = [int[]]$bl.AlignedCO
                        }
                    } else {
                        Write-Host "  当前 Fmax=${curFmax}MHz 无匹配基线，将先自动执行「分核负压对齐电压（最差核 -20 基准）」..." -ForegroundColor Cyan
                        [int[]]$autoStartCO = Invoke-AutoVidAlign $cpu -20 -35
                    }

                    Invoke-AutoTunePipeline $cpu $autoStartCO 0 'BKT' 4 30 2
                } catch {
                    Write-SyncLog ('MENU1_ERROR: ' + $_.Exception.Message) ([ConsoleColor]::Red)
                }
                Read-Host "`n全自动调优流程结束，按回车返回主菜单"
            }
            '2' {
                Write-Host ''
                $inFreq = Read-Host "对齐前是否设置目标 Fmax MHz [直接回车保持当前 ${curFmax}]"
                if (-not [string]::IsNullOrWhiteSpace($inFreq)) {
                    [void](Set-FMaxVerified $cpu ([uint32]$inFreq))
                }
                [void](Invoke-AutoVidAlign $cpu -20 -35)
                Read-Host "`n分核电压对齐完成，按回车返回主菜单"
            }
            '3' {
                while ($true) {
                    Clear-Host
                    $curFmax = $cpu.GetFMax()
                    $curCO   = Read-AllCO $cpu
                    Write-Host '================ 自定义模式（高级）================' -ForegroundColor Yellow
                    Write-Host ("  当前 Fmax : ${curFmax} MHz | 当前 CO : " + (Format-CO $curCO)) -ForegroundColor DarkGray
                    Write-Host '---------------------------------------------------'
                    Write-Host '  [1] 自定义自动寻优（自选 CO / 测试项 / 时长 / 步进）'
                    Write-Host '  [2] 手动修改目标频率 (Fmax) 或 8 核 CO'
                    Write-Host '  [3] 从 profile\ 加载已保存方案并一键应用'
                    Write-Host '  [4] 仅运行一轮 AIDA64 三项终测（CPU+FPU+Cache）'
                    Write-Host '  [5] 查看最近 25 行日志 (log\autotune.log)'
                    Write-Host '  [0] 返回主菜单'
                    Write-Host '---------------------------------------------------'
                    $sub = (Read-Host '请选择 [0-5]').Trim()

                    switch ($sub) {
                        '1' {
                            $inFreq = Read-Host "1) 目标 Fmax MHz [回车保持 ${curFmax}]"
                            $tFreq  = if ([string]::IsNullOrWhiteSpace($inFreq)) { 0 } else { [int]$inFreq }
                            $inCO   = Read-Host '2) 起始 CO（回车沿用当前 / +5或-2偏移 / 8个逗号值）'
                            try { $initCO = Parse-COInput $inCO $curCO } catch { Write-Host $_.Exception.Message -ForegroundColor Red; Read-Host '按回车继续'; continue }
                            $inTest = Read-Host '3) 试错项目 BKT / VT3 / BBP [默认 BKT]'
                            $sTest  = if ([string]::IsNullOrWhiteSpace($inTest)) { 'BKT' } else { $inTest.Trim().ToUpper() }
                            $inSIters = Read-Host '4) 试错目标完整迭代数（不含第0轮自检）[默认 4]'
                            $sIters   = if ([string]::IsNullOrWhiteSpace($inSIters)) { 4 } else { [int]$inSIters }
                            $inFMin   = Read-Host '5) AIDA64 三项终测时长（分钟）[默认 30]'
                            $fMin     = if ([string]::IsNullOrWhiteSpace($inFMin)) { 30 } else { [int]$inFMin }
                            $inStep   = Read-Host '6) 步进值 [默认 2]'
                            $st       = if ([string]::IsNullOrWhiteSpace($inStep)) { 2 } else { [int]$inStep }
                            $go = (Read-Host '确认开跑？输入 Y 开始').Trim().ToUpper()
                            if ($go -eq 'Y') {
                                Invoke-AutoTunePipeline $cpu $initCO $tFreq $sTest $sIters $fMin $st
                                Read-Host "`n流程结束，按回车继续"
                            }
                        }
                        '2' {
                            $inFreq = Read-Host "新目标 Fmax MHz（回车不改，当前 ${curFmax}）"
                            if (-not [string]::IsNullOrWhiteSpace($inFreq)) { [void](Set-FMaxVerified $cpu ([uint32]$inFreq)) }
                            $inCO = Read-Host '新 CO（回车不改 / +5或-2偏移 / 8个逗号值）'
                            if (-not [string]::IsNullOrWhiteSpace($inCO)) {
                                try { [void](Set-AllCOVerified $cpu (Parse-COInput $inCO $curCO)) }
                                catch { Write-Host $_.Exception.Message -ForegroundColor Red }
                            }
                            Read-Host '按回车继续'
                        }
                        '3' {
                            $pFiles = @(Get-ChildItem -Path $profileDir -Filter '*.json' | Sort-Object LastWriteTime -Descending)
                            if ($pFiles.Count -eq 0) { Write-Host 'profile\ 暂无已保存方案。' -ForegroundColor Yellow }
                            else {
                                for ($idx = 0; $idx -lt $pFiles.Count; $idx++) {
                                    $data = Get-Content $pFiles[$idx].FullName -Raw | ConvertFrom-Json
                                    Write-Host ("  [$($idx+1)] $($pFiles[$idx].Name) | Fmax=$($data.fmax_mhz)MHz | $($data.co_text) | $($data.note)")
                                }
                                $pick = (Read-Host '输入编号加载应用（回车取消）').Trim()
                                if ($pick -match '^\d+$' -and [int]$pick -ge 1 -and [int]$pick -le $pFiles.Count) {
                                    $chosen = Get-Content $pFiles[[int]$pick - 1].FullName -Raw | ConvertFrom-Json
                                    if ($chosen.fmax_mhz -gt 0) { [void](Set-FMaxVerified $cpu ([uint32]$chosen.fmax_mhz)) }
                                    [void](Set-AllCOVerified $cpu ([int[]]$chosen.co))
                                }
                            }
                            Read-Host '按回车继续'
                        }
                        '4' {
                            $inMin = Read-Host 'AIDA64 三项终测时长（分钟）[默认 30]'
                            $m = if ([string]::IsNullOrWhiteSpace($inMin)) { 30 } else { [int]$inMin }
                            [void][PowerKeepAwake]::SetThreadExecutionState([PowerKeepAwake]::ES_CONTINUOUS -bor [PowerKeepAwake]::ES_SYSTEM_REQUIRED)
                            try { [void](Run-AidaFinal -round 1 -co $curCO -durationMin $m) }
                            finally { [void][PowerKeepAwake]::SetThreadExecutionState([PowerKeepAwake]::ES_CONTINUOUS) }
                            Read-Host "`n测试结束，按回车继续"
                        }
                        '5' {
                            if (Test-Path $LogPath) { Get-Content $LogPath -Tail 25 } else { Write-Host '暂无日志。' }
                            Read-Host "`n按回车继续"
                        }
                        '0' { break }
                    }
                    if ($sub -eq '0') { break }
                }
            }
            '0' { break }
            default { Write-Host '无效输入。' -ForegroundColor Red; Start-Sleep -Seconds 1 }
        }
        if ($choice -eq '0') { break }
    }
} finally {
    Set-CtrlCIntercept $false
    [SteadyMemLoader]::Stop()
    Stop-Process -Name 'aida64' -Force -ErrorAction SilentlyContinue
    [void][PowerKeepAwake]::SetThreadExecutionState([PowerKeepAwake]::ES_CONTINUOUS)
    if ($null -ne $cpu) { $cpu.Dispose() }
}

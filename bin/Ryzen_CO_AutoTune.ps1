<#
.SYNOPSIS
  Ryzen 9000 (Zen 5) Portable Interactive & CLI CO Auto-Tuner (v1.4)
  Menu:
    [1] 一键自动调优（自动对齐电压 -> BKT 4轮迭代探底 -> AIDA64 三项 30m 终测）
    [2] 分核负压对齐电压（最差核 -20 基准，基于 SMU PowerTable VDDCR_VDD_VID 0.1mV 精度）
    [3] 自定义模式（两步式纯数字 CO 选择 / 选测试项 / 加载 profile / 单跑终测 / 看日志）
  Safety & Reliability (v1.4):
    - Single-instance Mutex lock (prevents double-launch racing SMU & sentinel)
    - Authoritative append-only journal (log\events_journal.jsonl) + auto-rebuild CSV (backup before overwrite)
    - File-lock retry + fallback logging (Excel/WPS locking CSV never crashes tuning)
    - Atomic sentinel (log\active_run.json) with GetTickCount64 uptime + optional EventLog 3-state freeze classification
    - Dedicated ALIGN sentinel (probe states never pollute history_profiles.csv)
    - Ctrl+C/Q Y/N guard across all 3 long-running stages + guaranteed finally CO restore in alignment
    - Pre-test freeze risk warning (<= direction) + auto-deepen cap before known freeze CO
    - Full schema validation (-50..0, 8 cores) + per-row CSV fault tolerance + UTF-8 BOM cross-device safety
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
try { & chcp.com 65001 >$null 2>&1 } catch {}
try {
    [Console]::InputEncoding  = [System.Text.Encoding]::UTF8
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
} catch {}
$OutputEncoding = [System.Text.Encoding]::UTF8
$Host.UI.RawUI.WindowTitle = 'Ryzen 9000 CO 自动调优工具 (v1.4)'

# --- Portable Relative Paths ---
$rootDir        = Split-Path -Parent $PSScriptRoot
$profileDir     = Join-Path $rootDir 'profile'
$logDir         = Join-Path $rootDir 'log'
$ycLogDir       = Join-Path $logDir  'yc_runs'
$crashDir       = Join-Path $logDir  'crashes'
$backupDir      = Join-Path $logDir  'backups'
$toolsDir       = Join-Path $rootDir 'tools'

$DllPath        = Join-Path $toolsDir   'SMUDebugTool\ZenStates-Core.dll'
$YcExe          = Join-Path $toolsDir   'y-cruncher\y-cruncher.exe'
$AidaExe        = Join-Path $toolsDir   'AIDA64\aida64.exe'

$LogPath        = Join-Path $logDir     'autotune.log'
$FallbackLog    = Join-Path $logDir     'autotune_fallback.log'
$CrashLogPath   = Join-Path $logDir     'crash_history.log'
$JournalPath    = Join-Path $logDir     'events_journal.jsonl'
$ActiveRunPath  = Join-Path $logDir     'active_run.json'
$HistCsv        = Join-Path $profileDir 'history_profiles.csv'
$HistHashFile   = Join-Path $logDir     'history_csv.sha256'
$AlignedProfile = Join-Path $profileDir 'aligned_base.json'
$BestScreenFile = Join-Path $profileDir 'best_screened.json'

foreach ($d in @($profileDir, $logDir, $ycLogDir, $crashDir, $backupDir)) {
    New-Item -ItemType Directory -Path $d -Force | Out-Null
}

# --- Native Helpers (Anti-sleep, SteadyMemLoader, GetTickCount64) ---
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

public static class NativeClock {
    [DllImport("kernel32.dll")]
    public static extern ulong GetTickCount64();
}

public static class SteadyMemLoader {
    private static volatile bool _running = false;
    private static Thread[] _threads = null;

    // Allocates ~5% RAM (~1.5 GB across 8 threads) and performs steady memory read/write
    public static void Start(int threadCount, int mbPerThread) {
        if (_running) return;
        _running = true;
        _threads = new Thread[threadCount];
        for (int t = 0; t < threadCount; t++) {
            int idx = t;
            _threads[t] = new Thread(() => {
                int len = mbPerThread * 256 * 1024;
                int[] buf = new int[len];
                for (int i = 0; i < len; i += 1024) buf[i] = i;
                int step = 16;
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

# --- Global Runtime Flags ---
$script:Utf8NoBom          = New-Object System.Text.UTF8Encoding($false)
$script:Utf8Bom            = New-Object System.Text.UTF8Encoding($true)
$script:EventLogAvailable  = $false
$script:IsInteractiveConsole = (-not $NonInteractive) -and [string]::IsNullOrWhiteSpace($StartCO) -and ($TargetFreqMHz -le 0)
$script:CsvSyncWarned      = $false
try {
    $svc = Get-Service -Name 'EventLog' -ErrorAction SilentlyContinue
    if ($null -ne $svc -and $svc.Status -eq 'Running') {
        $script:EventLogAvailable = $true
    }
} catch {}

# --- 1. Crash-Safe, Atomic, Lock-Tolerant File Helpers ---
function Get-BytesWithOptionalBom([string]$path, [string]$content, [bool]$append) {
    $isNew = (-not $append) -or (-not (Test-Path $path)) -or ((Get-Item $path -ErrorAction SilentlyContinue).Length -eq 0)
    $rawBytes = $script:Utf8NoBom.GetBytes($content)
    if ($isNew) {
        $bom = $script:Utf8Bom.GetPreamble()
        $combined = New-Object byte[] ($bom.Length + $rawBytes.Length)
        [Array]::Copy($bom, 0, $combined, 0, $bom.Length)
        [Array]::Copy($rawBytes, 0, $combined, $bom.Length, $rawBytes.Length)
        return $combined
    }
    return $rawBytes
}

function Write-SyncFile([string]$path, [string]$content, [bool]$append = $false, [int]$retries = 3) {
    for ($attempt = 1; $attempt -le $retries; $attempt++) {
        try {
            $bytes = Get-BytesWithOptionalBom $path $content $append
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
            return $true
        } catch {
            if ($attempt -lt $retries) { Start-Sleep -Milliseconds 200 }
        }
    }
    return $false
}

function Write-AtomicSyncFile([string]$path, [string]$content, [bool]$withBom = $true, [int]$retries = 3) {
    $tmpPath = "$path.tmp"
    $rawBytes = $script:Utf8NoBom.GetBytes($content)
    $bytes = if ($withBom) {
        $bom = $script:Utf8Bom.GetPreamble()
        $combined = New-Object byte[] ($bom.Length + $rawBytes.Length)
        [Array]::Copy($bom, 0, $combined, 0, $bom.Length)
        [Array]::Copy($rawBytes, 0, $combined, $bom.Length, $rawBytes.Length)
        $combined
    } else {
        $rawBytes
    }
    for ($attempt = 1; $attempt -le $retries; $attempt++) {
        try {
            $fs = New-Object System.IO.FileStream(
                $tmpPath, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None,
                4096, [System.IO.FileOptions]::WriteThrough
            )
            try {
                $fs.Write($bytes, 0, $bytes.Length)
                $fs.Flush($true)
            } finally {
                $fs.Dispose()
            }
            if (Test-Path $path) {
                $swapBk = "$path.swapbak"
                if (Test-Path $swapBk) { Remove-Item $swapBk -Force -ErrorAction SilentlyContinue }
                [System.IO.File]::Replace($tmpPath, $path, $swapBk)
                Remove-Item $swapBk -Force -ErrorAction SilentlyContinue
            } else {
                [System.IO.File]::Move($tmpPath, $path)
            }
            return $true
        } catch {
            if ($attempt -lt $retries) { Start-Sleep -Milliseconds 200 }
        }
    }
    return $false
}

function Write-SyncLog([string]$msg, [ConsoleColor]$color = [ConsoleColor]::Gray) {
    $line = '[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $msg
    Write-Host $line -ForegroundColor $color
    $ok = Write-SyncFile -path $LogPath -content ($line + "`r`n") -append $true
    if (-not $ok) {
        [void](Write-SyncFile -path $FallbackLog -content ($line + "`r`n") -append $true)
    }
}

function Write-CrashLog([string]$msg, [string]$runId = '') {
    if ($runId -and (Test-Path $CrashLogPath)) {
        try {
            $existing = Get-Content -Path $CrashLogPath -Raw -Encoding UTF8 -ErrorAction SilentlyContinue
            if ($existing -and $existing.Contains($runId)) { return }
        } catch {}
    }
    $tag = if ($runId) { " [run_id=$runId]" } else { '' }
    $line = '[{0}]{1} {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $tag, $msg
    [void](Write-SyncFile -path $CrashLogPath -content ($line + "`r`n") -append $true)
}

function Sanitize-CsvText([string]$s) {
    if ($null -eq $s) { return '' }
    return (($s -replace '[\r\n"]+', ' ') -replace ',', ';').Trim()
}

function Get-FileSha256([string]$path) {
    try {
        if (-not (Test-Path $path)) { return '' }
        $sha = [System.Security.Cryptography.SHA256]::Create()
        $bytes = [System.IO.File]::ReadAllBytes($path)
        $hash = $sha.ComputeHash($bytes)
        $sha.Dispose()
        return ([BitConverter]::ToString($hash) -replace '-', '')
    } catch { return '' }
}

function Test-ValidCO($co) {
    if ($null -eq $co) { return $false }
    if ($co.Count -ne 8) { return $false }
    for ($i = 0; $i -lt 8; $i++) {
        $v = 0
        if (-not [int]::TryParse([string]$co[$i], [ref]$v)) { return $false }
        if ($v -lt $MinCO -or $v -gt $MaxCO) { return $false }
    }
    return $true
}

function Format-CO([int[]]$arr) {
    $parts = for ($i = 0; $i -lt 8; $i++) { 'C{0}:{1}' -f $i, $arr[$i] }
    return ($parts -join ' ')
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

function Get-UptimeSeconds {
    return [double]([NativeClock]::GetTickCount64() / 1000.0)
}

function Get-BootTimeUtc {
    $upSec = Get-UptimeSeconds
    return ([datetime]::UtcNow.AddSeconds(-$upSec))
}

function New-RunId {
    $hex = [Guid]::NewGuid().ToString('N').Substring(0, 8)
    return ('{0}_{1}' -f (Get-Date -Format 'yyyyMMdd_HHmmss'), $hex)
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
    $ok = Write-AtomicSyncFile -path (Join-Path $profileDir $fileName) -content ($json + "`r`n") -withBom $true
    if (-not $ok) {
        Write-SyncLog ("PROFILE_WARN: 写入 profile\$fileName 失败（可能被其他程序占用），跳过不影响主流程。") ([ConsoleColor]::Yellow)
    }
}

# --- 2. Authoritative Append-Only Journal (events_journal.jsonl) + CSV View Sync ---
function Read-JournalRecords {
    $list = @()
    if (-not (Test-Path $JournalPath)) { return $list }
    try {
        $lines = Get-Content -Path $JournalPath -Encoding UTF8 -ErrorAction Stop
        foreach ($ln in $lines) {
            if ([string]::IsNullOrWhiteSpace($ln)) { continue }
            try {
                $obj = $ln | ConvertFrom-Json
                if ($null -ne $obj -and (Test-ValidCO $obj.co)) {
                    $list += [pscustomobject]@{
                        event_id  = [string]$obj.event_id
                        timestamp = [string]$obj.timestamp
                        status    = [string]$obj.status
                        fmax_mhz  = [int]$obj.fmax_mhz
                        co        = [int[]]@($obj.co | ForEach-Object { [int]$_ })
                        note      = [string]$obj.note
                    }
                }
            } catch {}
        }
    } catch {}
    return $list
}

function Import-LegacyCsvToJournalIfNeeded {
    if ((Test-Path $JournalPath) -or (-not (Test-Path $HistCsv))) { return }
    try {
        $rows = @(Import-Csv -Path $HistCsv -Encoding UTF8 -ErrorAction Stop)
        $sb = New-Object System.Text.StringBuilder
        $idx = 0
        foreach ($r in $rows) {
            $idx++
            try {
                $coArr = @([int]$r.C0,[int]$r.C1,[int]$r.C2,[int]$r.C3,[int]$r.C4,[int]$r.C5,[int]$r.C6,[int]$r.C7)
                if (-not (Test-ValidCO $coArr)) { continue }
                $rec = [ordered]@{
                    event_id  = "legacy_$idx"
                    timestamp = [string]$r.Timestamp
                    status    = [string]$r.Status
                    fmax_mhz  = [int]$r.Fmax_MHz
                    co        = $coArr
                    note      = (Sanitize-CsvText ([string]$r.Note))
                }
                [void]$sb.AppendLine(($rec | ConvertTo-Json -Compress))
            } catch {}
        }
        if ($sb.Length -gt 0) {
            [void](Write-AtomicSyncFile -path $JournalPath -content $sb.ToString() -withBom $false)
            [void](Write-AtomicSyncFile -path $HistHashFile -content (Get-FileSha256 $HistCsv) -withBom $false)
        }
    } catch {}
}

function Sync-HistoryCsvFromJournal {
    $records = @(Read-JournalRecords)
    if ($records.Count -eq 0) { return }

    # Backup history_profiles.csv if externally modified since our last write
    if (Test-Path $HistCsv) {
        $curHash = Get-FileSha256 $HistCsv
        $lastHash = if (Test-Path $HistHashFile) { (Get-Content -Path $HistHashFile -Raw -Encoding UTF8 -ErrorAction SilentlyContinue).Trim() } else { '' }
        if ($lastHash -and $curHash -and ($curHash -ne $lastHash)) {
            $bkName = 'history_profiles_{0}.csv' -f (Get-Date -Format 'yyyyMMdd_HHmmss')
            try {
                Copy-Item -Path $HistCsv -Destination (Join-Path $backupDir $bkName) -Force -ErrorAction Stop
                Write-SyncLog ("CSV_EXT_EDIT: 检测到 history_profiles.csv 被外部修改，已自动备份至 log\backups\$bkName 并从权威账本重建。") ([ConsoleColor]::Yellow)
            } catch {}
        }
    }

    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine('Timestamp,Status,Fmax_MHz,C0,C1,C2,C3,C4,C5,C6,C7,Note')
    foreach ($rec in $records) {
        $noteSafe = Sanitize-CsvText $rec.note
        [void]$sb.AppendLine(('{0},{1},{2},{3},{4}' -f $rec.timestamp, $rec.status, $rec.fmax_mhz, ($rec.co -join ','), $noteSafe))
    }

    $ok = Write-AtomicSyncFile -path $HistCsv -content $sb.ToString() -withBom $true
    if ($ok) {
        [void](Write-AtomicSyncFile -path $HistHashFile -content (Get-FileSha256 $HistCsv) -withBom $false)
        $script:CsvSyncWarned = $false
    } else {
        if (-not $script:CsvSyncWarned) {
            Write-SyncLog 'CSV_LOCKED: profile\history_profiles.csv 正被其他程序（如 Excel/WPS）占用，新记录已安全写入权威账本，关闭后自动同步覆盖。' ([ConsoleColor]::Yellow)
            $script:CsvSyncWarned = $true
        }
    }
}

function Append-ProfileHistory([int]$fmaxMHz, [int[]]$co, [string]$status, [string]$note, [string]$eventId = '') {
    if (-not (Test-ValidCO $co)) {
        Write-SyncLog ('HISTORY_SKIP_INVALID_CO: 拒绝写入非法 CO ' + ($co -join ',')) ([ConsoleColor]::Red)
        return
    }
    if (-not $eventId) { $eventId = New-RunId }

    # Idempotency check against authoritative journal
    if (Test-Path $JournalPath) {
        try {
            $jRaw = Get-Content -Path $JournalPath -Raw -Encoding UTF8 -ErrorAction SilentlyContinue
            if ($jRaw -and $jRaw.Contains('"event_id":"' + $eventId + '"')) {
                Sync-HistoryCsvFromJournal
                return
            }
        } catch {}
    }

    $rec = [ordered]@{
        event_id  = $eventId
        timestamp = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
        status    = $status
        fmax_mhz  = $fmaxMHz
        co        = [int[]]$co
        note      = (Sanitize-CsvText $note)
    }
    $line = ($rec | ConvertTo-Json -Compress) + "`r`n"
    $ok = Write-SyncFile -path $JournalPath -content $line -append $true
    if (-not $ok) {
        [void](Write-SyncFile -path $FallbackLog -content ("JOURNAL_WRITE_FAIL " + $line) -append $true)
    }
    Sync-HistoryCsvFromJournal
}

# --- 3. Sentinel File (log\active_run.json) & Crash Recovery ---
function Set-ActiveRun {
    param(
        [string]$RunId,
        [string]$Stage,
        [string]$TestName,
        [int]$FmaxMHz,
        [int[]]$CO,
        [int]$Round = 0,
        [string]$YcLog = '',
        [int[]]$OrigCO = $null,
        [int]$ParkCO = 0,
        [int]$ProbeCore = -1
    )
    $nowUtc = [datetime]::UtcNow
    $obj = [ordered]@{
        run_id           = $RunId
        stage            = $Stage
        test_name        = $TestName
        fmax_mhz         = $FmaxMHz
        co               = [int[]]$CO
        sig              = (Get-RelSignature $CO)
        orig_co          = if ($null -ne $OrigCO) { [int[]]$OrigCO } else { $null }
        park_co          = $ParkCO
        probe_core       = $ProbeCore
        round            = $Round
        start_time_local = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
        start_time_utc   = $nowUtc.ToString('o')
        boot_time_utc    = (Get-BootTimeUtc).ToString('o')
        start_uptime_sec = [Math]::Round((Get-UptimeSeconds), 1)
        pid              = $PID
        yc_log           = $YcLog
        eventlog_ok      = $script:EventLogAvailable
    }
    $json = $obj | ConvertTo-Json -Depth 4
    [void](Write-AtomicSyncFile -path $ActiveRunPath -content ($json + "`r`n") -withBom $false)
}

function Clear-ActiveRun([string]$RunId = '') {
    if (-not (Test-Path $ActiveRunPath)) { return }
    try {
        if ($RunId) {
            $d = Get-Content -Path $ActiveRunPath -Raw -Encoding UTF8 -ErrorAction SilentlyContinue | ConvertFrom-Json
            if ($d -and $d.run_id -and $d.run_id -ne $RunId) { return }
        }
        Remove-Item -Path $ActiveRunPath -Force -ErrorAction SilentlyContinue
    } catch {}
}

function Test-RebootBetweenSentinel($s) {
    $nowUtc = [datetime]::UtcNow
    $curUptime = Get-UptimeSeconds
    $curBootUtc = Get-BootTimeUtc
    try {
        $startUtc = [datetime]::Parse([string]$s.start_time_utc).ToUniversalTime()
        $savedBootUtc = [datetime]::Parse([string]$s.boot_time_utc).ToUniversalTime()
        # Immune to DST/NTP drift and catches fast crash+reboot right after boot
        $wallElapsed = ($nowUtc - $startUtc).TotalSeconds
        if (($curUptime + 15) -lt $wallElapsed) { return $true }
        if ([Math]::Abs(($curBootUtc - $savedBootUtc).TotalSeconds) -gt 60) { return $true }
    } catch {}
    return $false
}

function Get-RebootEvidence([datetime]$startUtc) {
    $ev = [ordered]@{ HasKP41 = $false; HasBugCheck = $false; HasCleanShutdown = $false; EventTime = '' }
    if (-not $script:EventLogAvailable) { return [pscustomobject]$ev }
    try {
        $events = Get-WinEvent -FilterHashtable @{ LogName='System'; StartTime=$startUtc.ToLocalTime() } -ErrorAction SilentlyContinue |
            Where-Object {
                ($_.ProviderName -eq 'Microsoft-Windows-Kernel-Power' -and $_.Id -eq 41) -or
                ($_.ProviderName -eq 'Microsoft-Windows-WER-SystemErrorReporting' -and $_.Id -eq 1001) -or
                ($_.ProviderName -eq 'User32' -and $_.Id -eq 1074) -or
                ($_.ProviderName -eq 'EventLog' -and $_.Id -eq 6006)
            } | Sort-Object TimeCreated
        foreach ($e in $events) {
            if ($e.ProviderName -eq 'Microsoft-Windows-Kernel-Power' -and $e.Id -eq 41) {
                $ev.HasKP41 = $true; $ev.EventTime = $e.TimeCreated.ToString('yyyy-MM-dd HH:mm:ss')
            } elseif ($e.Id -eq 1001) {
                $ev.HasBugCheck = $true; if (-not $ev.EventTime) { $ev.EventTime = $e.TimeCreated.ToString('yyyy-MM-dd HH:mm:ss') }
            } elseif ($e.Id -in 1074, 6006) {
                $ev.HasCleanShutdown = $true; if (-not $ev.EventTime) { $ev.EventTime = $e.TimeCreated.ToString('yyyy-MM-dd HH:mm:ss') }
            }
        }
    } catch {}
    return [pscustomobject]$ev
}

function Resolve-PendingSentinels {
    # Clean stale .tmp files in log\
    Get-ChildItem -Path $logDir -Filter '*.tmp' -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue

    $toProcess = @()
    if (Test-Path $ActiveRunPath) {
        try {
            $raw = Get-Content -Path $ActiveRunPath -Raw -Encoding UTF8 -ErrorAction Stop
            $parsed = $raw | ConvertFrom-Json
            if ($null -eq $parsed -or [string]::IsNullOrWhiteSpace($parsed.run_id)) { throw 'Missing run_id' }
            $pendingPath = Join-Path $crashDir ("pending_{0}.json" -f $parsed.run_id)
            if (Test-Path $pendingPath) { Remove-Item $pendingPath -Force -ErrorAction SilentlyContinue }
            [System.IO.File]::Move($ActiveRunPath, $pendingPath)
        } catch {
            $badPath = Join-Path $crashDir ('corrupt_{0}.json' -f (Get-Date -Format 'yyyyMMdd_HHmmss'))
            try { [System.IO.File]::Move($ActiveRunPath, $badPath) } catch { Remove-Item $ActiveRunPath -Force -ErrorAction SilentlyContinue }
            Write-SyncLog ("SENTINEL_CORRUPT: 检测到损坏的哨兵文件，已归档至 $badPath（未写入脏记录）") ([ConsoleColor]::Yellow)
            Write-CrashLog "CORRUPT_SENTINEL archived to $badPath"
        }
    }

    $pendingFiles = @(Get-ChildItem -Path $crashDir -Filter 'pending_*.json' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime)
    foreach ($pf in $pendingFiles) {
        $s = $null
        try {
            $s = Get-Content -Path $pf.FullName -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json
        } catch {
            $badPath = Join-Path $crashDir ('corrupt_{0}.json' -f (Get-Date -Format 'yyyyMMdd_HHmmss'))
            [System.IO.File]::Move($pf.FullName, $badPath)
            continue
        }

        $runId = [string]$s.run_id
        $stage = [string]$s.stage
        $testName = [string]$s.test_name
        $fmax = [int]$s.fmax_mhz
        $coArr = if (Test-ValidCO $s.co) { [int[]]@($s.co | ForEach-Object { [int]$_ }) } else { $null }
        $startUtc = [datetime]::UtcNow.AddMinutes(-10)
        try { $startUtc = [datetime]::Parse([string]$s.start_time_utc).ToUniversalTime() } catch {}

        $rebooted = Test-RebootBetweenSentinel $s
        $classification = 'ABORTED_KILL'
        $ev = $null

        if ($rebooted) {
            $ev = Get-RebootEvidence $startUtc
            if ($ev.HasKP41 -or $ev.HasBugCheck) {
                $classification = 'HARD_FREEZE_CONFIRMED'
            } elseif ($ev.HasCleanShutdown -and -not $ev.HasKP41) {
                $classification = 'CLEAN_REBOOT_ABORT'
            } else {
                $classification = 'UNVERIFIED_REBOOT_FREEZE'
            }
        }

        $coStr = if ($coArr) { Format-CO $coArr } else { 'N/A' }
        $evNote = if ($ev -and $ev.EventTime) { "事件时间 $($ev.EventTime)" } else { '无 EventLog 事件' }

        if ($stage -eq 'ALIGN') {
            $park = [int]$s.park_co
            $pCore = [int]$s.probe_core
            $msg = "ALIGN_${classification}: 对齐探测阶段中断 | Fmax=${fmax}MHz | 探测核=C$pCore | 临时压低值=$park | 探测CO=$coStr | $evNote"
            Write-SyncLog $msg ([ConsoleColor]::Yellow)
            Write-CrashLog $msg $runId
            if ($classification -match 'FREEZE') {
                Write-Host '  [提示] 上次在「分核电压对齐」探测期间发生异常重启（未污染历史安全表）。建议调高 parkCO（例如从 -35 改为 -25）再对齐。' -ForegroundColor Yellow
            }
        } else {
            $recordAsFreeze = $false
            if ($classification -eq 'HARD_FREEZE_CONFIRMED') {
                $recordAsFreeze = $true
            } elseif ($classification -eq 'UNVERIFIED_REBOOT_FREEZE') {
                Write-Host ''
                Write-Host '[异常重启确认] 检测到上次任务未收尾且系统发生了重启（EventLog 已关闭或无 KP41/1074 事件）：' -ForegroundColor Yellow
                Write-Host ("  启动时间: $($s.start_time_local) | 项目: $testName | 目标频率: ${fmax} MHz")
                Write-Host ("  当时参数: $coStr")
                if ($script:IsInteractiveConsole) {
                    $ans = (Read-Host '  上次是硬冻屏/蓝屏吗？(Y=补记为硬冻屏失败，N=视为正常关机/重启)').Trim().ToUpperInvariant()
                    if ($ans -eq 'Y') { $recordAsFreeze = $true }
                } else {
                    Write-SyncLog 'RECOVERY_NONINTERACTIVE: 无法确认重启原因，仅写入 crash_history.log，不污染权威账本。' ([ConsoleColor]::Yellow)
                }
            }

            if ($recordAsFreeze -and $coArr) {
                $freezeStatus = if ($stage -eq 'PHASE2') { 'FAIL_AIDA64_FREEZE' } else { "FAIL_${testName}_FREEZE" }
                $note = "硬冻屏/异常重启（启动于 $($s.start_time_local)，$evNote）"
                $msg = "HARD_FREEZE_RECORDED: $freezeStatus | Fmax=${fmax}MHz | $coStr | $note"
                Write-SyncLog $msg ([ConsoleColor]::Red)
                Write-CrashLog $msg $runId
                Append-ProfileHistory -fmaxMHz $fmax -co $coArr -status $freezeStatus -note $note -eventId ("freeze_" + $runId)
            } else {
                $msg = "${classification}: $testName | Fmax=${fmax}MHz | $coStr | 启动于 $($s.start_time_local)（未记为硬件冻屏）"
                Write-SyncLog $msg ([ConsoleColor]::Yellow)
                Write-CrashLog $msg $runId
            }
        }

        $archivePath = Join-Path $crashDir ("settled_{0}.json" -f $runId)
        try {
            if (Test-Path $archivePath) { Remove-Item $archivePath -Force -ErrorAction SilentlyContinue }
            [System.IO.File]::Move($pf.FullName, $archivePath)
        } catch {}
    }
}

# --- 4. Baseline & Freeze-Risk Analysis (Reads Authoritative Journal First) ---
function Get-AllHistoryRecords {
    Import-LegacyCsvToJournalIfNeeded
    $jRecs = @(Read-JournalRecords)
    if ($jRecs.Count -gt 0) { return $jRecs }

    # Fallback: per-row tolerant CSV read
    $list = @()
    if (-not (Test-Path $HistCsv)) { return $list }
    try {
        $rows = @(Import-Csv -Path $HistCsv -Encoding UTF8 -ErrorAction Stop)
        foreach ($r in $rows) {
            try {
                $coArr = [int[]]@([int]$r.C0,[int]$r.C1,[int]$r.C2,[int]$r.C3,[int]$r.C4,[int]$r.C5,[int]$r.C6,[int]$r.C7)
                if (-not (Test-ValidCO $coArr)) { continue }
                $list += [pscustomobject]@{
                    event_id  = ''
                    timestamp = [string]$r.Timestamp
                    status    = [string]$r.Status
                    fmax_mhz  = [int]$r.Fmax_MHz
                    co        = $coArr
                    note      = [string]$r.Note
                }
            } catch {}
        }
    } catch {}
    return $list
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
        NextFailStatus    = ''
    }

    $rows = @(Get-AllHistoryRecords | Where-Object { $_.fmax_mhz -eq $targetFmax })
    if ($rows.Count -eq 0) { return [pscustomobject]$res }

    $alignedRows = @($rows | Where-Object { $_.status -eq 'ALIGNED_BASE' })
    if ($alignedRows.Count -gt 0) {
        $lastAligned = $alignedRows[-1]
        $res.HasAlignedBase = $true
        $res.AlignedCO      = [int[]]$lastAligned.co
        $res.AlignedTime    = $lastAligned.timestamp
        $res.AlignedSig     = Get-RelSignature $lastAligned.co
    }

    $passStatusSet = @("PASS_${screenTest}", 'FINAL_STABLE')
    $failRecords = @()
    $bestPassRow = $null
    $bestPassSum = [int]::MaxValue

    foreach ($r in $rows) {
        $rco = [int[]]$r.co
        $rSig = Get-RelSignature $rco
        $rsum = Get-COSum $rco

        if ($r.status -match '^FAIL_') {
            $failRecords += [pscustomobject]@{ Status=$r.status; CO=$rco; Sig=$rSig; Sum=$rsum; Time=$r.timestamp }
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

        $deeper = [int[]]@(for ($i = 0; $i -lt 8; $i++) { [Math]::Max($MinCO, $bestPassRow.co[$i] - $stepVal) })
        $deeperSum = Get-COSum $deeper
        if ($deeperSum -lt $bestPassSum) {
            $res.NextDeeperCO = $deeper
            $deeperSig = Get-RelSignature $deeper
            foreach ($fr in $failRecords) {
                $sameSigHit = ($fr.Sig -eq $deeperSig) -and ($deeperSum -le $fr.Sum)
                $allCoreDom = $true
                for ($i = 0; $i -lt 8; $i++) {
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

function Find-FreezeHazard([int]$targetFmax, [int[]]$targetCO) {
    $rows = @(Get-AllHistoryRecords | Where-Object { $_.fmax_mhz -eq $targetFmax -and $_.status -match '^FAIL_.*_FREEZE$' })
    if ($rows.Count -eq 0) { return $null }

    $tSig = Get-RelSignature $targetCO
    $tSum = Get-COSum $targetCO
    $matched = $null
    $matchedSum = [int]::MinValue

    foreach ($r in $rows) {
        $fCO = [int[]]$r.co
        $fSig = Get-RelSignature $fCO
        $fSum = Get-COSum $fCO
        # In Ryzen CO, deeper undervolt is MORE NEGATIVE (<=)
        $sameSigRisk = ($fSig -eq $tSig) -and ($tSum -le $fSum)
        $allCoreRisk = $true
        for ($i = 0; $i -lt 8; $i++) {
            if ($targetCO[$i] -gt $fCO[$i]) { $allCoreRisk = $false; break }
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

function Find-SafeFallbackCO([int]$targetFmax, [int[]]$freezeCO) {
    $fSum = Get-COSum $freezeCO
    $fSig = Get-RelSignature $freezeCO
    $rows = @(Get-AllHistoryRecords | Where-Object { $_.fmax_mhz -eq $targetFmax })
    $best = $null
    $bestSum = [int]::MaxValue

    # Prefer strictly safer FINAL_STABLE / PASS_* in same signature
    foreach ($r in $rows) {
        if ($r.status -notin @('FINAL_STABLE','PASS_BKT','PASS_VT3','PASS_BBP','PASS_N63','PASS_SFTv4')) { continue }
        $rSum = Get-COSum $r.co
        if ((Get-RelSignature $r.co) -eq $fSig -and $rSum -gt $fSum -and $rSum -lt $bestSum) {
            $bestSum = $rSum
            $best = [int[]]$r.co
        }
    }
    if ($null -ne $best) { return $best }

    # Fallback to ALIGNED_BASE if strictly safer
    $aligned = @($rows | Where-Object { $_.status -eq 'ALIGNED_BASE' })
    if ($aligned.Count -gt 0 -and (Get-COSum $aligned[-1].co) -gt $fSum) {
        return [int[]]$aligned[-1].co
    }
    return $null
}

function Confirm-FreezeRiskIfAny([int]$targetFmax, [int[]]$targetCO, [string]$stageLabel) {
    $hazard = Find-FreezeHazard $targetFmax $targetCO
    if ($null -eq $hazard) { return $targetCO }
    if (-not $script:IsInteractiveConsole) {
        Write-SyncLog ("FREEZE_RISK_WARN (NonInteractive): $stageLabel 目标 " + (Format-CO $targetCO) + " 触发历史冻屏记录 $($hazard.status) " + (Format-CO $hazard.co)) ([ConsoleColor]::Yellow)
        return $targetCO
    }

    $freezeCO = [int[]]$hazard.co
    $safeCO = Find-SafeFallbackCO $targetFmax $freezeCO
    $backoffCO = [int[]]@(for ($i = 0; $i -lt 8; $i++) { [Math]::Min($MaxCO, $freezeCO[$i] + 2) })

    Write-Host ''
    Write-Host "================ [冻屏风险预警 · $stageLabel] ================" -ForegroundColor Red
    Write-Host ("  历史冻屏 : $(Format-StatusCn $hazard.status) @ $($hazard.timestamp) (目标频率 ${targetFmax} MHz)") -ForegroundColor Red
    Write-Host ('  冻屏参数 : ' + (Format-CO $freezeCO)) -ForegroundColor Red
    Write-Host ('  本次目标 : ' + (Format-CO $targetCO)) -ForegroundColor Yellow
    if ($null -ne $safeCO) {
        Write-Host ('  推荐安全 : ' + (Format-CO $safeCO)) -ForegroundColor Green
    }
    Write-Host ('  冻屏 +2  : ' + (Format-CO $backoffCO)) -ForegroundColor Cyan
    Write-Host '--------------------------------------------------------------'
    if ($null -ne $safeCO) { Write-Host '  [1] 回调到推荐安全值并继续（默认）' }
    Write-Host '  [2] 回调到冻屏值 +2 并继续'
    Write-Host '  [3] 忽略预警，仍按本次目标开跑'
    Write-Host '  [0] 取消返回主菜单'

    while ($true) {
        $defTip = if ($null -ne $safeCO) { '1' } else { '2' }
        $pick = (Read-Host "请选择 [0-3，回车=$defTip]").Trim()
        if ($pick -eq '') { $pick = $defTip }
        if ($pick -eq '0') { return $null }
        if ($pick -eq '1' -and $null -ne $safeCO) { return $safeCO }
        if ($pick -eq '2') { return $backoffCO }
        if ($pick -eq '3') { return $targetCO }
        Write-Host '  无效选项，请重新输入。' -ForegroundColor Red
    }
}

# --- 5. SMU Helpers (Log-First -> Retry 3x -> Forced Readback -> Save Profile) ---
function To-Signed32([uint32]$u) {
    if ($u -ge 2147483648) { return [int]([int64]$u - 4294967296) }
    return [int]$u
}

function Read-AllCO($cpu) {
    $arr = @()
    for ($i = 0; $i -lt 8; $i++) {
        $arr += (To-Signed32 ($cpu.GetPsmMarginSingleCore([uint32]$i, [uint32]0, [uint32]0)))
    }
    return [int[]]$arr
}

function Set-AllCOVerified($cpu, [int[]]$target, [int]$maxRetries = 3, [bool]$silentLog = $false) {
    if (-not (Test-ValidCO $target)) {
        throw ('Refusing to apply invalid CO values: ' + ($target -join ','))
    }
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
                Save-Profile -fileName 'last_applied.json' -fmaxMHz ($cpu.GetFMax()) -co $rb -note '最近一次写入 CPU 的参数'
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
            Save-Profile -fileName 'last_applied.json' -fmaxMHz $rb -co (Read-AllCO $cpu) -note '最近一次调整目标频率时的参数'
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
    $sorted = $vals | Sort-Object
    if ($sorted.Count -ge 5) { $sorted = $sorted[1..($sorted.Count - 2)] }
    return ($sorted | Measure-Object -Average).Average
}

function Get-WheaCount([datetime]$since) {
    if (-not $script:EventLogAvailable) { return $null }
    try {
        $ev = Get-WinEvent -FilterHashtable @{ LogName='System'; ProviderName='Microsoft-Windows-WHEA-Logger'; StartTime=$since } -ErrorAction SilentlyContinue
        if ($null -eq $ev) { return 0 }
        return @($ev).Count
    } catch {
        return $null
    }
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

# --- Interactive Abort Guard (Long-running stages only; N/n resumes, Y/y aborts to menu) ---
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
                        Write-Host 'N（继续执行）' -ForegroundColor Green
                        Clear-PendingKeys
                        return $false
                    }
                }
            }
        }
    } catch {}
    return $false
}

# --- 6. Automatic Per-Core VID Voltage Alignment (Dedicated ALIGN Sentinel + Guaranteed Finally Restore) ---
function Invoke-AutoVidAlign($cpu, [int]$baseWorstCO = -20, [int]$parkCO = -35) {
    $curFmax = $cpu.GetFMax()
    $origCO  = Read-AllCO $cpu
    $runId   = New-RunId
    $alignCommitted = $false
    $userAborted = $false

    Write-SyncLog ("ALIGN_START Fmax=${curFmax}MHz BaseWorstCO=$baseWorstCO SafeParkCO=$parkCO") ([ConsoleColor]::Cyan)
    Write-Host '  正在启动内置 5% 恒定内存访存负载（纯内存读写，零盘伤，按 Ctrl+C/Q 可安全中止并还原 CO）...' -ForegroundColor DarkGray

    [void][PowerKeepAwake]::SetThreadExecutionState([PowerKeepAwake]::ES_CONTINUOUS -bor [PowerKeepAwake]::ES_SYSTEM_REQUIRED)
    Set-CtrlCIntercept $true
    Clear-PendingKeys
    Set-ActiveRun -RunId $runId -Stage 'ALIGN' -TestName 'ALIGN' -FmaxMHz $curFmax -CO $origCO -OrigCO $origCO -ParkCO $parkCO -ProbeCore -1
    [SteadyMemLoader]::Start(8, 180)
    Start-Sleep -Seconds 4

    try {
        Write-Host '  [1/3] 探测 8 核原始体质（寻找 VID 最高的最差核）...' -ForegroundColor Cyan
        $rawVids = @(0.0) * 8
        for ($c = 0; $c -lt 8; $c++) {
            if (Test-UserAbortRequested '分核电压对齐') { $userAborted = $true; return $null }
            $probe = [int[]]@(for ($i = 0; $i -lt 8; $i++) { if ($i -eq $c) { 0 } else { $parkCO } })
            Set-ActiveRun -RunId $runId -Stage 'ALIGN' -TestName 'ALIGN' -FmaxMHz $curFmax -CO $probe -OrigCO $origCO -ParkCO $parkCO -ProbeCore $c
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

        if (Test-UserAbortRequested '分核电压对齐') { $userAborted = $true; return $null }
        Write-Host ("  [2/3] 锁定最差核 Core $worstCore = $baseWorstCO，读取基准电压 V_ref...") -ForegroundColor Cyan
        $refProbe = [int[]]@(for ($i = 0; $i -lt 8; $i++) { if ($i -eq $worstCore) { $baseWorstCO } else { $parkCO } })
        Set-ActiveRun -RunId $runId -Stage 'ALIGN' -TestName 'ALIGN' -FmaxMHz $curFmax -CO $refProbe -OrigCO $origCO -ParkCO $parkCO -ProbeCore $worstCore
        [void](Set-AllCOVerified $cpu $refProbe 3 $true)
        $vRef = Measure-SteadyVid $cpu 9 200
        Write-SyncLog ('ALIGN_VREF -> Core {0} @ {1} : V_ref = {2:N4} V' -f $worstCore, $baseWorstCO, $vRef) ([ConsoleColor]::Green)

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
                if (Test-UserAbortRequested '分核电压对齐') { $userAborted = $true; return $null }
                $mid = [int][Math]::Floor(($lo + $hi) / 2)
                $safePark = [Math]::Min($parkCO, $mid - 6)
                if ($safePark -lt -42) { $safePark = -42 }
                $probe = [int[]]@(for ($i = 0; $i -lt 8; $i++) { if ($i -eq $c) { $mid } else { $safePark } })
                Set-ActiveRun -RunId $runId -Stage 'ALIGN' -TestName 'ALIGN' -FmaxMHz $curFmax -CO $probe -OrigCO $origCO -ParkCO $safePark -ProbeCore $c
                [void](Set-AllCOVerified $cpu $probe 3 $true)
                $v = Measure-SteadyVid $cpu 6 180
                $diff = [Math]::Abs($v - $vRef)

                if ($diff -lt $bestDiff) {
                    $bestDiff = $diff
                    $bestCO   = $mid
                    $bestVid  = $v
                }
                if ($diff -le 0.0015) { break }

                if ($v -gt $vRef) { $hi = $mid - 1 } else { $lo = $mid + 1 }
            }

            $alignedCO[$c]  = $bestCO
            $alignedVid[$c] = $bestVid
            $deltaMv = ($bestVid - $vRef) * 1000.0
            Write-Host ('        Core {0} -> CO={1,3} | VID={2:N4} V (误差 {3:+0.0;-0.0;0.0} mV)' -f $c, $bestCO, $bestVid, $deltaMv) -ForegroundColor Green
        }

        [SteadyMemLoader]::Stop()
        Start-Sleep -Milliseconds 500

        $finalCO = Set-AllCOVerified $cpu ([int[]]$alignedCO) 3 $false
        $alignCommitted = $true
        Save-Profile -fileName 'aligned_base.json' -fmaxMHz $curFmax -co $finalCO -note ("以最差核 C${worstCore}=${baseWorstCO} 为基准对齐（基准电压 {0:N4}V）" -f $vRef)
        Append-ProfileHistory -fmaxMHz $curFmax -co $finalCO -status 'ALIGNED_BASE' -note ("最差核 C${worstCore}，基准电压 {0:N4}V" -f $vRef)
        Write-SyncLog ('ALIGN_DONE -> ' + (Format-CO $finalCO) + ' (已存至 profile\aligned_base.json)') ([ConsoleColor]::Green)
        return $finalCO
    } finally {
        Set-CtrlCIntercept $false
        [SteadyMemLoader]::Stop()
        if (-not $alignCommitted) {
            if ($userAborted) {
                Write-SyncLog ('ALIGN_ABORTED: 用户主动中止，正在还原对齐前 CO -> ' + (Format-CO $origCO)) ([ConsoleColor]::Yellow)
            } else {
                Write-SyncLog ('ALIGN_RESTORE: 对齐未完成，正在还原对齐前 CO -> ' + (Format-CO $origCO)) ([ConsoleColor]::Yellow)
            }
            try { [void](Set-AllCOVerified $cpu $origCO 3 $false) } catch {}
        }
        Clear-ActiveRun $runId
        [void][PowerKeepAwake]::SetThreadExecutionState([PowerKeepAwake]::ES_CONTINUOUS)
    }
}

# --- 7. Phase 1 Runner: y-cruncher Screening (Stop on Target Completed Iterations, Excl. Iter 0) ---
function Run-YcScreen([int]$round, [int]$fmaxMHz, [int[]]$co, [string]$testName, [int]$targetIters, [int]$heartbeatSec) {
    $runId       = New-RunId
    $stamp       = Get-Date -Format 'yyyyMMdd_HHmmss'
    $outFile     = Join-Path $ycLogDir "${stamp}_${testName}_r${round}.txt"
    $errFile     = Join-Path $ycLogDir "${stamp}_${testName}_r${round}.err.txt"
    $iterSec     = 120
    $ycTotalSec  = ($targetIters * $iterSec) + 60
    $hardMaxSec  = ($targetIters * $iterSec) + 240

    Set-CtrlCIntercept $true
    Clear-PendingKeys
    Set-ActiveRun -RunId $runId -Stage 'PHASE1' -TestName $testName -FmaxMHz $fmaxMHz -CO $co -Round $round -YcLog $outFile
    Write-SyncLog ("PHASE1_START Round=$round Test=$testName Fmax=${fmaxMHz}MHz TargetIters=$targetIters (excl. Iter0, ${iterSec}s/iter) Heartbeat=${heartbeatSec}s | " + (Format-CO $co)) ([ConsoleColor]::Cyan)

    $start = Get-Date
    $proc = $null
    $lastSize = -1
    $lastChange = Get-Date
    $killReason = $null
    $reachedTarget = $false
    $userAborted = $false
    $tick = 0

    try {
        $argsStr = "pause:-2 skip-warnings stress -D:$iterSec -TL:$ycTotalSec $testName"
        $proc = Start-Process -FilePath $YcExe -ArgumentList $argsStr -WorkingDirectory (Split-Path $YcExe) `
            -RedirectStandardOutput $outFile -RedirectStandardError $errFile -PassThru -WindowStyle Hidden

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

            if ($liveTxt -match 'Exception|Error\(s\)|Failed|Coefficient|mismatch') {
                $killReason = 'YC_ERROR_DETECTED'
                & taskkill.exe /F /T /PID $proc.Id 2>&1 | Out-Null
                break
            }

            if ($tick % 5 -eq 0 -or $iterDone -ge $targetIters) {
                $wheaLive = Get-WheaCount $start
                $wheaText = if ($null -eq $wheaLive) { 'N/A' } else { "$wheaLive" }
                Write-Host ("`r  [试错 $testName] 耗时 $(Format-TimeSpanSec $elapsed) | 完整迭代: $iterDone/$targetIters | 心跳间隔: ${stale}s/${heartbeatSec}s | WHEA: $wheaText | 按 Ctrl+C/Q 可中止   ") -NoNewline -ForegroundColor DarkGray
                if ($null -ne $wheaLive -and $wheaLive -gt 0) {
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
        Write-Host ''

        Start-Sleep -Milliseconds 500
        $elapsed = [int]((Get-Date) - $start).TotalSeconds
        if ($userAborted) {
            Write-SyncLog ("PHASE1_ABORTED Round=$round Test=$testName Elapsed=${elapsed}s (用户主动中止，未改动 CO) | " + (Format-CO $co)) ([ConsoleColor]::Yellow)
            return 'ABORTED'
        }
        $whea = Get-WheaCount $start
        $wheaLog = if ($null -eq $whea) { 'N/A' } else { "$whea" }
        $wheaBad = ($null -ne $whea -and $whea -gt 0)
        $txt = if (Test-Path $outFile) { Get-Content $outFile -Raw -ErrorAction SilentlyContinue } else { '' }
        $errLines = @($txt -split "`r?`n" | Where-Object { $_ -match 'Exception|Error\(s\)|Failed|Coefficient|mismatch' } | Select-Object -First 4)
        $completedIters = Get-CompletedIterCount $txt $testName
        $speeds = @($txt -split "`r?`n" | Where-Object { $_ -match 'Test Speed:' } | ForEach-Object { $_.Trim() })
        $speedNote = if ($speeds.Count -gt 0) { $speeds[-1] } else { 'N/A' }

        $passed = ($reachedTarget -or $completedIters -ge $targetIters) -and (-not $killReason) -and ($errLines.Count -eq 0) -and (-not $wheaBad)
        if ($passed) {
            Write-SyncLog ("PHASE1_PASS Round=$round Elapsed=${elapsed}s Iters=$completedIters/$targetIters WHEA=$wheaLog | Speed=[$speedNote] (info only) | " + (Format-CO $co)) ([ConsoleColor]::Green)
            return 'PASS'
        } else {
            $detail = if ($killReason -and $killReason -ne 'YC_ERROR_DETECTED') { $killReason } elseif ($errLines.Count -gt 0) { $errLines -join ' | ' } elseif ($wheaBad) { "WHEA=$whea" } else { "ExitedEarly(${elapsed}s,Iters=$completedIters/$targetIters)" }
            Write-SyncLog ("PHASE1_FAIL Round=$round Elapsed=${elapsed}s Iters=$completedIters/$targetIters WHEA=$wheaLog | Reason=$detail | Speed=[$speedNote] | " + (Format-CO $co)) ([ConsoleColor]::Red)
            Write-CrashLog ("PHASE1_FAIL Test=$testName Fmax=${fmaxMHz}MHz Reason=$detail | " + (Format-CO $co)) $runId
            return 'FAIL'
        }
    } finally {
        Set-CtrlCIntercept $false
        if ($proc -and -not $proc.HasExited) {
            & taskkill.exe /F /T /PID $proc.Id 2>&1 | Out-Null
        }
        Clear-ActiveRun $runId
    }
}

# --- 8. Phase 2 Runner: AIDA64 Business CPU+FPU+Cache with 3x Error Detection ---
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

function Run-AidaFinal([int]$round, [int]$fmaxMHz, [int[]]$co, [int]$durationMin) {
    $runId = New-RunId
    $durationSec = $durationMin * 60
    Stop-Process -Name 'aida64' -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 1

    Set-CtrlCIntercept $true
    Clear-PendingKeys
    Set-ActiveRun -RunId $runId -Stage 'PHASE2' -TestName 'AIDA64' -FmaxMHz $fmaxMHz -CO $co -Round $round
    Write-SyncLog ("PHASE2_FINAL_START Round=$round Test=AIDA64(CPU+FPU+Cache) Fmax=${fmaxMHz}MHz Duration=${durationMin}m | " + (Format-CO $co)) ([ConsoleColor]::Magenta)

    $start = Get-Date
    $lowLoadStreak = 0
    $failReason = $null
    $userAborted = $false
    $tick = 0

    try {
        $proc = Start-Process -FilePath $AidaExe -ArgumentList "/SST CPU,FPU,Cache /SSTDUR $durationMin /SSTDELAY 2" `
            -WorkingDirectory (Split-Path $AidaExe) -PassThru

        # Ramp-up grace while staying responsive to Ctrl+C/Q
        for ($g = 0; $g -lt 8; $g++) {
            if (Test-UserAbortRequested 'AIDA64 三项终测') { $userAborted = $true; break }
            Start-Sleep -Seconds 2
        }

        while (-not $userAborted) {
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
            $wheaText = if ($null -eq $whea) { 'N/A' } else { "$whea" }
            if ($null -ne $whea -and $whea -gt 0) {
                $failReason = "WHEA_DETECTED (count=$whea at t=${elapsed}s)"
                break
            }

            $cpuLoad = 100.0
            try {
                $cpuLoad = (Get-Counter '\Processor(_Total)\% Processor Time' -ErrorAction Stop).CounterSamples[0].CookedValue
            } catch {}

            $tick++
            if ($tick % 5 -eq 0) {
                Write-Host ("`r  [终测 AIDA64三项] 进度 $(Format-TimeSpanSec $elapsed)/$(Format-TimeSpanSec $durationSec) | CPU占用: {0:N1}% | WHEA: $wheaText | 按 Ctrl+C/Q 可中止   " -f $cpuLoad) -NoNewline -ForegroundColor DarkGray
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
        Write-Host ''

        $finalElapsed = [int]((Get-Date) - $start).TotalSeconds
        if ($userAborted) {
            Stop-Process -Name 'aida64' -Force -ErrorAction SilentlyContinue
            Start-Sleep -Seconds 1
            Write-SyncLog ("PHASE2_FINAL_ABORTED Round=$round Elapsed=${finalElapsed}s (用户主动中止，未改动 CO) | " + (Format-CO $co)) ([ConsoleColor]::Yellow)
            return 'ABORTED'
        }
        $finalWhea = Get-WheaCount $start
        $wheaLog = if ($null -eq $finalWhea) { 'N/A' } else { "$finalWhea" }
        if (-not $failReason -and $null -ne $finalWhea -and $finalWhea -gt 0) { $failReason = "WHEA_DETECTED (count=$finalWhea)" }
        if (-not $failReason -and $proc) {
            $uiErr = Check-AidaUiFailure $proc.Id
            if ($uiErr) { $failReason = "AIDA64_UI_FAILURE ($uiErr)" }
        }

        Stop-Process -Name 'aida64' -Force -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 1

        if (-not $failReason) {
            Write-SyncLog ("PHASE2_FINAL_PASS Round=$round Elapsed=${finalElapsed}s WHEA=$wheaLog | " + (Format-CO $co)) ([ConsoleColor]::Green)
            return 'PASS'
        } else {
            Write-SyncLog ("PHASE2_FINAL_FAIL Round=$round Elapsed=${finalElapsed}s WHEA=$wheaLog | Reason=$failReason | " + (Format-CO $co)) ([ConsoleColor]::Red)
            Write-CrashLog ("PHASE2_FINAL_FAIL AIDA64 Fmax=${fmaxMHz}MHz Reason=$failReason | " + (Format-CO $co)) $runId
            return 'FAIL'
        }
    } finally {
        Set-CtrlCIntercept $false
        Stop-Process -Name 'aida64' -Force -ErrorAction SilentlyContinue
        Clear-ActiveRun $runId
    }
}

# --- 9. Chinese UI Formatters & Interactive Pickers ---
function Format-StatusCn([string]$status) {
    switch -Regex ($status) {
        '^ALIGNED_BASE$'        { return '初始对齐基线' }
        '^FINAL_STABLE$'        { return '终测已通过' }
        '^FAIL_AIDA64_FREEZE$'  { return '终测硬冻屏' }
        '^FAIL_(.+)_FREEZE$'    { return ($Matches[1] + ' 硬冻屏') }
        '^PASS_(.+)$'           { return ($Matches[1] + ' 初筛通过') }
        '^FAIL_AIDA64$'         { return '终测未通过' }
        '^FAIL_(.+)$'           { return ($Matches[1] + ' 初筛未通过') }
        default                 { return $status }
    }
}

function Format-ProfileNameCn([string]$fileName) {
    $base = [System.IO.Path]::GetFileNameWithoutExtension($fileName)
    switch -Regex ($base) {
        '^aligned_base$'   { return "初始对齐基线 ($base)" }
        '^best_screened$'  { return "初筛最深安全值 ($base)" }
        '^last_applied$'   { return "上次已应用 ($base)" }
        '^stable_(.+)$'    { return "终测稳定快照 ($base)" }
        default            { return $base }
    }
}

function Format-NoteCn([string]$note) {
    if ([string]::IsNullOrWhiteSpace($note)) { return '' }
    if ($note -match '^Aligned to Core(\d+)=(-?\d+) V_ref=([\d\.]+V)$') {
        return "以最差核 C$($Matches[1])=$($Matches[2]) 为基准对齐（基准电压 $($Matches[3])）"
    }
    if ($note -match '^Worst=C(\d+) V_ref=([\d\.]+V)$') {
        return "最差核 C$($Matches[1])，基准电压 $($Matches[2])"
    }
    if ($note -match '^Last SMU applied$') { return '最近一次写入 CPU 的参数' }
    if ($note -match '^Last Fmax applied$') { return '最近一次调整目标频率时的参数' }
    if ($note -match '^Round\s+(\d+)\b') { return "第 $($Matches[1]) 轮，已通过测试" }
    if ($note -match '^PASSED AIDA64\s+(\d+)m$') { return "已通过 AIDA64 三项 $($Matches[1]) 分钟终测" }
    if ($note -match '^Best PASS_(\S+)') { return "$($Matches[1]) 最深已通过测试" }
    return $note
}

function Read-IntInRange([string]$prompt, [int]$minVal, [int]$maxVal, [switch]$AllowEmpty) {
    while ($true) {
        $raw = (Read-Host $prompt).Trim()
        if ($AllowEmpty -and $raw -eq '') { return $null }
        $parsed = 0
        if ([int]::TryParse($raw, [ref]$parsed) -and $parsed -ge $minVal -and $parsed -le $maxVal) {
            return $parsed
        }
        Write-Host "  输入无效，请输入 $minVal 到 $maxVal 之间的整数$(if($AllowEmpty){'（或直接回车）'})。" -ForegroundColor Red
    }
}

function Select-ProfileInteractive([int]$curFmax, [int[]]$curCO) {
    $onlyCurrentFmax = $false
    while ($true) {
        $items = @()

        # 1) Saved JSON snapshots (exclude any sentinel/pending files)
        $pFiles = @(Get-ChildItem -Path $profileDir -Filter '*.json' -ErrorAction SilentlyContinue |
            Where-Object { $_.BaseName -notmatch '^(active_run|pending_)' } |
            Sort-Object LastWriteTime -Descending)
        foreach ($pf in $pFiles) {
            try {
                $d = Get-Content -Path $pf.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
                if (-not (Test-ValidCO $d.co)) {
                    Write-Host ("  [跳过损坏或越界方案] " + $pf.Name) -ForegroundColor DarkYellow
                    continue
                }
                $fm = [int]$d.fmax_mhz
                if ($onlyCurrentFmax -and $fm -ne $curFmax) { continue }
                $items += [pscustomobject]@{
                    Group   = '已保存方案'
                    Label   = (Format-ProfileNameCn $pf.Name)
                    Source  = "已保存方案 · $(Format-ProfileNameCn $pf.Name)"
                    FmaxMHz = $fm
                    CO      = [int[]]@($d.co | ForEach-Object { [int]$_ })
                    Time    = [string]$d.timestamp
                    Note    = (Format-NoteCn ([string]$d.note))
                }
            } catch {
                Write-Host ("  [跳过损坏 JSON] " + $pf.Name) -ForegroundColor DarkYellow
            }
        }

        # 2) Historical passed records from authoritative journal/CSV (latest 10, newest first)
        $histRows = @(Get-AllHistoryRecords | Where-Object { $_.status -match '^(PASS_|FINAL_STABLE$)' })
        [Array]::Reverse($histRows)
        $taken = 0
        foreach ($r in $histRows) {
            if ($taken -ge 10) { break }
            if ($onlyCurrentFmax -and $r.fmax_mhz -ne $curFmax) { continue }
            $stCn = Format-StatusCn $r.status
            $items += [pscustomobject]@{
                Group   = '历史通过记录'
                Label   = $stCn
                Source  = "历史记录 · $stCn"
                FmaxMHz = $r.fmax_mhz
                CO      = [int[]]$r.co
                Time    = [string]$r.timestamp
                Note    = (Format-NoteCn ([string]$r.note))
            }
            $taken++
        }

        Write-Host ''
        Write-Host '================ 选择已保存的 CO 方案 ================' -ForegroundColor Cyan
        Write-Host ("当前硬件: 目标频率 ${curFmax} MHz | 当前 CO: " + (Format-CO $curCO)) -ForegroundColor DarkGray
        Write-Host '------------------------------------------------------'

        if ($items.Count -eq 0) {
            Write-Host ($(if($onlyCurrentFmax){"未找到 ${curFmax} MHz 的方案记录，可按 F 显示全部。"}else{'profile\ 目录下暂无已保存或历史通过方案。'})) -ForegroundColor Yellow
        } else {
            $lastGroup = ''
            for ($idx = 0; $idx -lt $items.Count; $idx++) {
                $it = $items[$idx]
                if ($it.Group -ne $lastGroup) {
                    $lastGroup = $it.Group
                    if ($lastGroup -eq '历史通过记录') {
                        Write-Host ''
                        Write-Host '【历史通过记录（按时间倒序，最多显示最近 10 条）】' -ForegroundColor White
                    } else {
                        Write-Host '【已保存方案】' -ForegroundColor White
                    }
                }
                Write-Host ("  [{0}] {1} | {2} MHz | {3}" -f ($idx + 1), $it.Label, $it.FmaxMHz, (Format-CO $it.CO))
                Write-Host ("      时间: {0} | 说明: {1}" -f $it.Time, $it.Note) -ForegroundColor DarkGray
            }
        }

        Write-Host '------------------------------------------------------'
        $filterTip = if ($onlyCurrentFmax) { '[F] 显示全部频率' } else { "[F] 仅看当前频率(${curFmax} MHz)" }
        $pick = (Read-Host "操作: 输入编号 [1-$($items.Count)] 预览并选中 | $filterTip | [回车] 返回上一级").Trim()

        if ($pick -eq '') { return $null }
        if ($pick.ToUpperInvariant() -eq 'F') {
            $onlyCurrentFmax = -not $onlyCurrentFmax
            continue
        }
        $pickIdx = 0
        if ([int]::TryParse($pick, [ref]$pickIdx) -and $pickIdx -ge 1 -and $pickIdx -le $items.Count) {
            $chosen = $items[$pickIdx - 1]
            $fmaxTip = if ($chosen.FmaxMHz -eq $curFmax) { "$($chosen.FmaxMHz) MHz（与当前一致）" } else { "$($chosen.FmaxMHz) MHz（与当前 ${curFmax} MHz 不同）" }
            Write-Host ''
            Write-Host ("--- 已选中方案 [$pickIdx] 预览 ---") -ForegroundColor Yellow
            Write-Host ("  来源    : $($chosen.Source)（$($chosen.Time)）")
            Write-Host ("  目标频率: $fmaxTip")
            Write-Host ('  当前 CO : ' + (Format-CO $curCO))
            Write-Host ('  选中 CO : ' + (Format-CO $chosen.CO)) -ForegroundColor Green
            $confirm = (Read-Host '确认使用这组参数？(回车/Y=确认，N=重选)').Trim().ToUpperInvariant()
            if ($confirm -eq '' -or $confirm -eq 'Y') {
                return $chosen
            }
        } else {
            Write-Host '  无效输入，请重新选择。' -ForegroundColor Red
        }
    }
}

function Select-COInteractive([int]$curFmax, [int[]]$curCO, [string]$title = '设置 CO 参数') {
    while ($true) {
        Write-Host ''
        Write-Host ("--- $title ---") -ForegroundColor Cyan
        Write-Host ('  当前 CO: ' + (Format-CO $curCO)) -ForegroundColor DarkGray
        Write-Host '  [1] 沿用当前 CO'
        Write-Host '  [2] 全部核心同步偏移（负数如 -2 = 加大负压；正数如 2 = 回调减压）'
        Write-Host '  [3] 全部核心设为同一值（输入一个整数，范围 -50 ~ 0）'
        Write-Host '  [4] 逐核顺着填 C0~C7（直接回车保留该核原值）'
        Write-Host '  [5] 从 profile\ 选择已保存方案'
        Write-Host '  [0] 取消返回'
        $mode = (Read-Host '请选择 [0-5，回车=1]').Trim()
        if ($mode -eq '') { $mode = '1' }

        $candidate = $null
        switch ($mode) {
            '0' { return $null }
            '1' { return [pscustomobject]@{ CO = [int[]]$curCO; FmaxMHz = $null } }
            '2' {
                $delta = Read-IntInRange '输入同步偏移量（例：-2 加大负压，2 回调减压，范围 -30~30）' -30 30
                $candidate = [int[]]@(for ($i = 0; $i -lt 8; $i++) { [Math]::Max($MinCO, [Math]::Min($MaxCO, $curCO[$i] + $delta)) })
            }
            '3' {
                $val = Read-IntInRange '输入全核统一 CO 值（范围 -50~0，例：-20）' $MinCO $MaxCO
                $candidate = [int[]]@(for ($i = 0; $i -lt 8; $i++) { $val })
            }
            '4' {
                Write-Host '  依次输入 C0~C7 的值（范围 -50~0，直接回车保留该核原值）：' -ForegroundColor DarkGray
                $tmp = @()
                for ($i = 0; $i -lt 8; $i++) {
                    $v = Read-IntInRange ("    C$i [当前 $($curCO[$i])] 新值（回车保留）") $MinCO $MaxCO -AllowEmpty
                    if ($null -eq $v) { $tmp += $curCO[$i] } else { $tmp += [int]$v }
                }
                $candidate = [int[]]$tmp
            }
            '5' {
                $picked = Select-ProfileInteractive $curFmax $curCO
                if ($null -eq $picked) { continue }
                return [pscustomobject]@{ CO = [int[]]$picked.CO; FmaxMHz = [int]$picked.FmaxMHz }
            }
            default {
                Write-Host '  无效选项，请输入 0-5。' -ForegroundColor Red
                continue
            }
        }

        if ($null -ne $candidate) {
            Write-Host ''
            Write-Host '  预览修改结果:' -ForegroundColor Yellow
            Write-Host ('    修改前: ' + (Format-CO $curCO))
            Write-Host ('    修改后: ' + (Format-CO $candidate)) -ForegroundColor Green
            $ok = (Read-Host '  确认使用这组 CO？(回车/Y=确认，N=重选)').Trim().ToUpperInvariant()
            if ($ok -eq '' -or $ok -eq 'Y') {
                return [pscustomobject]@{ CO = $candidate; FmaxMHz = $null }
            }
        }
    }
}

function Parse-COInput([string]$inputStr, [int[]]$currentCO) {
    $s = $inputStr.Trim()
    if ($s -eq '') { return $currentCO }
    if ($s -match '^[+-]\d+$') {
        $delta = [int]$s
        return [int[]]@(for ($i = 0; $i -lt 8; $i++) { [Math]::Max($MinCO, [Math]::Min($MaxCO, $currentCO[$i] + $delta)) })
    }
    $parts = @($s -split '[,\s]+' | Where-Object { $_ -ne '' } | ForEach-Object { [int]$_ })
    if (Test-ValidCO $parts) { return [int[]]$parts }
    throw '输入格式无效或超出 -50~0 范围。'
}

# --- 10. Two-Phase Stress Pipeline (Screen -> Final) ---
function Invoke-AutoTunePipeline($cpu, [int[]]$initCO, [int]$targetMHz, [string]$sTest, [int]$sIters, [int]$fMin, [int]$stepVal) {
    [void][PowerKeepAwake]::SetThreadExecutionState([PowerKeepAwake]::ES_CONTINUOUS -bor [PowerKeepAwake]::ES_SYSTEM_REQUIRED)
    try {
        $curFmax = $cpu.GetFMax()
        $effectiveFmax = if ($targetMHz -gt 0) { $targetMHz } else { $curFmax }

        # Pre-test freeze risk gate
        $checkedCO = Confirm-FreezeRiskIfAny $effectiveFmax $initCO "${sTest} 初筛"
        if ($null -eq $checkedCO) {
            Write-SyncLog 'PIPELINE_CANCELLED_BY_FREEZE_WARNING' ([ConsoleColor]::Yellow)
            return
        }
        $initCO = [int[]]$checkedCO

        Write-SyncLog '=============================================================='
        Write-SyncLog ("START Stress Pipeline | Fmax=${curFmax}MHz | TargetFreq=${effectiveFmax}MHz | Screen=${sTest}(${sIters}iters,Heartbeat=${HeartbeatSec}s) | Final=AIDA64_CPU+FPU+Cache(${fMin}m) | Step=$stepVal") ([ConsoleColor]::White)

        if ($targetMHz -gt 0 -and $targetMHz -ne $curFmax) {
            $curFmax = Set-FMaxVerified $cpu ([uint32]$targetMHz)
        }

        $curCO = Set-AllCOVerified $cpu $initCO

        $round = 0
        while ($true) {
            $round++
            $res = Run-YcScreen -round $round -fmaxMHz $curFmax -co $curCO -testName $sTest -targetIters $sIters -heartbeatSec $HeartbeatSec
            if ($res -eq 'ABORTED') {
                Write-SyncLog 'PIPELINE_ABORTED_BY_USER (保持当前 CO，返回主菜单)' ([ConsoleColor]::Yellow)
                return
            }
            if ($res -ne 'PASS') {
                Append-ProfileHistory -fmaxMHz $curFmax -co $curCO -status "FAIL_${sTest}" -note "第 $round 轮，未通过测试"
                $nextCO = [int[]]@(for ($i = 0; $i -lt 8; $i++) { [Math]::Min($MaxCO, $curCO[$i] + $stepVal) })
                Write-SyncLog ("Screen failed -> Backing off +$stepVal and entering Phase 2 (AIDA64 ${fMin}m Final Test)") ([ConsoleColor]::Yellow)
                $curCO = Set-AllCOVerified $cpu $nextCO
                break
            }

            Append-ProfileHistory -fmaxMHz $curFmax -co $curCO -status "PASS_${sTest}" -note "第 $round 轮，已通过测试"
            $blNow = Get-RecommendedBaseline $curFmax $sTest $stepVal
            if ($blNow.HasBestPass -and (Get-COSum $curCO) -le (Get-COSum $blNow.BestPassCO)) {
                Save-Profile -fileName 'best_screened.json' -fmaxMHz $curFmax -co $curCO -note "${sTest} 最深已通过测试"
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

            # Stop auto-deepening before walking into a known hard freeze CO
            $nextHazard = Find-FreezeHazard $curFmax ([int[]]$nextCO)
            if ($null -ne $nextHazard) {
                Write-SyncLog ("AUTO_DEEPEN_STOP: 下一档 " + (Format-CO $nextCO) + " 命中历史硬冻屏记录 $($nextHazard.status) " + (Format-CO $nextHazard.co) + " -> 直接在当前安全档进入 AIDA64 ${fMin}m 终测。") ([ConsoleColor]::Yellow)
                break
            }
            $curCO = Set-AllCOVerified $cpu ([int[]]$nextCO)
        }

        $finalRound = 0
        while ($true) {
            $finalRound++
            $res = Run-AidaFinal -round $finalRound -fmaxMHz $curFmax -co $curCO -durationMin $fMin
            if ($res -eq 'ABORTED') {
                Write-SyncLog 'PIPELINE_ABORTED_BY_USER (保持当前 CO，返回主菜单)' ([ConsoleColor]::Yellow)
                return
            }
            if ($res -eq 'PASS') {
                $stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
                Save-Profile -fileName "stable_${stamp}.json" -fmaxMHz $curFmax -co $curCO -note "已通过 AIDA64 三项 ${fMin} 分钟终测"
                Append-ProfileHistory -fmaxMHz $curFmax -co $curCO -status 'FINAL_STABLE' -note "已通过 AIDA64 三项 ${fMin} 分钟终测"
                Write-SyncLog '================ CONVERGED! ALL TESTS PASSED ================' ([ConsoleColor]::Green)
                Write-SyncLog ("FINAL Fmax: ${curFmax}MHz | FINAL STABLE CO (请抄进 BIOS): " + (Format-CO $curCO)) ([ConsoleColor]::Green)
                Write-SyncLog ("已归档至 profile\stable_${stamp}.json 与 profile\history_profiles.csv") ([ConsoleColor]::Green)
                Write-SyncLog '=============================================================' ([ConsoleColor]::Green)
                break
            }

            Append-ProfileHistory -fmaxMHz $curFmax -co $curCO -status 'FAIL_AIDA64' -note "终测第 $finalRound 轮，未通过测试"
            if (($curCO | Where-Object { $_ -lt $MaxCO }).Count -eq 0) {
                Write-SyncLog 'STOP: Even CO=0 failed AIDA64 Final Test! Check RAM/VSOC/BIOS.' ([ConsoleColor]::Red)
                break
            }

            $nextCO = [int[]]@(for ($i = 0; $i -lt 8; $i++) { [Math]::Min($MaxCO, $curCO[$i] + $stepVal) })
            Write-SyncLog ("Final test failed -> Backing off +$stepVal and re-running ${fMin}m AIDA64 Final Test") ([ConsoleColor]::Yellow)
            $curCO = Set-AllCOVerified $cpu $nextCO
        }
    } finally {
        Stop-Process -Name 'aida64' -Force -ErrorAction SilentlyContinue
        [void][PowerKeepAwake]::SetThreadExecutionState([PowerKeepAwake]::ES_CONTINUOUS)
    }
}

# --- Main Entry (Single-Instance Mutex + Recovery + Menu) ---
if (-not (Test-Path $DllPath)) { Write-Host "找不到 tools\SMUDebugTool\ZenStates-Core.dll" -ForegroundColor Red; if ($script:IsInteractiveConsole) { Read-Host '按回车退出' }; exit 1 }
if (-not (Test-Path $YcExe))   { Write-Host "找不到 tools\y-cruncher\y-cruncher.exe" -ForegroundColor Red; if ($script:IsInteractiveConsole) { Read-Host '按回车退出' }; exit 1 }
if (-not (Test-Path $AidaExe)) { Write-Host "找不到 tools\AIDA64\aida64.exe" -ForegroundColor Red; if ($script:IsInteractiveConsole) { Read-Host '按回车退出' }; exit 1 }

$mutexName = 'Global\Ryzen_CO_AutoTune_Instance'
$createdNew = $false
$mutex = New-Object System.Threading.Mutex($false, $mutexName, [ref]$createdNew)
$hasMutex = $false
try {
    try {
        $hasMutex = $mutex.WaitOne(0, $false)
    } catch [System.Threading.AbandonedMutexException] {
        $hasMutex = $true
        Write-SyncLog 'MUTEX_ABANDONED: 检测到上一个实例异常终止，已接管单实例锁。' ([ConsoleColor]::Yellow)
    }
    if (-not $hasMutex) {
        Write-Host 'Ryzen CO 自动调优工具已在另一个窗口中运行，请勿重复打开！' -ForegroundColor Red
        if ($script:IsInteractiveConsole) { Read-Host '按回车退出' }
        exit 2
    }

    # Initialize authoritative journal & settle any pending crash sentinel BEFORE touching SMU
    Import-LegacyCsvToJournalIfNeeded
    Resolve-PendingSentinels
    Sync-HistoryCsvFromJournal

    Unblock-File -Path $DllPath -ErrorAction SilentlyContinue
    [System.Reflection.Assembly]::LoadFrom($DllPath) | Out-Null
    $cpu = [ZenStates.Core.Cpu]::new($null)

    try {
        if (-not $script:IsInteractiveConsole) {
            $base = Read-AllCO $cpu
            $init = Parse-COInput $StartCO $base
            Invoke-AutoTunePipeline $cpu $init $TargetFreqMHz $ScreenTest $ScreenIters $FinalMinutes $Step
            exit 0
        }

        while ($true) {
            Clear-Host
            $curFmax = $cpu.GetFMax()
            $curCO   = Read-AllCO $cpu
            $blInfo  = Get-RecommendedBaseline $curFmax 'BKT' 2
            $evTip   = if ($script:EventLogAvailable) { '运行中' } else { '未启用（WHEA 显示 N/A，冻屏仅按重启判定）' }
            Write-Host '================================================================' -ForegroundColor Cyan
            Write-Host '   Ryzen 9000 (Zen 5) CO 自动调优工具 (v1.4)' -ForegroundColor Cyan
            Write-Host '================================================================' -ForegroundColor Cyan
            Write-Host ("  CPU 型号  : $($cpu.info.cpuName) ($($cpu.info.codeName))")
            Write-Host ("  当前 Fmax : ${curFmax} MHz") -ForegroundColor Yellow
            Write-Host ('  当前 CO   : ' + (Format-CO $curCO)) -ForegroundColor Green
            Write-Host ("  EventLog  : $evTip") -ForegroundColor DarkGray
            if ($blInfo.HasBestPass) {
                Write-Host ('  推荐基线  : ' + (Format-CO $blInfo.BestPassCO) + "  [$(Format-StatusCn $blInfo.BestPassStatus) @ $($blInfo.BestPassTime)]") -ForegroundColor Yellow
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
                        $effectiveFmax = if ($tFreq -gt 0) { $tFreq } else { $curFmax }

                        [int[]]$autoStartCO = $null
                        $bl = Get-RecommendedBaseline $effectiveFmax 'BKT' 2
                        if ($bl.HasBestPass) {
                            Write-Host ("  检测到同频 (Fmax=${effectiveFmax}MHz) 同对齐比例下 BKT 已通过的最深安全值:") -ForegroundColor Yellow
                            Write-Host ('    [安全基线] ' + (Format-CO $bl.BestPassCO) + "  ($(Format-StatusCn $bl.BestPassStatus) @ $($bl.BestPassTime))") -ForegroundColor Green
                            if ($bl.HasAlignedBase) {
                                Write-Host ('    [初始对齐] ' + (Format-CO $bl.AlignedCO) + "  (初始对齐基线 @ $($bl.AlignedTime))") -ForegroundColor DarkGray
                            }
                            if ($null -ne $bl.NextDeeperCO) {
                                if ($bl.NextAlreadyFailed) {
                                    Write-Host ('    [提示] 再深一档 ' + (Format-CO $bl.NextDeeperCO) + " 历史记录已失败（$(Format-StatusCn $bl.NextFailStatus)），建议回车从安全基线起步。") -ForegroundColor DarkYellow
                                    $opt = (Read-Host '  回车=沿用安全基线 | B=回初始对齐值 | R=重新电压对齐').Trim().ToUpperInvariant()
                                } else {
                                    Write-Host ('    [再深一档] ' + (Format-CO $bl.NextDeeperCO)) -ForegroundColor DarkCyan
                                    $opt = (Read-Host '  回车=沿用安全基线 | N=直接从再深一档(-2)开跑 | B=回初始对齐值 | R=重新电压对齐').Trim().ToUpperInvariant()
                                }
                            } else {
                                $opt = (Read-Host '  回车=沿用安全基线 | B=回初始对齐值 | R=重新电压对齐').Trim().ToUpperInvariant()
                            }

                            if ($opt -eq 'R') {
                                if ($tFreq -gt 0 -and $tFreq -ne $curFmax) { $curFmax = Set-FMaxVerified $cpu ([uint32]$tFreq) }
                                $autoStartCO = Invoke-AutoVidAlign $cpu -20 -35
                            } elseif ($opt -eq 'B' -and $bl.HasAlignedBase) {
                                $autoStartCO = [int[]]$bl.AlignedCO
                            } elseif ($opt -eq 'N' -and $null -ne $bl.NextDeeperCO -and -not $bl.NextAlreadyFailed) {
                                $autoStartCO = [int[]]$bl.NextDeeperCO
                            } else {
                                $autoStartCO = [int[]]$bl.BestPassCO
                            }
                        } elseif ($bl.HasAlignedBase) {
                            Write-Host ("  检测到同频 (Fmax=${effectiveFmax}MHz) 初始对齐基线: " + (Format-CO $bl.AlignedCO)) -ForegroundColor Yellow
                            $realign = (Read-Host '  直接回车沿用该基线开跑，输入 R 重新执行分核电压对齐').Trim().ToUpperInvariant()
                            if ($realign -eq 'R') {
                                if ($tFreq -gt 0 -and $tFreq -ne $curFmax) { $curFmax = Set-FMaxVerified $cpu ([uint32]$tFreq) }
                                $autoStartCO = Invoke-AutoVidAlign $cpu -20 -35
                            } else {
                                $autoStartCO = [int[]]$bl.AlignedCO
                            }
                        } else {
                            Write-Host "  当前 Fmax=${effectiveFmax}MHz 无匹配基线，将先自动执行「分核负压对齐电压（最差核 -20 基准）」..." -ForegroundColor Cyan
                            if ($tFreq -gt 0 -and $tFreq -ne $curFmax) { $curFmax = Set-FMaxVerified $cpu ([uint32]$tFreq) }
                            $autoStartCO = Invoke-AutoVidAlign $cpu -20 -35
                        }

                        if ($null -ne $autoStartCO) {
                            Invoke-AutoTunePipeline $cpu ([int[]]$autoStartCO) $tFreq 'BKT' 4 30 2
                        }
                    } catch {
                        Write-SyncLog ('MENU1_ERROR: ' + $_.Exception.Message) ([ConsoleColor]::Red)
                    }
                    Read-Host "`n全自动调优流程结束，按回车返回主菜单"
                }
                '2' {
                    try {
                        Write-Host ''
                        $inFreq = Read-Host "对齐前是否设置目标 Fmax MHz [直接回车保持当前 ${curFmax}]"
                        if (-not [string]::IsNullOrWhiteSpace($inFreq)) {
                            [void](Set-FMaxVerified $cpu ([uint32]$inFreq))
                        }
                        [void](Invoke-AutoVidAlign $cpu -20 -35)
                    } catch {
                        Write-SyncLog ('MENU2_ERROR: ' + $_.Exception.Message) ([ConsoleColor]::Red)
                    }
                    Read-Host "`n按回车返回主菜单"
                }
                '3' {
                    while ($true) {
                        Clear-Host
                        $curFmax = $cpu.GetFMax()
                        $curCO   = Read-AllCO $cpu
                        Write-Host '================ 自定义模式（高级）================' -ForegroundColor Yellow
                        Write-Host ("  当前 Fmax : ${curFmax} MHz | 当前 CO : " + (Format-CO $curCO)) -ForegroundColor DarkGray
                        Write-Host '---------------------------------------------------'
                        Write-Host '  [1] 自定义自动寻优（自选 CO / 测试项 / 迭代数 / 步进）'
                        Write-Host '  [2] 手动修改目标频率 (Fmax) 或 8 核 CO'
                        Write-Host '  [3] 从 profile\ 加载已保存方案并一键应用'
                        Write-Host '  [4] 仅运行一轮 AIDA64 三项终测（CPU+FPU+Cache）'
                        Write-Host '  [5] 查看最近 25 行日志 (log\autotune.log)'
                        Write-Host '  [6] 查看崩盘/失败摘要 (log\crash_history.log)'
                        Write-Host '  [0] 返回主菜单'
                        Write-Host '---------------------------------------------------'
                        $sub = (Read-Host '请选择 [0-6]').Trim()

                        switch ($sub) {
                            '1' {
                                $inFreq = Read-Host "1) 目标频率 Fmax MHz [回车保持 ${curFmax}]"
                                $tFreq  = if ([string]::IsNullOrWhiteSpace($inFreq)) { 0 } else { [int]$inFreq }
                                $activeFmax = if ($tFreq -gt 0) { $tFreq } else { $curFmax }
                                $sel = Select-COInteractive $activeFmax $curCO '2) 选择起始 CO'
                                if ($null -eq $sel) { continue }
                                $initCO = [int[]]$sel.CO
                                if ($null -ne $sel.FmaxMHz -and $sel.FmaxMHz -gt 0 -and $sel.FmaxMHz -ne $activeFmax) {
                                    $syncF = (Read-Host "  所选方案目标频率为 $($sel.FmaxMHz) MHz，与当前 ${activeFmax} MHz 不同。是否同步切换目标频率？(Y=同步 / 回车=仅取 CO)").Trim().ToUpperInvariant()
                                    if ($syncF -eq 'Y') { $tFreq = [int]$sel.FmaxMHz }
                                }
                                $inTest = Read-Host '3) 试错项目 BKT / VT3 / BBP [默认 BKT]'
                                $sTest  = if ([string]::IsNullOrWhiteSpace($inTest)) { 'BKT' } else { $inTest.Trim().ToUpperInvariant() }
                                $inSIters = Read-Host '4) 试错目标完整迭代数（不含第0轮自检）[默认 4]'
                                $sIters   = if ([string]::IsNullOrWhiteSpace($inSIters)) { 4 } else { [int]$inSIters }
                                $inFMin   = Read-Host '5) AIDA64 三项终测时长（分钟）[默认 30]'
                                $fMin     = if ([string]::IsNullOrWhiteSpace($inFMin)) { 30 } else { [int]$inFMin }
                                $inStep   = Read-Host '6) 步进值 [默认 2]'
                                $st       = if ([string]::IsNullOrWhiteSpace($inStep)) { 2 } else { [int]$inStep }
                                Write-Host ''
                                Write-Host ('  即将开始: 目标频率={0} MHz | 起始 CO={1} | 试错={2}({3}轮) | 终测=AIDA64({4}分钟) | 步进={5}' -f $(if($tFreq -gt 0){$tFreq}else{$curFmax}), (Format-CO $initCO), $sTest, $sIters, $fMin, $st) -ForegroundColor Yellow
                                $go = (Read-Host '确认开跑？输入 Y 开始').Trim().ToUpperInvariant()
                                if ($go -eq 'Y') {
                                    Invoke-AutoTunePipeline $cpu $initCO $tFreq $sTest $sIters $fMin $st
                                    Read-Host "`n流程结束，按回车继续"
                                }
                            }
                            '2' {
                                $inFreq = Read-Host "新目标频率 Fmax MHz（回车不改，当前 ${curFmax}）"
                                if (-not [string]::IsNullOrWhiteSpace($inFreq)) {
                                    $curFmax = Set-FMaxVerified $cpu ([uint32]$inFreq)
                                }
                                $sel = Select-COInteractive $curFmax $curCO '修改 8 核 CO'
                                if ($null -ne $sel) {
                                    if ($null -ne $sel.FmaxMHz -and $sel.FmaxMHz -gt 0 -and $sel.FmaxMHz -ne $curFmax) {
                                        $syncF = (Read-Host "  所选方案目标频率为 $($sel.FmaxMHz) MHz，与当前 ${curFmax} MHz 不同。是否同步切换目标频率？(Y=同步 / 回车=仅取 CO)").Trim().ToUpperInvariant()
                                        if ($syncF -eq 'Y') { [void](Set-FMaxVerified $cpu ([uint32]$sel.FmaxMHz)) }
                                    }
                                    [void](Set-AllCOVerified $cpu ([int[]]$sel.CO))
                                }
                                Read-Host '按回车继续'
                            }
                            '3' {
                                $chosen = Select-ProfileInteractive $curFmax $curCO
                                if ($null -ne $chosen) {
                                    if ($chosen.FmaxMHz -gt 0 -and $chosen.FmaxMHz -ne $curFmax) {
                                        $syncF = (Read-Host "  所选方案目标频率为 $($chosen.FmaxMHz) MHz，与当前 ${curFmax} MHz 不同。是否同步切换目标频率？(Y=同步 / 回车=仅应用 CO)").Trim().ToUpperInvariant()
                                        if ($syncF -eq 'Y') { [void](Set-FMaxVerified $cpu ([uint32]$chosen.FmaxMHz)) }
                                    }
                                    [void](Set-AllCOVerified $cpu ([int[]]$chosen.CO))
                                }
                                Read-Host '按回车继续'
                            }
                            '4' {
                                $checkedCO = Confirm-FreezeRiskIfAny $curFmax $curCO 'AIDA64 三项终测'
                                if ($null -eq $checkedCO) { continue }
                                if ((Format-CO $checkedCO) -ne (Format-CO $curCO)) {
                                    $curCO = Set-AllCOVerified $cpu ([int[]]$checkedCO)
                                }
                                $inMin = Read-Host 'AIDA64 三项终测时长（分钟）[默认 30]'
                                $m = if ([string]::IsNullOrWhiteSpace($inMin)) { 30 } else { [int]$inMin }
                                [void][PowerKeepAwake]::SetThreadExecutionState([PowerKeepAwake]::ES_CONTINUOUS -bor [PowerKeepAwake]::ES_SYSTEM_REQUIRED)
                                try { [void](Run-AidaFinal -round 1 -fmaxMHz $curFmax -co $curCO -durationMin $m) }
                                finally { [void][PowerKeepAwake]::SetThreadExecutionState([PowerKeepAwake]::ES_CONTINUOUS) }
                                Read-Host "`n测试结束，按回车继续"
                            }
                            '5' {
                                if (Test-Path $LogPath) { Get-Content $LogPath -Tail 25 -Encoding UTF8 } else { Write-Host '暂无日志。' }
                                Read-Host "`n按回车继续"
                            }
                            '6' {
                                if (Test-Path $CrashLogPath) { Get-Content $CrashLogPath -Tail 30 -Encoding UTF8 } else { Write-Host '暂无崩盘/失败记录。' }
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
} finally {
    if ($hasMutex) {
        try { $mutex.ReleaseMutex() } catch {}
    }
    if ($null -ne $mutex) { $mutex.Dispose() }
}

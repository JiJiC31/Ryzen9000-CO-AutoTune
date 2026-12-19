<#
.SYNOPSIS
  Ryzen 9000 (Zen 5) Portable Single-CCD Interactive & CLI CO Auto-Tuner (v1.5.7)
  Architecture mirrors future Rust workspace:
    bin\RyzenCoCore.psm1     -> co-core (pure logic & data contracts, no globals/HW/GUI)
    bin\Ryzen_CO_AutoTune.ps1 -> host layer (storage, SMU adapter, Win32 platform, CLI/menu)
#>
param(
    [switch]$NonInteractive,
    [string]$StartCO = '',
    [int]$TargetFreqMHz = 0,
    [ValidateSet('BKT','VT3','BBP','N63','SFTv4')]
    [string]$ScreenTest = 'BKT',
    [ValidateRange(1, 200)]
    [int]$ScreenIters = 4,
    [ValidateRange(1, 1440)]
    [int]$FinalMinutes = 30,
    [ValidateRange(1, 20)]
    [int]$Step = 2,
    [ValidateRange(-100, 0)]
    [int]$MinCO = -50,
    [ValidateRange(-50, 0)]
    [int]$MaxCO = 0,
    [ValidateRange(30, 3600)]
    [int]$HeartbeatSec = 240,
    [ValidateRange(-45, -5)]
    [int]$ParkCO = -35,
    [ValidateRange(-40, 0)]
    [int]$BaseWorstCO = -20
)

$ErrorActionPreference = 'Continue'
try { & chcp.com 65001 >$null 2>&1 } catch {}
try {
    [Console]::InputEncoding  = [System.Text.Encoding]::UTF8
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
} catch {}
$OutputEncoding = [System.Text.Encoding]::UTF8
$Host.UI.RawUI.WindowTitle = 'Ryzen 9000 CO 自动调优工具 (v1.5.7)'

# --- Load Pure Domain Core Module ---
$coreModulePath = Join-Path $PSScriptRoot 'RyzenCoCore.psm1'
if (-not (Test-Path -LiteralPath $coreModulePath)) {
    Write-Host "找不到核心模块: $coreModulePath" -ForegroundColor Red
    if (-not $NonInteractive) { [void](Read-Host '按回车退出') }
    exit 1
}
Import-Module -Name $coreModulePath -Force -DisableNameChecking -ErrorAction Stop

# --- Portable Relative Paths ---
$rootDir      = Split-Path -Parent $PSScriptRoot
$profileDir   = Join-Path $rootDir 'profile'
$logDir       = Join-Path $rootDir 'log'
$ycLogDir     = Join-Path $logDir  'yc_runs'
$crashDir     = Join-Path $logDir  'crashes'
$toolsDir     = Join-Path $rootDir 'tools'

$DllPath      = Join-Path $toolsDir   'SMUDebugTool\ZenStates-Core.dll'
$YcExe        = Join-Path $toolsDir   'y-cruncher\y-cruncher.exe'
$AidaExe      = Join-Path $toolsDir   'AIDA64\aida64.exe'

$LogPath      = Join-Path $logDir     'autotune.log'
$FallbackLog  = Join-Path $logDir     'autotune_fallback.log'
$CrashLogPath = Join-Path $logDir     'crash_history.log'
$JournalPath  = Join-Path $logDir     'events_journal.jsonl'
$ActiveRunPath= Join-Path $logDir     'active_run.json'
$HistCsv      = Join-Path $profileDir 'history_profiles.csv'
$HwCapsPath   = Join-Path $profileDir 'hardware_caps.json'

foreach ($d in @($profileDir, $logDir, $ycLogDir, $crashDir)) {
    New-Item -ItemType Directory -Path $d -Force | Out-Null
}

# --- Native Win32 Helpers (KeepAwake, GetTickCount64, GetSystemTimes CPU load, SteadyMemLoader) ---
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

public static class NativeCpuLoad {
    [StructLayout(LayoutKind.Sequential)]
    public struct FILETIME { public uint Low; public uint High; }

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetSystemTimes(out FILETIME idle, out FILETIME kernel, out FILETIME user);

    private static ulong _prevIdle, _prevKernel, _prevUser;
    private static bool _primed = false;

    private static ulong ToU64(FILETIME ft) {
        return (((ulong)ft.High) << 32) | ft.Low;
    }

    public static void Prime() {
        FILETIME i, k, u;
        if (GetSystemTimes(out i, out k, out u)) {
            _prevIdle = ToU64(i);
            _prevKernel = ToU64(k);
            _prevUser = ToU64(u);
            _primed = true;
        }
    }

    // Returns -1.0 if unavailable/not primed; otherwise 0.0..100.0 (locale-independent, <0.1ms)
    public static double SamplePercent() {
        FILETIME i, k, u;
        if (!GetSystemTimes(out i, out k, out u)) return -1.0;
        ulong curI = ToU64(i), curK = ToU64(k), curU = ToU64(u);
        if (!_primed) {
            _prevIdle = curI; _prevKernel = curK; _prevUser = curU; _primed = true;
            return -1.0;
        }
        ulong dI = curI - _prevIdle;
        ulong dK = curK - _prevKernel;
        ulong dU = curU - _prevUser;
        _prevIdle = curI; _prevKernel = curK; _prevUser = curU;
        ulong total = dK + dU;
        if (total == 0) return -1.0;
        double busy = (double)(total - (dI <= total ? dI : total));
        return Math.Max(0.0, Math.Min(100.0, (busy / total) * 100.0));
    }
}

public static class SteadyMemLoader {
    private static readonly object _sync = new object();
    private static volatile bool _running = false;
    private static Thread[] _threads = null;

    public static bool Start(int threadCount, int mbPerThread) {
        lock (_sync) {
            if (_running || _threads != null) return true;
            _running = true;
            var started = new Thread[threadCount];
            try {
                for (int t = 0; t < threadCount; t++) {
                    int idx = t;
                    var th = new Thread(() => {
                        try {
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
                        } catch {}
                    });
                    th.IsBackground = true;
                    th.Start();
                    started[t] = th;
                }
                _threads = started;
                return true;
            } catch {
                _running = false;
                foreach (var th in started) { if (th != null) { try { th.Join(1000); } catch {} } }
                _threads = null;
                return false;
            }
        }
    }

    public static void Stop() {
        lock (_sync) {
            _running = false;
            if (_threads != null) {
                bool allDone = true;
                foreach (var th in _threads) {
                    if (th != null) {
                        try { if (!th.Join(2000)) allDone = false; } catch {}
                    }
                }
                if (allDone) _threads = null;
            }
        }
    }
}
'@ -ErrorAction SilentlyContinue

$script:UiaAvailable = $false
try {
    Add-Type -AssemblyName UIAutomationClient -ErrorAction Stop
    Add-Type -AssemblyName UIAutomationTypes -ErrorAction Stop
    $script:UiaAvailable = $true
} catch {}

# --- Runtime State ---
$script:Utf8NoBom            = New-Object System.Text.UTF8Encoding($false)
$script:Utf8Bom              = New-Object System.Text.UTF8Encoding($true)
$script:EventLogAvailable    = $false
$script:IsInteractiveConsole = (-not $NonInteractive) -and [string]::IsNullOrWhiteSpace($StartCO) -and ($TargetFreqMHz -le 0)
$script:CsvSyncWarned        = $false
$script:AidaLaunchedByTool   = $false
$script:AidaAvailable        = $false
$script:AidaIsAutomationCapable = $false
$script:AidaProductLabel     = '未安装（可选）'
$script:JournalCache         = $null
$script:JournalIdSet         = $null
$script:CoreCount            = 0
$script:CoreSlots            = @()
$script:HardMinFmaxMHz       = 1000
$script:HardMaxFmaxMHz       = 10000
$script:DetectedMinFmaxMHz   = 0
$script:DetectedMaxFmaxMHz   = 0
$script:HwFingerprint        = $null
$script:LastFmaxErrorWasClamp = $false
$script:GlobalCtrlCIntercept = $false
$script:MinCOBound           = $MinCO
$script:MaxCOBound           = $MaxCO
if ($script:MinCOBound -gt $script:MaxCOBound) {
    $tmp = $script:MinCOBound; $script:MinCOBound = $script:MaxCOBound; $script:MaxCOBound = $tmp
}

try {
    $svc = Get-Service -Name 'EventLog' -ErrorAction SilentlyContinue
    if ($null -ne $svc -and $svc.Status -eq 'Running') {
        $script:EventLogAvailable = $true
    }
} catch {}

# --- 1. Crash-Safe, Atomic, Lock-Tolerant Storage Layer ---
function Test-IsAdministrator {
    try {
        $wp = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
        return $wp.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch { return $false }
}

function Write-SyncFile {
    param(
        [string]$Path,
        [string]$Content,
        [bool]$Append = $false,
        [bool]$AllowBom = $true,
        [bool]$DurableFlush = $true,
        [int]$Retries = 3
    )
    for ($attempt = 1; $attempt -le $Retries; $attempt++) {
        try {
            $isNew = (-not $Append) -or (-not (Test-Path -LiteralPath $Path)) -or ((Get-Item -LiteralPath $Path -ErrorAction SilentlyContinue).Length -eq 0)
            $rawBytes = $script:Utf8NoBom.GetBytes($Content)
            $bytes = if ($AllowBom -and $isNew) {
                $bom = $script:Utf8Bom.GetPreamble()
                $combined = New-Object byte[] ($bom.Length + $rawBytes.Length)
                [Array]::Copy($bom, 0, $combined, 0, $bom.Length)
                [Array]::Copy($rawBytes, 0, $combined, $bom.Length, $rawBytes.Length)
                $combined
            } else {
                $rawBytes
            }
            $mode = if ($Append) { [System.IO.FileMode]::Append } else { [System.IO.FileMode]::Create }
            $opts = if ($DurableFlush) { [System.IO.FileOptions]::WriteThrough } else { [System.IO.FileOptions]::None }
            $fs = New-Object System.IO.FileStream($Path, $mode, [System.IO.FileAccess]::Write, [System.IO.FileShare]::ReadWrite, 4096, $opts)
            try {
                $fs.Write($bytes, 0, $bytes.Length)
                if ($DurableFlush) { $fs.Flush($true) } else { $fs.Flush() }
            } finally {
                $fs.Dispose()
            }
            return $true
        } catch {
            if ($attempt -lt $Retries) { Start-Sleep -Milliseconds 200 }
        }
    }
    return $false
}

function Write-AtomicSyncFile {
    param(
        [string]$Path,
        [string]$Content,
        [bool]$WithBom = $false,
        [bool]$DurableFlush = $true,
        [int]$Retries = 3
    )
    $tmpPath = "$Path.tmp"
    $swapBk  = "$Path.swapbak"
    $rawBytes = $script:Utf8NoBom.GetBytes($Content)
    $bytes = if ($WithBom) {
        $bom = $script:Utf8Bom.GetPreamble()
        $combined = New-Object byte[] ($bom.Length + $rawBytes.Length)
        [Array]::Copy($bom, 0, $combined, 0, $bom.Length)
        [Array]::Copy($rawBytes, 0, $combined, $bom.Length, $rawBytes.Length)
        $combined
    } else {
        $rawBytes
    }
    for ($attempt = 1; $attempt -le $Retries; $attempt++) {
        try {
            $opts = if ($DurableFlush) { [System.IO.FileOptions]::WriteThrough } else { [System.IO.FileOptions]::None }
            $fs = New-Object System.IO.FileStream($tmpPath, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None, 4096, $opts)
            try {
                $fs.Write($bytes, 0, $bytes.Length)
                if ($DurableFlush) { $fs.Flush($true) } else { $fs.Flush() }
            } finally {
                $fs.Dispose()
            }
            if (Test-Path -LiteralPath $Path) {
                if (Test-Path -LiteralPath $swapBk) { Remove-Item -LiteralPath $swapBk -Force -ErrorAction SilentlyContinue }
                [System.IO.File]::Replace($tmpPath, $Path, $swapBk)
                Remove-Item -LiteralPath $swapBk -Force -ErrorAction SilentlyContinue
            } else {
                [System.IO.File]::Move($tmpPath, $Path)
            }
            return $true
        } catch {
            if (Test-Path -LiteralPath $tmpPath) { Remove-Item -LiteralPath $tmpPath -Force -ErrorAction SilentlyContinue }
            if (Test-Path -LiteralPath $swapBk)  { Remove-Item -LiteralPath $swapBk -Force -ErrorAction SilentlyContinue }
            if ($attempt -lt $Retries) { Start-Sleep -Milliseconds 200 }
        }
    }
    return $false
}

function Write-SyncLog {
    param(
        [string]$Msg,
        [ConsoleColor]$Color = [ConsoleColor]::Gray,
        [bool]$DurableFlush = $true
    )
    $line = '[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Msg
    Write-Host $line -ForegroundColor $Color
    $ok = Write-SyncFile -Path $LogPath -Content ($line + "`r`n") -Append $true -AllowBom $false -DurableFlush $DurableFlush
    if (-not $ok) {
        [void](Write-SyncFile -Path $FallbackLog -Content ($line + "`r`n") -Append $true -AllowBom $false -DurableFlush $false)
    }
}

function Write-CrashLog {
    param([string]$Msg, [string]$RunId = '')
    if ($RunId -and (Test-Path -LiteralPath $CrashLogPath)) {
        try {
            $existing = Get-Content -LiteralPath $CrashLogPath -Raw -Encoding UTF8 -ErrorAction SilentlyContinue
            if ($existing -and $existing.Contains("[run_id=$RunId]")) { return }
        } catch {}
    }
    $tag = if ($RunId) { " [run_id=$RunId]" } else { '' }
    $line = '[{0}]{1} {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $tag, $Msg
    [void](Write-SyncFile -Path $CrashLogPath -Content ($line + "`r`n") -Append $true -AllowBom $true -DurableFlush $true)
}

function Get-UptimeSeconds {
    return [double]([NativeClock]::GetTickCount64() / 1000.0)
}

function Get-BootTimeUtc {
    return ([datetime]::UtcNow.AddSeconds(-(Get-UptimeSeconds)))
}

function New-RunId {
    return ('{0}_{1}' -f (Get-Date -Format 'yyyyMMdd_HHmmss'), [Guid]::NewGuid().ToString('N').Substring(0, 8))
}

function New-ReturnMainException {
    return [System.OperationCanceledException]::new('USER_RETURN_MAIN')
}

function New-ExitAppException {
    return [System.OperationCanceledException]::new('USER_EXIT_APP')
}

function Test-IsReturnMainError {
    param($Err)
    $ex = if ($Err -is [System.Management.Automation.ErrorRecord]) { $Err.Exception } else { $Err }
    return ($ex -is [System.OperationCanceledException] -and $ex.Message -eq 'USER_RETURN_MAIN')
}

function Test-IsExitAppError {
    param($Err)
    $ex = if ($Err -is [System.Management.Automation.ErrorRecord]) { $Err.Exception } else { $Err }
    return ($ex -is [System.OperationCanceledException] -and $ex.Message -eq 'USER_EXIT_APP')
}

function Test-IsWideConsoleChar {
    param([char]$Ch)
    $code = [int]$Ch
    return (
        ($code -ge 0x1100 -and $code -le 0x115F) -or
        ($code -ge 0x2E80 -and $code -le 0xA4CF) -or
        ($code -ge 0xAC00 -and $code -le 0xD7A3) -or
        ($code -ge 0xF900 -and $code -le 0xFAFF) -or
        ($code -ge 0xFE10 -and $code -le 0xFE6F) -or
        ($code -ge 0xFF00 -and $code -le 0xFF60) -or
        ($code -ge 0xFFE0 -and $code -le 0xFFE6)
    )
}

function Confirm-CtrlCAction {
    param([bool]$IsMainMenu = $false)
    Clear-PendingKeys
    Write-Host ''
    if ($IsMainMenu) {
        Write-Host '  [退出确认] 当前已在主菜单，是否退出程序？(Y=退出 / N=留在这里): ' -NoNewline -ForegroundColor Yellow
    } else {
        Write-Host '  [中断确认] 是否取消当前操作并返回主菜单？(Y=返回主菜单 / N=继续): ' -NoNewline -ForegroundColor Yellow
    }
    while ($true) {
        $ans = [Console]::ReadKey($true)
        $ch = [char]::ToUpperInvariant($ans.KeyChar)
        if ($ch -eq 'Y') {
            Write-Host 'Y' -ForegroundColor Red
            Clear-PendingKeys
            return $true
        } elseif ($ch -eq 'N') {
            Write-Host 'N（继续）' -ForegroundColor Green
            Clear-PendingKeys
            return $false
        }
    }
}

function Test-CanUseRawConsoleInput {
    if (-not $script:IsInteractiveConsole) { return $false }
    try { return (-not [Console]::IsInputRedirected) } catch { return $false }
}

function Read-SafeLine {
    param([string]$Prompt, [switch]$AtMainMenu)
    if (-not (Test-CanUseRawConsoleInput)) {
        $val = Read-Host $Prompt
        if ($null -eq $val) { return '' }
        return $val.Trim()
    }
    $displayPrompt = if ($Prompt -match '[:：]\s*$') { $Prompt } else { "${Prompt}: " }
    $sb = New-Object System.Text.StringBuilder
    Write-Host $displayPrompt -NoNewline
    while ($true) {
        $k = [Console]::ReadKey($true)
        $isCtrlC = (($k.Key -eq [ConsoleKey]::C) -and (($k.Modifiers -band [ConsoleModifiers]::Control) -ne 0)) -or ($k.KeyChar -eq [char]3)
        if ($isCtrlC) {
            if (Confirm-CtrlCAction -IsMainMenu $AtMainMenu.IsPresent) {
                if ($AtMainMenu.IsPresent) { throw (New-ExitAppException) }
                throw (New-ReturnMainException)
            }
            Write-Host ($displayPrompt + $sb.ToString()) -NoNewline
            continue
        }
        if ($k.Key -eq [ConsoleKey]::Enter) {
            Write-Host ''
            return $sb.ToString().Trim()
        }
        if ($k.Key -eq [ConsoleKey]::Backspace) {
            if ($sb.Length -gt 0) {
                $lastCh = $sb[$sb.Length - 1]
                [void]$sb.Remove($sb.Length - 1, 1)
                if (Test-IsWideConsoleChar $lastCh) { Write-Host "`b`b  `b`b" -NoNewline }
                else { Write-Host "`b `b" -NoNewline }
            }
            continue
        }
        if ($k.KeyChar -ge 32 -and ($k.Modifiers -band [ConsoleModifiers]::Control) -eq 0 -and ($k.Modifiers -band [ConsoleModifiers]::Alt) -eq 0) {
            [void]$sb.Append($k.KeyChar)
            Write-Host $k.KeyChar -NoNewline
        }
    }
}

function Wait-ReturnPrompt {
    param([string]$Prompt = '按回车返回主菜单')
    try {
        [void](Read-SafeLine $Prompt)
    } catch {
        if (Test-IsReturnMainError $_) { return }
        throw
    }
}

function Read-TextShared {
    param([string]$Path, [System.Text.Encoding]$Encoding = $null, [int]$Retries = 3)
    if (-not (Test-Path -LiteralPath $Path)) { return '' }
    if ($null -eq $Encoding) { $Encoding = $script:Utf8NoBom }
    for ($i = 1; $i -le $Retries; $i++) {
        $fs = $null; $sr = $null
        try {
            $fs = New-Object System.IO.FileStream($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, ([System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete))
            $sr = New-Object System.IO.StreamReader($fs, $Encoding, $true)
            return $sr.ReadToEnd()
        } catch {
            if ($i -lt $Retries) { Start-Sleep -Milliseconds 150 }
        } finally {
            if ($null -ne $sr) { $sr.Dispose() }
            elseif ($null -ne $fs) { $fs.Dispose() }
        }
    }
    return ''
}

function Save-Profile {
    param([string]$FileName, [int]$FmaxMHz, [int[]]$CO, [string]$Note)
    $obj = [ordered]@{
        schema_version = (Get-CoreSchemaVersion)
        timestamp      = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
        fmax_mhz       = $FmaxMHz
        core_count     = $CO.Count
        co             = $CO
        co_text        = (Format-CO $CO)
        note           = $Note
    }
    $json = $obj | ConvertTo-Json -Depth 3
    $ok = Write-AtomicSyncFile -Path (Join-Path $profileDir $FileName) -Content ($json + "`r`n") -WithBom $false -DurableFlush $true
    if (-not $ok) {
        Write-SyncLog "PROFILE_WARN: 写入 profile\$FileName 失败（可能被占用），跳过不影响主流程。" ([ConsoleColor]::Yellow)
    }
}

# --- 2. Authoritative Append-Only Journal (NO BOM, schema_version=1, in-memory cache) ---
function Invalidate-JournalCache {
    $script:JournalCache = $null
    $script:JournalIdSet = $null
}

function Read-JournalRecords {
    if ($null -ne $script:JournalCache) { return $script:JournalCache }
    $list = New-Object System.Collections.Generic.List[object]
    $seenIds = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)

    if (Test-Path -LiteralPath $JournalPath) {
        try {
            $lines = Get-Content -LiteralPath $JournalPath -Encoding UTF8 -ErrorAction Stop
            foreach ($ln in $lines) {
                $clean = $ln.TrimStart([char]0xFEFF)
                if ([string]::IsNullOrWhiteSpace($clean)) { continue }
                try {
                    $obj = $clean | ConvertFrom-Json
                    if ($null -eq $obj -or -not (Test-StructuralCO -CO $obj.co)) { continue }
                    $eidProp = $obj.PSObject.Properties['event_id']
                    $eid = if ($null -ne $eidProp -and $null -ne $eidProp.Value) { [string]$eidProp.Value } else { '' }
                    if ($eid -and -not $seenIds.Add($eid)) { continue }
                    $tsProp = $obj.PSObject.Properties['timestamp']
                    $stProp = $obj.PSObject.Properties['status']
                    $fmProp = $obj.PSObject.Properties['fmax_mhz']
                    $ntProp = $obj.PSObject.Properties['note']
                    $list.Add([pscustomobject]@{
                        event_id  = $eid
                        timestamp = if ($null -ne $tsProp) { [string]$tsProp.Value } else { '' }
                        status    = if ($null -ne $stProp) { [string]$stProp.Value } else { '' }
                        fmax_mhz  = if ($null -ne $fmProp) { [int]$fmProp.Value } else { 0 }
                        co        = (ConvertTo-IntArray $obj.co)
                        note      = if ($null -ne $ntProp) { [string]$ntProp.Value } else { '' }
                    })
                } catch {}
            }
        } catch {}
    }

    $script:JournalCache = $list.ToArray()
    $script:JournalIdSet = $seenIds
    return $script:JournalCache
}

function Import-LegacyCsvToJournalIfNeeded {
    $needImport = (-not (Test-Path -LiteralPath $JournalPath)) -or ((Get-Item -LiteralPath $JournalPath -ErrorAction SilentlyContinue).Length -eq 0)
    if (-not $needImport -or -not (Test-Path -LiteralPath $HistCsv)) { return }
    try {
        $rows = @(Import-Csv -LiteralPath $HistCsv -Encoding UTF8 -ErrorAction Stop)
        $sb = New-Object System.Text.StringBuilder
        $idx = 0
        foreach ($r in $rows) {
            $idx++
            if ([string]::IsNullOrWhiteSpace([string]$r.Status)) { continue }
            $fm = 0
            if (-not [int]::TryParse([string]$r.Fmax_MHz, [ref]$fm) -or $fm -le 0) { continue }
            # Read contiguous non-empty C0..C15 columns strictly (never coerce $null -> 0!)
            $coList = New-Object System.Collections.Generic.List[int]
            $badRow = $false
            for ($c = 0; $c -lt 16; $c++) {
                $prop = $r.PSObject.Properties["C$c"]
                if ($null -eq $prop) { break }
                $rawVal = $prop.Value
                if ([string]::IsNullOrWhiteSpace([string]$rawVal)) {
                    $badRow = $true; break
                }
                $iv = 0
                if (-not (Test-StrictIntValue ([string]$rawVal).Trim() ([ref]$iv))) {
                    $badRow = $true; break
                }
                [void]$coList.Add($iv)
            }
            if ($badRow -or $coList.Count -eq 0) { continue }
            $coArr = [int[]]$coList.ToArray()
            if (-not (Test-StructuralCO -CO $coArr)) { continue }
            $rec = [ordered]@{
                schema_version = (Get-CoreSchemaVersion)
                event_id       = "legacy_$idx"
                timestamp      = [string]$r.Timestamp
                status         = [string]$r.Status
                fmax_mhz       = $fm
                core_count     = $coArr.Count
                co             = $coArr
                note           = (Sanitize-CsvText ([string]$r.Note))
            }
            [void]$sb.AppendLine(($rec | ConvertTo-Json -Compress))
        }
        if ($sb.Length -gt 0) {
            [void](Write-AtomicSyncFile -Path $JournalPath -Content $sb.ToString() -WithBom $false -DurableFlush $true)
            Invalidate-JournalCache
        }
    } catch {}
}

function Sync-HistoryCsvFromJournal {
    param([switch]$Force)
    $records = @(Read-JournalRecords)
    if ($records.Count -eq 0) { return }

    # Dynamic core column count matching max core count in records (or current CPU)
    $colCount = [Math]::Max($script:CoreCount, 1)
    foreach ($rec in $records) {
        if ($rec.co.Count -gt $colCount) { $colCount = $rec.co.Count }
    }
    $headers = @('Timestamp','Status','Fmax_MHz') + (0..($colCount - 1) | ForEach-Object { "C$_" }) + @('Note')
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine(($headers -join ','))
    foreach ($rec in $records) {
        $coCells = for ($i = 0; $i -lt $colCount; $i++) {
            if ($i -lt $rec.co.Count) { [string]$rec.co[$i] } else { '' }
        }
        $noteSafe = Sanitize-CsvText $rec.note
        [void]$sb.AppendLine(('{0},{1},{2},{3},{4}' -f $rec.timestamp, $rec.status, $rec.fmax_mhz, ($coCells -join ','), $noteSafe))
    }
    $desired = $sb.ToString()

    # Skip unnecessary SSD rewrite at startup if CSV already matches byte-for-byte
    if (-not $Force -and (Test-Path -LiteralPath $HistCsv)) {
        try {
            $existing = [System.IO.File]::ReadAllText($HistCsv, $script:Utf8Bom)
            if ($existing -ceq $desired) { return }
        } catch {}
    }

    $ok = Write-AtomicSyncFile -Path $HistCsv -Content $desired -WithBom $true -DurableFlush $true
    if ($ok) {
        $script:CsvSyncWarned = $false
    } else {
        if (-not $script:CsvSyncWarned) {
            Write-SyncLog 'CSV_LOCKED: profile\history_profiles.csv 正被 Excel/WPS 占用，新记录已写入权威账本，关闭后将直接完全覆盖。' ([ConsoleColor]::Yellow)
            $script:CsvSyncWarned = $true
        }
    }
}

function Append-ProfileHistory {
    param([int]$FmaxMHz, [int[]]$CO, [string]$Status, [string]$Note, [string]$EventId = '')
    if (-not (Test-StructuralCO -CO $CO)) {
        Write-SyncLog ('HISTORY_SKIP_INVALID_CO: 拒绝写入非法 CO ' + ($CO -join ',')) ([ConsoleColor]::Red)
        return
    }
    if (-not $EventId) { $EventId = New-RunId }
    [void](Read-JournalRecords)
    if ($null -ne $script:JournalIdSet -and $script:JournalIdSet.Contains($EventId)) {
        Sync-HistoryCsvFromJournal
        return
    }
    $rec = [ordered]@{
        schema_version = (Get-CoreSchemaVersion)
        event_id       = $EventId
        timestamp      = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
        status         = $Status
        fmax_mhz       = $FmaxMHz
        core_count     = $CO.Count
        co             = (ConvertTo-IntArray $CO)
        note           = (Sanitize-CsvText $Note)
    }
    $line = ($rec | ConvertTo-Json -Compress) + "`r`n"
    $ok = Write-SyncFile -Path $JournalPath -Content $line -Append $true -AllowBom $false -DurableFlush $true
    if ($ok) {
        Invalidate-JournalCache
    } else {
        Write-SyncLog 'JOURNAL_WRITE_FAIL: 写入权威账本 log\events_journal.jsonl 失败，已暂存至备用日志。' ([ConsoleColor]::Red)
        [void](Write-SyncFile -Path $FallbackLog -Content ("JOURNAL_WRITE_FAIL " + $line) -Append $true -AllowBom $false -DurableFlush $false)
    }
    Sync-HistoryCsvFromJournal
}

function Get-AllHistoryRecords {
    Import-LegacyCsvToJournalIfNeeded
    return @(Read-JournalRecords)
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
        [int]$ProbeCore = -1,
        [bool]$DurableFlush = $true
    )
    $nowUtc = [datetime]::UtcNow
    $obj = [ordered]@{
        schema_version   = (Get-CoreSchemaVersion)
        run_id           = $RunId
        stage            = $Stage
        test_name        = $TestName
        fmax_mhz         = $FmaxMHz
        core_count       = $CO.Count
        co               = (ConvertTo-IntArray $CO)
        sig              = (Get-RelSignature $CO)
        orig_co          = if ($null -ne $OrigCO) { (ConvertTo-IntArray $OrigCO) } else { $null }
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
    [void](Write-AtomicSyncFile -Path $ActiveRunPath -Content (($obj | ConvertTo-Json -Depth 4) + "`r`n") -WithBom $false -DurableFlush $DurableFlush)
}

function Clear-ActiveRun {
    param([string]$RunId = '')
    if (-not (Test-Path -LiteralPath $ActiveRunPath)) { return }
    try {
        if ($RunId) {
            $d = Get-Content -LiteralPath $ActiveRunPath -Raw -Encoding UTF8 -ErrorAction SilentlyContinue | ConvertFrom-Json
            if ($d -and $d.run_id -and $d.run_id -ne $RunId) { return }
        }
        Remove-Item -LiteralPath $ActiveRunPath -Force -ErrorAction SilentlyContinue
    } catch {}
}

function Get-RebootEvidence {
    param([datetime]$StartUtc)
    $ev = [ordered]@{ HasKP41 = $false; HasBugCheck = $false; HasCleanShutdown = $false; EventTime = '' }
    if (-not $script:EventLogAvailable) { return [pscustomobject]$ev }
    try {
        # Server-side ID filtering avoids pulling thousands of unrelated System events
        $events = @(Get-WinEvent -FilterHashtable @{ LogName='System'; Id=@(41, 1001, 1074, 6006); StartTime=$StartUtc.ToLocalTime() } -ErrorAction SilentlyContinue |
            Sort-Object TimeCreated)
        foreach ($e in $events) {
            if ($e.ProviderName -eq 'Microsoft-Windows-Kernel-Power' -and $e.Id -eq 41) {
                $ev.HasKP41 = $true; $ev.EventTime = $e.TimeCreated.ToString('yyyy-MM-dd HH:mm:ss')
            } elseif ($e.ProviderName -eq 'Microsoft-Windows-WER-SystemErrorReporting' -and $e.Id -eq 1001) {
                $ev.HasBugCheck = $true; if (-not $ev.EventTime) { $ev.EventTime = $e.TimeCreated.ToString('yyyy-MM-dd HH:mm:ss') }
            } elseif (($e.Id -eq 1074 -and $e.ProviderName -eq 'User32') -or ($e.Id -eq 6006 -and $e.ProviderName -eq 'EventLog')) {
                $ev.HasCleanShutdown = $true; if (-not $ev.EventTime) { $ev.EventTime = $e.TimeCreated.ToString('yyyy-MM-dd HH:mm:ss') }
            }
        }
    } catch {}
    return [pscustomobject]$ev
}

function Move-ToCorruptArchive {
    param([string]$SrcPath)
    $suffix = '{0}_{1}' -f (Get-Date -Format 'yyyyMMdd_HHmmss'), [Guid]::NewGuid().ToString('N').Substring(0, 6)
    $dstPath = Join-Path $crashDir "corrupt_${suffix}.json"
    try {
        [System.IO.File]::Move($SrcPath, $dstPath)
        Write-SyncLog "SENTINEL_CORRUPT: 检测到损坏的哨兵文件，已归档至 $dstPath（未写入脏记录）" ([ConsoleColor]::Yellow)
        Write-CrashLog "CORRUPT_SENTINEL archived to $dstPath"
    } catch {
        Remove-Item -LiteralPath $SrcPath -Force -ErrorAction SilentlyContinue
        Write-SyncLog "SENTINEL_CORRUPT: 损坏哨兵文件已清理（归档失败）" ([ConsoleColor]::Yellow)
    }
}

function Resolve-PendingSentinels {
    Get-ChildItem -LiteralPath $logDir -Filter '*.tmp' -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
    Get-ChildItem -LiteralPath $logDir -Filter '*.swapbak' -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue

    if (Test-Path -LiteralPath $ActiveRunPath) {
        try {
            $raw = Get-Content -LiteralPath $ActiveRunPath -Raw -Encoding UTF8 -ErrorAction Stop
            $parsed = $raw.TrimStart([char]0xFEFF) | ConvertFrom-Json
            if ($null -eq $parsed -or [string]::IsNullOrWhiteSpace([string]$parsed.run_id)) { throw 'Missing run_id' }
            $pendingPath = Join-Path $crashDir ("pending_{0}.json" -f $parsed.run_id)
            if (Test-Path -LiteralPath $pendingPath) { Remove-Item -LiteralPath $pendingPath -Force -ErrorAction SilentlyContinue }
            [System.IO.File]::Move($ActiveRunPath, $pendingPath)
        } catch {
            Move-ToCorruptArchive $ActiveRunPath
        }
    }

    $pendingFiles = @(Get-ChildItem -LiteralPath $crashDir -Filter 'pending_*.json' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime)
    foreach ($pf in $pendingFiles) {
        $s = $null
        try {
            $raw = Get-Content -LiteralPath $pf.FullName -Raw -Encoding UTF8 -ErrorAction Stop
            $s = $raw.TrimStart([char]0xFEFF) | ConvertFrom-Json
            if ($null -eq $s -or [string]::IsNullOrWhiteSpace([string]$s.run_id)) { throw 'Invalid pending sentinel' }
        } catch {
            Move-ToCorruptArchive $pf.FullName
            continue
        }

        $runId = [string]$s.run_id
        $stage = [string]$s.stage
        $testName = [string]$s.test_name
        $fmax = [int]$s.fmax_mhz
        $coArr = if (Test-StructuralCO -CO $s.co) { ConvertTo-IntArray $s.co } else { $null }
        $startUtc = [datetime]::UtcNow.AddMinutes(-10)
        try { $startUtc = Parse-UtcRoundtrip ([string]$s.start_time_utc) } catch {}
        $upProp = $s.PSObject.Properties['start_uptime_sec']
        $startUp = if ($null -ne $upProp -and $null -ne $upProp.Value) { [double]$upProp.Value } else { -1 }

        $rebooted = Test-RebootBetweenSentinel -StartTimeUtc ([string]$s.start_time_utc) -BootTimeUtc ([string]$s.boot_time_utc) -NowUtc ([datetime]::UtcNow) -CurUptimeSec (Get-UptimeSeconds) -StartUptimeSec $startUp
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
                Write-Host "  [提示] 上次在「分核电压对齐」探测期间发生异常重启（未污染历史安全表）。下次对齐建议调高“其余核心临时负压值”（往 0 靠近，当前为 $park）。" -ForegroundColor Yellow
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
                    try {
                        $ans = (Read-SafeLine '  上次是硬冻屏/蓝屏吗？(Y=补记为硬冻屏失败，N=视为正常关机/重启)').ToUpperInvariant()
                        if ($ans -eq 'Y') { $recordAsFreeze = $true }
                    } catch {
                        if (-not (Test-IsReturnMainError $_)) { throw }
                        Write-SyncLog 'RECOVERY_SKIPPED_BY_USER: 已跳过本次异常重启补记，可在下次启动再确认。' ([ConsoleColor]::Yellow)
                    }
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
                Append-ProfileHistory -FmaxMHz $fmax -CO $coArr -Status $freezeStatus -Note $note -EventId ("freeze_" + $runId)
            } else {
                $msg = "${classification}: $testName | Fmax=${fmax}MHz | $coStr | 启动于 $($s.start_time_local)（未记为硬件冻屏）"
                Write-SyncLog $msg ([ConsoleColor]::Yellow)
                Write-CrashLog $msg $runId
            }
        }

        $archivePath = Join-Path $crashDir ("settled_{0}.json" -f $runId)
        try {
            if (Test-Path -LiteralPath $archivePath) { Remove-Item -LiteralPath $archivePath -Force -ErrorAction SilentlyContinue }
            [System.IO.File]::Move($pf.FullName, $archivePath)
        } catch {}
    }
}

# --- 4. Thin Wrappers around Pure Core Module Functions ---
function Get-RecommendedBaseline {
    param([int]$TargetFmax, [string]$TestName, [int]$StepVal = 2)
    return Get-RecommendedBaselineFromRecords -Records (Get-AllHistoryRecords) -TargetFmax $TargetFmax -ScreenTest $TestName -CoreCount $script:CoreCount -StepVal $StepVal -MinCO $script:MinCOBound
}

function Find-FreezeHazard {
    param([int]$TargetFmax, [int[]]$TargetCO)
    return Find-FreezeHazardFromRecords -Records (Get-AllHistoryRecords) -TargetFmax $TargetFmax -TargetCO $TargetCO
}

function Find-SafeFallbackCO {
    param([int]$TargetFmax, [int[]]$FreezeCO)
    return Find-SafeFallbackCOFromRecords -Records (Get-AllHistoryRecords) -TargetFmax $TargetFmax -FreezeCO $FreezeCO
}

function Confirm-FreezeRiskIfAny {
    param([int]$TargetFmax, [int[]]$TargetCO, [string]$StageLabel)
    $hazard = Find-FreezeHazard -TargetFmax $TargetFmax -TargetCO $TargetCO
    if ($null -eq $hazard) { return [int[]]$TargetCO }
    if (-not $script:IsInteractiveConsole) {
        Write-SyncLog ("FREEZE_RISK_WARN (NonInteractive): $StageLabel 目标 " + (Format-CO $TargetCO) + " 触发历史冻屏记录 $($hazard.status) " + (Format-CO $hazard.co)) ([ConsoleColor]::Yellow)
        return [int[]]$TargetCO
    }

    $freezeCO = [int[]]$hazard.co
    $safeCO = Find-SafeFallbackCO -TargetFmax $TargetFmax -FreezeCO $freezeCO
    $backoffCO = [int[]]@(for ($i = 0; $i -lt $freezeCO.Count; $i++) { [Math]::Min($script:MaxCOBound, $freezeCO[$i] + 2) })

    Write-Host ''
    Write-Host "================ [冻屏风险预警 · $StageLabel] ================" -ForegroundColor Red
    Write-Host ("  历史冻屏 : $(Format-StatusCn $hazard.status) @ $($hazard.timestamp) (目标频率 ${TargetFmax} MHz)") -ForegroundColor Red
    Write-Host ('  冻屏参数 : ' + (Format-CO $freezeCO)) -ForegroundColor Red
    Write-Host ('  本次目标 : ' + (Format-CO $TargetCO)) -ForegroundColor Yellow
    if ($null -ne $safeCO) { Write-Host ('  推荐安全 : ' + (Format-CO $safeCO)) -ForegroundColor Green }
    Write-Host ('  冻屏 +2  : ' + (Format-CO $backoffCO)) -ForegroundColor Cyan
    Write-Host '--------------------------------------------------------------'
    if ($null -ne $safeCO) { Write-Host '  [1] 回调到推荐安全值并继续（默认）' }
    Write-Host '  [2] 回调到冻屏值 +2 并继续'
    Write-Host '  [3] 忽略预警，仍按本次目标开跑'
    Write-Host '  [0] 取消返回主菜单'

    while ($true) {
        $defTip = if ($null -ne $safeCO) { '1' } else { '2' }
        $pick = Read-SafeLine "请选择 [0-3，回车=$defTip]"
        if ($pick -eq '') { $pick = $defTip }
        if ($pick -eq '0') { return $null }
        if ($pick -eq '1' -and $null -ne $safeCO) { return [int[]]$safeCO }
        if ($pick -eq '2') { return [int[]]$backoffCO }
        if ($pick -eq '3') { return [int[]]$TargetCO }
        Write-Host '  无效选项，请重新输入。' -ForegroundColor Red
    }
}

# --- 5. SMU Adapter Layer (Single-CCD Dynamic CoreSlots) ---
function To-Signed32 { param([uint32]$U) if ($U -ge 2147483648) { return [int]([int64]$U - 4294967296) }; return [int]$U }

function Invoke-WithRetry {
    param([string]$Label, [scriptblock]$Action, [int]$MaxRetries = 3, [int]$DelaySec = 1)
    for ($attempt = 1; $attempt -le $MaxRetries; $attempt++) {
        $res = & $Action $attempt
        if ($res.Ok) { return $res.Value }
        Write-SyncLog ("${Label}_RETRY attempt=$attempt detail=$($res.Detail)") ([ConsoleColor]::Yellow)
        if ($attempt -lt $MaxRetries) { Start-Sleep -Seconds $DelaySec }
    }
    Write-SyncLog ("${Label}_FATAL: 连续 $MaxRetries 次校验失败，安全中止。") ([ConsoleColor]::Red)
    throw "$Label verification failed after $MaxRetries retries"
}

function Read-AllCO {
    param($Cpu)
    $list = New-Object System.Collections.Generic.List[int]
    foreach ($slot in $script:CoreSlots) {
        $raw = $Cpu.GetPsmMarginSingleCore([uint32]$slot, [uint32]0, [uint32]0)
        if ($null -eq $raw) { throw "SMU 读取物理核槽位 $slot CO 失败（返回 null）" }
        [void]$list.Add((To-Signed32 ([uint32]$raw)))
    }
    return [int[]]$list.ToArray()
}

function Set-AllCOVerified {
    param($Cpu, [int[]]$Target, [int]$MaxRetries = 3, [bool]$SilentLog = $false)
    if (-not (Test-TuningCO -CO $Target -ExpectedCount $script:CoreCount -MinCO $script:MinCOBound -MaxCO $script:MaxCOBound)) {
        throw ('拒绝写入非法或越界 CO: ' + ($Target -join ','))
    }
    if (-not $SilentLog) { Write-SyncLog ('SMU_WRITE_ATTEMPT -> ' + (Format-CO $Target)) ([ConsoleColor]::DarkCyan) }
    $verified = Invoke-WithRetry -Label 'SMU_CO' -MaxRetries $MaxRetries -Action {
        param($attempt)
        $writeOk = $true
        for ($i = 0; $i -lt $script:CoreCount; $i++) {
            $slot = [uint32]$script:CoreSlots[$i]
            if (-not $Cpu.SetPsmMarginSingleCore($slot, [uint32]0, [uint32]0, $Target[$i])) {
                $writeOk = $false
                Write-SyncLog ("SMU_WRITE_ERR attempt=$attempt C$i(slot=$slot) target=$($Target[$i])") ([ConsoleColor]::Red)
            }
        }
        Start-Sleep -Milliseconds 250
        $rb = Read-AllCO $Cpu
        $match = $true
        for ($i = 0; $i -lt $script:CoreCount; $i++) {
            if ($rb[$i] -ne $Target[$i]) { $match = $false; break }
        }
        return [pscustomobject]@{ Ok = ($writeOk -and $match); Value = $rb; Detail = ('got=' + (Format-CO $rb)) }
    }
    if (-not $SilentLog) {
        Write-SyncLog ('SMU_WRITE_OK (verified) -> ' + (Format-CO $verified)) ([ConsoleColor]::Green)
        Save-Profile -FileName 'last_applied.json' -FmaxMHz ($Cpu.GetFMax()) -CO $verified -Note '最近一次写入 CPU 的参数'
    }
    return [int[]]$verified
}

function Restore-FMaxToBefore {
    param($Cpu, [uint32]$BeforeMHz, [int]$MaxRetries = 3)
    try {
        $cur = [uint32]$Cpu.GetFMax()
        if ($cur -eq $BeforeMHz) {
            return [pscustomobject]@{ Ok = $true; ActualMHz = [int]$cur }
        }
    } catch {}
    $lastActual = -1
    for ($i = 1; $i -le $MaxRetries; $i++) {
        try {
            $ok = $Cpu.SetFMax($BeforeMHz)
            Start-Sleep -Milliseconds 300
            $rb = [uint32]$Cpu.GetFMax()
            $lastActual = [int]$rb
            if ($ok -and $rb -eq $BeforeMHz) {
                Write-SyncLog "SMU_FMAX_ROLLBACK_OK -> ${rb}MHz" ([ConsoleColor]::Yellow)
                return [pscustomobject]@{ Ok = $true; ActualMHz = [int]$rb }
            }
            Write-SyncLog "SMU_FMAX_ROLLBACK_RETRY attempt=$i detail=ok=$ok readback=${rb}MHz target=${BeforeMHz}MHz" ([ConsoleColor]::Yellow)
        } catch {
            Write-SyncLog ("SMU_FMAX_ROLLBACK_ERR attempt=$i detail=" + $_.Exception.Message) ([ConsoleColor]::Red)
        }
        if ($i -lt $MaxRetries) { Start-Sleep -Milliseconds 500 }
    }
    Write-SyncLog "SMU_FMAX_ROLLBACK_FAIL: 未能回退至 ${BeforeMHz}MHz（当前读回 ${lastActual}MHz）。" ([ConsoleColor]::Red)
    return [pscustomobject]@{ Ok = $false; ActualMHz = $lastActual }
}

function Get-HardwareFingerprint {
    param($Cpu)
    $smuVer = ''
    try { $smuVer = ('0x{0:X}' -f [uint32]$Cpu.GetSmuVersion()) } catch {}
    $biosVer = ''
    try {
        $bios = Get-CimInstance -ClassName Win32_BIOS -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($bios -and $bios.SMBIOSBIOSVersion) { $biosVer = ([string]$bios.SMBIOSBIOSVersion).Trim() }
    } catch {}
    return [ordered]@{
        cpu_name     = ([string]$Cpu.info.cpuName).Trim()
        core_count   = [int]$script:CoreCount
        smu_version  = $smuVer
        bios_version = $biosVer
    }
}

function Load-HardwareCaps {
    param($Cpu, [int]$CurrentFmax)
    $script:DetectedMinFmaxMHz = 0
    $script:DetectedMaxFmaxMHz = 0
    $script:HwFingerprint = Get-HardwareFingerprint -Cpu $Cpu
    if (-not (Test-Path -LiteralPath $HwCapsPath)) { return }
    try {
        $raw = Get-Content -LiteralPath $HwCapsPath -Raw -Encoding UTF8 -ErrorAction Stop
        $d = $raw.TrimStart([char]0xFEFF) | ConvertFrom-Json
        if ([string]$d.cpu_name -ne $script:HwFingerprint.cpu_name -or
            [int]$d.core_count -ne $script:HwFingerprint.core_count -or
            [string]$d.smu_version -ne $script:HwFingerprint.smu_version -or
            [string]$d.bios_version -ne $script:HwFingerprint.bios_version) {
            Write-SyncLog 'HW_CAPS_INVALIDATED: 检测到 CPU/SMU/BIOS 变更，已忽略旧的 Fmax 上下限缓存。' ([ConsoleColor]::Yellow)
            return
        }
        $dirty = $false
        $cachedMin = 0
        $cachedMax = 0
        if ($null -ne $d.min_fmax_mhz -and [int]$d.min_fmax_mhz -ge $script:HardMinFmaxMHz -and [int]$d.min_fmax_mhz -le $script:HardMaxFmaxMHz) {
            $cachedMin = [int]$d.min_fmax_mhz
        }
        if ($null -ne $d.max_fmax_mhz -and [int]$d.max_fmax_mhz -ge $script:HardMinFmaxMHz -and [int]$d.max_fmax_mhz -le $script:HardMaxFmaxMHz) {
            $cachedMax = [int]$d.max_fmax_mhz
        }
        if ($cachedMax -gt 0 -and $CurrentFmax -gt $cachedMax) {
            Write-SyncLog "HW_CAPS_STALE_MAX: 当前 Fmax=${CurrentFmax}MHz 高于缓存上限 ${cachedMax}MHz，已清除旧上限。" ([ConsoleColor]::Yellow)
            $cachedMax = 0
            $dirty = $true
        }
        if ($cachedMin -gt 0 -and $CurrentFmax -gt 0 -and $CurrentFmax -lt $cachedMin) {
            Write-SyncLog "HW_CAPS_STALE_MIN: 当前 Fmax=${CurrentFmax}MHz 低于缓存下限 ${cachedMin}MHz，已清除旧下限。" ([ConsoleColor]::Yellow)
            $cachedMin = 0
            $dirty = $true
        }
        if ($cachedMin -gt 0 -and $cachedMax -gt 0 -and $cachedMin -gt $cachedMax) {
            $cachedMin = 0; $cachedMax = 0; $dirty = $true
        }
        $script:DetectedMinFmaxMHz = $cachedMin
        $script:DetectedMaxFmaxMHz = $cachedMax
        if ($dirty) { Save-HardwareCaps }
    } catch {
        Write-SyncLog ('HW_CAPS_READ_WARN: 无法读取 hardware_caps.json，已忽略（' + $_.Exception.Message + '）。') ([ConsoleColor]::Yellow)
    }
}

function Save-HardwareCaps {
    if ($null -eq $script:HwFingerprint) { return }
    $obj = [ordered]@{
        schema_version = (Get-CoreSchemaVersion)
        cpu_name       = $script:HwFingerprint.cpu_name
        core_count     = $script:HwFingerprint.core_count
        smu_version    = $script:HwFingerprint.smu_version
        bios_version   = $script:HwFingerprint.bios_version
        min_fmax_mhz   = if ($script:DetectedMinFmaxMHz -gt 0) { $script:DetectedMinFmaxMHz } else { $null }
        max_fmax_mhz   = if ($script:DetectedMaxFmaxMHz -gt 0) { $script:DetectedMaxFmaxMHz } else { $null }
        updated_at     = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
    }
    $json = $obj | ConvertTo-Json -Depth 4
    [void](Write-AtomicSyncFile -Path $HwCapsPath -Content $json -WithBom $false -DurableFlush $true)
}

function Reset-HardwareCaps {
    $script:DetectedMinFmaxMHz = 0
    $script:DetectedMaxFmaxMHz = 0
    if (Test-Path -LiteralPath $HwCapsPath) {
        try { Remove-Item -LiteralPath $HwCapsPath -Force -ErrorAction SilentlyContinue } catch {}
    }
    Write-SyncLog 'HW_CAPS_RESET: 用户已手动清除 Fmax 上下限记录。' ([ConsoleColor]::DarkCyan)
}

function Set-FMaxVerified {
    param($Cpu, [uint32]$TargetMHz, [int]$MaxRetries = 3)
    $script:LastFmaxErrorWasClamp = $false
    if ($script:DetectedMaxFmaxMHz -gt 0 -and $TargetMHz -gt [uint32]$script:DetectedMaxFmaxMHz) {
        $script:LastFmaxErrorWasClamp = $true
        throw "当前处理器可设定的 Fmax 最大值为 $($script:DetectedMaxFmaxMHz) MHz，填入的值 $TargetMHz MHz 非法。"
    }
    if ($script:DetectedMinFmaxMHz -gt 0 -and $TargetMHz -lt [uint32]$script:DetectedMinFmaxMHz) {
        $script:LastFmaxErrorWasClamp = $true
        throw "当前处理器可设定的 Fmax 最小值为 $($script:DetectedMinFmaxMHz) MHz，填入的值 $TargetMHz MHz 非法。"
    }
    if ($TargetMHz -lt $script:HardMinFmaxMHz -or $TargetMHz -gt $script:HardMaxFmaxMHz) {
        throw "目标频率 $TargetMHz MHz 超出合理范围（$($script:HardMinFmaxMHz)~$($script:HardMaxFmaxMHz) MHz），请检查是否输错。"
    }

    $before = [uint32]$Cpu.GetFMax()
    if ($TargetMHz -eq $before) { return [int]$before }
    Write-SyncLog "SMU_FMAX_ATTEMPT -> before=${before}MHz target=${TargetMHz}MHz" ([ConsoleColor]::DarkCyan)

    $verified = $false
    $verifiedVal = 0
    $clamped = $false
    $clampedTo = 0
    $prevClampRb = -1
    $caughtErr = $null

    try {
        for ($attempt = 1; $attempt -le $MaxRetries; $attempt++) {
            $ok = $Cpu.SetFMax($TargetMHz)
            Start-Sleep -Milliseconds 300
            $rb = [uint32]$Cpu.GetFMax()
            if ($ok -and $rb -eq $TargetMHz) {
                $verified = $true
                $verifiedVal = [int]$rb
                break
            }
            Write-SyncLog "SMU_FMAX_RETRY attempt=$attempt detail=ok=$ok readback=${rb}MHz" ([ConsoleColor]::Yellow)
            if ($ok -and $rb -gt 0 -and $rb -ne $TargetMHz) {
                if ($prevClampRb -eq [int]$rb) {
                    $clamped = $true
                    $clampedTo = [int]$rb
                    break
                }
                $prevClampRb = [int]$rb
            } else {
                $prevClampRb = -1
            }
            if ($attempt -lt $MaxRetries) { Start-Sleep -Seconds 1 }
        }
    } catch {
        $caughtErr = $_.Exception.Message
    }

    if ($verified) {
        Write-SyncLog "SMU_FMAX_OK (verified) -> ${verifiedVal}MHz" ([ConsoleColor]::Green)
        Save-Profile -FileName 'last_applied.json' -FmaxMHz $verifiedVal -CO (Read-AllCO $Cpu) -Note '最近一次调整目标频率时的参数'
        return $verifiedVal
    }

    $rbRes = Restore-FMaxToBefore -Cpu $Cpu -BeforeMHz $before
    $rollbackNote = if ($rbRes.Ok) {
        "已自动回退到原频率 ${before} MHz。"
    } else {
        "尝试回退到原频率 ${before} MHz 失败（当前读回 $($rbRes.ActualMHz) MHz），请手动检查。"
    }

    if ($clamped) {
        $script:LastFmaxErrorWasClamp = $true
        if ($clampedTo -lt [int]$TargetMHz) {
            $script:DetectedMaxFmaxMHz = $clampedTo
            Save-HardwareCaps
            $msg = "当前处理器可设定的 Fmax 最大值为 ${clampedTo} MHz，填入的值 ${TargetMHz} MHz 非法，$rollbackNote"
        } else {
            $script:DetectedMinFmaxMHz = $clampedTo
            Save-HardwareCaps
            $msg = "当前处理器可设定的 Fmax 最小值为 ${clampedTo} MHz，填入的值 ${TargetMHz} MHz 非法，$rollbackNote"
        }
        Write-SyncLog "SMU_FMAX_CLAMPED: $msg" ([ConsoleColor]::Red)
        throw $msg
    }

    if ($null -ne $caughtErr) {
        $msg = "设置 Fmax=${TargetMHz}MHz 时出错（$caughtErr），$rollbackNote"
    } else {
        $msg = "设置 Fmax=${TargetMHz}MHz 连续 $MaxRetries 次校验失败，$rollbackNote"
    }
    Write-SyncLog "SMU_FMAX_FATAL: $msg" ([ConsoleColor]::Red)
    throw $msg
}

function Measure-SteadyVid {
    param($Cpu, [int]$Samples = 7, [int]$IntervalMs = 200)
    Start-Sleep -Milliseconds 450
    $vals = New-Object System.Collections.Generic.List[double]
    for ($k = 0; $k -lt $Samples; $k++) {
        [void]$Cpu.RefreshPowerTable()
        $v = [double]$Cpu.powerTable.VDDCR_VDD_VID
        if ($v -gt 0.5 -and $v -lt 1.7) { [void]$vals.Add($v) }
        Start-Sleep -Milliseconds $IntervalMs
    }
    if ($vals.Count -eq 0) { throw '无法从 SMU PowerTable 读取有效 VDDCR_VDD_VID' }
    $sorted = @($vals | Sort-Object)
    if ($sorted.Count -ge 5) { $sorted = $sorted[1..($sorted.Count - 2)] }
    return ($sorted | Measure-Object -Average).Average
}

function Get-WheaCount {
    param([datetime]$Since)
    if (-not $script:EventLogAvailable) { return $null }
    try {
        $ev = Get-WinEvent -FilterHashtable @{ LogName='System'; ProviderName='Microsoft-Windows-WHEA-Logger'; StartTime=$Since } -ErrorAction SilentlyContinue
        if ($null -eq $ev) { return 0 }
        return @($ev).Count
    } catch { return $null }
}

function Stop-ProcessTreeSafe {
    param($Proc)
    if ($null -eq $Proc) { return }
    try { if ($Proc.HasExited) { return } } catch { return }
    try {
        & taskkill.exe /F /T /PID $Proc.Id 2>&1 | Out-Null
    } catch {}
    Start-Sleep -Milliseconds 200
    try {
        if (-not $Proc.HasExited) { $Proc.Kill() }
    } catch {}
}

function Get-SteadyMemConfig {
    # ~5% of physical RAM, clamped between 256 MiB and 1536 MiB total
    $totalMb = 16384
    try {
        $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
        $totalMb = [int]([double]$os.TotalVisibleMemorySize / 1024.0)
    } catch {}
    $targetTotalMb = [int][Math]::Max(256, [Math]::Min(1536, [Math]::Floor($totalMb * 0.05)))
    $threads = [Math]::Max(1, $script:CoreCount)
    $perThreadMb = [Math]::Max(32, [int][Math]::Floor($targetTotalMb / $threads))
    return [pscustomobject]@{ Threads = $threads; MbPerThread = $perThreadMb; TotalMb = ($threads * $perThreadMb) }
}

# --- 6. Interactive Abort Guard ---
function Set-CtrlCIntercept {
    param([bool]$Enable, [switch]$Force)
    if (-not (Test-CanUseRawConsoleInput)) { return }
    if (-not $Enable -and $script:GlobalCtrlCIntercept -and -not $Force) { return }
    try { [Console]::TreatControlCAsInput = $Enable } catch {}
}

function Clear-PendingKeys {
    if (-not (Test-CanUseRawConsoleInput)) { return }
    try { while ([Console]::KeyAvailable) { [void][Console]::ReadKey($true) } } catch {}
}

function Test-UserAbortRequested {
    param([string]$StageLabel)
    if (-not (Test-CanUseRawConsoleInput)) { return $false }
    try {
        while ([Console]::KeyAvailable) {
            $k = [Console]::ReadKey($true)
            $isCtrlC = (($k.Key -eq [ConsoleKey]::C) -and (($k.Modifiers -band [ConsoleModifiers]::Control) -ne 0)) -or ($k.KeyChar -eq [char]3)
            $isQ     = ($k.Key -eq [ConsoleKey]::Q) -and (($k.Modifiers -band ([ConsoleModifiers]::Control -bor [ConsoleModifiers]::Alt)) -eq 0)
            if ($isCtrlC -or $isQ) {
                Clear-PendingKeys
                Write-Host ''
                Write-Host "  [中断确认] 是否停止「$StageLabel」并返回主菜单？(Y/N): " -NoNewline -ForegroundColor Yellow
                while ($true) {
                    $ans = [Console]::ReadKey($true)
                    $ch = [char]::ToUpperInvariant($ans.KeyChar)
                    if ($ch -eq 'Y') {
                        Write-Host 'Y' -ForegroundColor Red
                        return $true
                    } elseif ($ch -eq 'N') {
                        Write-Host 'N（继续）' -ForegroundColor Green
                        Clear-PendingKeys
                        return $false
                    }
                }
            }
        }
    } catch {}
    return $false
}

# --- 7. Automatic Per-Core VID Voltage Alignment (Dynamic Single-CCD Cores) ---
function Invoke-AutoVidAlign {
    param($Cpu, [int]$AlignBaseWorstCO = -20, [int]$AlignParkCO = -35)
    $curFmax = $Cpu.GetFMax()
    $origCO  = Read-AllCO $Cpu
    $runId   = New-RunId
    $alignCommitted = $false
    $userAborted = $false
    $memCfg = Get-SteadyMemConfig
    $parkFloor = [Math]::Max($script:MinCOBound, $AlignParkCO)

    # Everything including warmup is inside try..finally so origCO is ALWAYS restored on Ctrl+C/error
    try {
        [void][PowerKeepAwake]::SetThreadExecutionState([PowerKeepAwake]::ES_CONTINUOUS -bor [PowerKeepAwake]::ES_SYSTEM_REQUIRED)
        Set-CtrlCIntercept $true
        Clear-PendingKeys
        Set-ActiveRun -RunId $runId -Stage 'ALIGN' -TestName 'ALIGN' -FmaxMHz $curFmax -CO $origCO -OrigCO $origCO -ParkCO $AlignParkCO -ProbeCore -1 -DurableFlush $true

        Write-SyncLog "ALIGN_START Cores=$($script:CoreCount) Fmax=${curFmax}MHz BaseWorstCO=$AlignBaseWorstCO SafeParkCO=$AlignParkCO MemLoad=$($memCfg.TotalMb)MB" ([ConsoleColor]::Cyan)
        Write-Host "  正在启动内置 $($memCfg.TotalMb)MB 恒定内存负载（纯内存读写，按 Ctrl+C/Q 可中止并还原 CO）..." -ForegroundColor DarkGray

        if (-not [SteadyMemLoader]::Start($memCfg.Threads, $memCfg.MbPerThread)) {
            throw '无法分配对齐测试所需的内存负载'
        }
        # Interruptible 4s warmup
        for ($w = 0; $w -lt 8; $w++) {
            if (Test-UserAbortRequested '分核电压对齐') { $userAborted = $true; return $null }
            Start-Sleep -Milliseconds 500
        }

        Write-Host "  [1/3] 探测 $($script:CoreCount) 核原始体质（寻找 VID 最高的最差核）..." -ForegroundColor Cyan
        $rawVids = @(0.0) * $script:CoreCount
        for ($c = 0; $c -lt $script:CoreCount; $c++) {
            if (Test-UserAbortRequested '分核电压对齐') { $userAborted = $true; return $null }
            $probe = [int[]]@(for ($i = 0; $i -lt $script:CoreCount; $i++) { if ($i -eq $c) { 0 } else { $AlignParkCO } })
            Set-ActiveRun -RunId $runId -Stage 'ALIGN' -TestName 'ALIGN' -FmaxMHz $curFmax -CO $probe -OrigCO $origCO -ParkCO $AlignParkCO -ProbeCore $c -DurableFlush $false
            [void](Set-AllCOVerified $Cpu $probe 3 $true)
            $v = Measure-SteadyVid $Cpu 9 200
            $rawVids[$c] = $v
            Write-Host ("        C{0} (CO=0): VID = {1} V" -f $c, (Format-InvariantDouble $v 4))
        }

        $worstCore = 0
        for ($c = 1; $c -lt $script:CoreCount; $c++) {
            if ($rawVids[$c] -gt $rawVids[$worstCore]) { $worstCore = $c }
        }
        Write-SyncLog ("ALIGN_WORST_CORE -> C{0} (Raw VID={1}V)" -f $worstCore, (Format-InvariantDouble $rawVids[$worstCore] 4)) ([ConsoleColor]::Yellow)

        if (Test-UserAbortRequested '分核电压对齐') { $userAborted = $true; return $null }
        Write-Host ("  [2/3] 锁定最差核 C$worstCore = $AlignBaseWorstCO，读取基准电压 V_ref...") -ForegroundColor Cyan
        $refProbe = [int[]]@(for ($i = 0; $i -lt $script:CoreCount; $i++) { if ($i -eq $worstCore) { $AlignBaseWorstCO } else { $AlignParkCO } })
        Set-ActiveRun -RunId $runId -Stage 'ALIGN' -TestName 'ALIGN' -FmaxMHz $curFmax -CO $refProbe -OrigCO $origCO -ParkCO $AlignParkCO -ProbeCore $worstCore -DurableFlush $false
        [void](Set-AllCOVerified $Cpu $refProbe 3 $true)
        $vRef = Measure-SteadyVid $Cpu 9 200
        $vRefStr = Format-InvariantDouble $vRef 4
        Write-SyncLog "ALIGN_VREF -> C$worstCore @ $AlignBaseWorstCO : V_ref = $vRefStr V" ([ConsoleColor]::Green)

        Write-Host "  [3/3] 逐核二分对齐至 V_ref = $vRefStr V（目标误差 <= 1.5 mV）..." -ForegroundColor Cyan
        $alignedCO = @(0) * $script:CoreCount
        $alignedCO[$worstCore] = $AlignBaseWorstCO

        for ($c = 0; $c -lt $script:CoreCount; $c++) {
            if ($c -eq $worstCore) { continue }
            $lo = $parkFloor
            $hi = $script:MaxCOBound
            $bestCO = $AlignBaseWorstCO
            $bestVid = 0.0
            $bestDiff = 99.0

            while ($lo -le $hi) {
                if (Test-UserAbortRequested '分核电压对齐') { $userAborted = $true; return $null }
                $mid = [int][Math]::Floor(($lo + $hi) / 2)
                # Respect user's safe parkCO when searching shallower values; only lower if mid itself approaches parkCO
                $safePark = [Math]::Max($parkFloor, [Math]::Min($AlignParkCO, $mid - 4))
                $probe = [int[]]@(for ($i = 0; $i -lt $script:CoreCount; $i++) { if ($i -eq $c) { $mid } else { $safePark } })
                Set-ActiveRun -RunId $runId -Stage 'ALIGN' -TestName 'ALIGN' -FmaxMHz $curFmax -CO $probe -OrigCO $origCO -ParkCO $safePark -ProbeCore $c -DurableFlush $false
                [void](Set-AllCOVerified $Cpu $probe 3 $true)
                $v = Measure-SteadyVid $Cpu 6 180
                $diff = [Math]::Abs($v - $vRef)

                if ($diff -lt $bestDiff) {
                    $bestDiff = $diff; $bestCO = $mid; $bestVid = $v
                }
                if ($diff -le 0.0015) { break }
                if ($v -gt $vRef) { $hi = $mid - 1 } else { $lo = $mid + 1 }
            }

            $alignedCO[$c] = $bestCO
            $deltaMv = ($bestVid - $vRef) * 1000.0
            $color = if ([Math]::Abs($deltaMv) -gt 3.0) { [ConsoleColor]::Yellow } else { [ConsoleColor]::Green }
            $warnTxt = if ([Math]::Abs($deltaMv) -gt 3.0) { ' [偏大，建议人工复核]' } else { '' }
            Write-Host ("        C{0} -> CO={1,3} | VID={2} V (误差 {3} mV){4}" -f $c, $bestCO, (Format-InvariantDouble $bestVid 4), (Format-InvariantDouble $deltaMv 1 -Signed), $warnTxt) -ForegroundColor $color
        }

        [SteadyMemLoader]::Stop()
        Start-Sleep -Milliseconds 500

        $finalCO = Set-AllCOVerified $Cpu ([int[]]$alignedCO) 3 $false
        $alignCommitted = $true
        Save-Profile -FileName 'aligned_base.json' -FmaxMHz $curFmax -CO $finalCO -Note "以最差核 C${worstCore}=${AlignBaseWorstCO} 为基准对齐（基准电压 ${vRefStr}V）"
        Append-ProfileHistory -FmaxMHz $curFmax -CO $finalCO -Status 'ALIGNED_BASE' -Note "最差核 C${worstCore}，基准电压 ${vRefStr}V"
        Write-SyncLog ('ALIGN_DONE -> ' + (Format-CO $finalCO) + ' (已存至 profile\aligned_base.json)') ([ConsoleColor]::Green)
        return [int[]]$finalCO
    } finally {
        Set-CtrlCIntercept $false
        [SteadyMemLoader]::Stop()
        if (-not $alignCommitted) {
            $tag = if ($userAborted) { 'ALIGN_ABORTED: 用户主动中止' } else { 'ALIGN_RESTORE: 对齐未完成' }
            Write-SyncLog ("${tag}，正在还原对齐前 CO -> " + (Format-CO $origCO)) ([ConsoleColor]::Yellow)
            try { [void](Set-AllCOVerified $Cpu $origCO 3 $false) } catch {}
        }
        Clear-ActiveRun $runId
        [void][PowerKeepAwake]::SetThreadExecutionState([PowerKeepAwake]::ES_CONTINUOUS)
    }
}

# --- 8. Phase 1 Runner: y-cruncher Screening (Incremental Tail Read + Anchored Error Detection) ---
function Run-YcScreen {
    param([int]$Round, [int]$FmaxMHz, [int[]]$CO, [string]$TestName, [int]$TargetIters, [int]$HeartbeatSec)
    $runId      = New-RunId
    $stamp      = Get-Date -Format 'yyyyMMdd_HHmmss'
    $outFile    = Join-Path $ycLogDir "${stamp}_${TestName}_r${Round}.txt"
    $errFile    = Join-Path $ycLogDir "${stamp}_${TestName}_r${Round}.err.txt"
    $iterSec    = 120
    $ycTotalSec = ($TargetIters * $iterSec) + 60
    $hardMaxSec = ($TargetIters * $iterSec) + 240

    $start = Get-Date
    $proc = $null
    $lastOffset = [long]0
    $accumulated = New-Object System.Text.StringBuilder
    $lastChange = Get-Date
    $killReason = $null
    $reachedTarget = $false
    $userAborted = $false
    $tick = 0
    $lastIterDone = 0

    Set-CtrlCIntercept $true
    Clear-PendingKeys
    Set-ActiveRun -RunId $runId -Stage 'PHASE1' -TestName $TestName -FmaxMHz $FmaxMHz -CO $CO -Round $Round -YcLog $outFile -DurableFlush $true
    Write-SyncLog ("PHASE1_START Round=$Round Test=$TestName Fmax=${FmaxMHz}MHz TargetIters=$TargetIters (excl. Iter0, ${iterSec}s/iter) Heartbeat=${HeartbeatSec}s | " + (Format-CO $CO)) ([ConsoleColor]::Cyan)

    try {
        $argsStr = "pause:-2 skip-warnings stress -D:$iterSec -TL:$ycTotalSec $TestName"
        $proc = Start-Process -FilePath $YcExe -ArgumentList $argsStr -WorkingDirectory (Split-Path $YcExe) `
            -RedirectStandardOutput $outFile -RedirectStandardError $errFile -PassThru -WindowStyle Hidden

        while (-not $proc.HasExited) {
            Start-Sleep -Seconds 2
            $tick++
            $promptBefore = Get-Date
            if (Test-UserAbortRequested "测试 $TestName") {
                $userAborted = $true
                $killReason = 'USER_ABORTED'
                Stop-ProcessTreeSafe $proc
                break
            }
            $promptElapsed = ((Get-Date) - $promptBefore).TotalSeconds
            if ($promptElapsed -gt 1) { $lastChange = $lastChange.AddSeconds($promptElapsed) }

            $now = Get-Date
            $elapsed = [int]($now - $start).TotalSeconds
            $newData = $false
            if (Test-Path -LiteralPath $outFile) {
                $sz = (Get-Item -LiteralPath $outFile -ErrorAction SilentlyContinue).Length
                if ($sz -gt $lastOffset) {
                    $fs = $null
                    try {
                        $fs = New-Object System.IO.FileStream($outFile, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
                        [void]$fs.Seek($lastOffset, [System.IO.SeekOrigin]::Begin)
                        $toRead = [int]($sz - $lastOffset)
                        $buf = New-Object byte[] $toRead
                        $read = $fs.Read($buf, 0, $toRead)
                        if ($read -gt 0) {
                            [void]$accumulated.Append($script:Utf8NoBom.GetString($buf, 0, $read))
                            $lastOffset += $read
                            $lastChange = $now
                            $newData = $true
                        }
                    } catch {} finally {
                        if ($null -ne $fs) { $fs.Dispose() }
                    }
                }
            }

            $stale = [int]($now - $lastChange).TotalSeconds
            $fullTxt = if ($newData) { $accumulated.ToString() } else { '' }
            $iterDone = if ($newData) { Get-CompletedIterCount -Text $fullTxt -TestName $TestName } else { $lastIterDone }
            if ($newData) {
                $lastIterDone = $iterDone
                $liveErrs = @(Find-YcStressErrors -Text $fullTxt)
                if ($liveErrs.Count -gt 0) {
                    $killReason = 'YC_ERROR_DETECTED'
                    Stop-ProcessTreeSafe $proc
                    break
                }
            }

            if ($tick % 5 -eq 0 -or $iterDone -ge $TargetIters) {
                $wheaLive = Get-WheaCount $start
                $wheaText = if ($null -eq $wheaLive) { 'N/A' } else { "$wheaLive" }
                # Compact <=76 col line to avoid wrapping in 80-col conhost
                Write-Host ("`r[$TestName] $(Format-TimeSpanSec $elapsed) | 迭代:$iterDone/$TargetIters | 心跳:${stale}s/${HeartbeatSec}s | WHEA:$wheaText | Ctrl+C/Q中止   ") -NoNewline -ForegroundColor DarkGray
                if ($null -ne $wheaLive -and $wheaLive -gt 0) {
                    $killReason = "WHEA_LIVE (count=$wheaLive at t=${elapsed}s)"
                    Stop-ProcessTreeSafe $proc
                    break
                }
                if ($iterDone -ge $TargetIters) {
                    $reachedTarget = $true
                    Stop-ProcessTreeSafe $proc
                    break
                }
            }

            if ($stale -ge $HeartbeatSec) {
                $killReason = "HEARTBEAT_HANG (no output for ${stale}s at t=${elapsed}s)"
                Stop-ProcessTreeSafe $proc
                break
            }
            if ($elapsed -ge $hardMaxSec) {
                $killReason = "HARD_TIMEOUT (${elapsed}s)"
                Stop-ProcessTreeSafe $proc
                break
            }
        }
        Write-Host ''

        Start-Sleep -Milliseconds 300
        $elapsed = [int]((Get-Date) - $start).TotalSeconds
        if ($userAborted) {
            Write-SyncLog ("PHASE1_ABORTED Round=$Round Test=$TestName Elapsed=${elapsed}s (用户主动中止，未改动 CO) | " + (Format-CO $CO)) ([ConsoleColor]::Yellow)
            return 'ABORTED'
        }
        $whea = Get-WheaCount $start
        $wheaLog = if ($null -eq $whea) { 'N/A' } else { "$whea" }
        $wheaBad = ($null -ne $whea -and $whea -gt 0)
        $txt = Read-TextShared -Path $outFile -Encoding $script:Utf8NoBom
        $errOut = (Read-TextShared -Path $errFile -Encoding $script:Utf8NoBom).Trim()
        $errLines = @(Find-YcStressErrors -Text $txt)
        $completedIters = Get-CompletedIterCount -Text $txt -TestName $TestName
        $speeds = @($txt -split "`r?`n" | Where-Object { $_ -match 'Test Speed:' } | ForEach-Object { $_.Trim() })
        $speedNote = if ($speeds.Count -gt 0) { $speeds[-1] } else { 'N/A' }

        $passed = ($reachedTarget -or $completedIters -ge $TargetIters) -and (-not $killReason) -and ($errLines.Count -eq 0) -and (-not $wheaBad)
        if ($passed) {
            Write-SyncLog ("PHASE1_PASS Round=$Round Elapsed=${elapsed}s Iters=$completedIters/$TargetIters WHEA=$wheaLog | Speed=[$speedNote] (info only) | " + (Format-CO $CO)) ([ConsoleColor]::Green)
            return 'PASS'
        } else {
            $detail = if ($killReason -and $killReason -ne 'YC_ERROR_DETECTED') { $killReason } elseif ($errLines.Count -gt 0) { $errLines -join ' | ' } elseif ($wheaBad) { "WHEA=$whea" } elseif ($errOut) { "STDERR: $errOut" } else { "ExitedEarly(${elapsed}s,Iters=$completedIters/$TargetIters)" }
            Write-SyncLog ("PHASE1_FAIL Round=$Round Elapsed=${elapsed}s Iters=$completedIters/$TargetIters WHEA=$wheaLog | Reason=$detail | Speed=[$speedNote] | " + (Format-CO $CO)) ([ConsoleColor]::Red)
            Write-CrashLog ("PHASE1_FAIL Test=$TestName Fmax=${FmaxMHz}MHz Reason=$detail | " + (Format-CO $CO)) $runId
            return 'FAIL'
        }
    } finally {
        Set-CtrlCIntercept $false
        Stop-ProcessTreeSafe $proc
        if ($null -ne $proc) { try { $proc.Dispose() } catch {} }
        Clear-ActiveRun $runId
    }
}

# --- 9. Phase 2 Runner: AIDA64 Business CPU+FPU+Cache (GetSystemTimes + Targeted UIA + Safe Ownership) ---
function Check-AidaUiFailure {
    param([int]$PidVal)
    if (-not $script:UiaAvailable) { return $null }
    try {
        $pidCond = New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::ProcessIdProperty, $PidVal)
        $wins = [System.Windows.Automation.AutomationElement]::RootElement.FindAll([System.Windows.Automation.TreeScope]::Children, $pidCond)
        $typeCond = New-Object System.Windows.Automation.OrCondition(
            (New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::Text)),
            (New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::TitleBar))
        )
        foreach ($w in $wins) {
            if (Test-AidaErrorText $w.Current.Name) { return $w.Current.Name }
            $texts = $w.FindAll([System.Windows.Automation.TreeScope]::Descendants, $typeCond)
            foreach ($el in $texts) {
                $n = $el.Current.Name
                if (Test-AidaErrorText $n) { return $n }
            }
        }
    } catch {}
    return $null
}

function Run-AidaFinal {
    param([int]$Round, [int]$FmaxMHz, [int[]]$CO, [int]$DurationMin)
    if (-not (Test-Path -LiteralPath $AidaExe)) {
        Write-SyncLog 'AIDA64_MISSING: 未检测到 tools\AIDA64\aida64.exe，已跳过 AIDA64 烤机。' ([ConsoleColor]::Yellow)
        Write-Host '  提示：因授权限制，本工具不内置 AIDA64。' -ForegroundColor DarkGray
        Write-Host '        如需自动烤机，请前往官网 https://www.aida64.com/downloads 自备' -ForegroundColor DarkGray
        Write-Host '        AIDA64 Engineer / Business 版（或官方 30 天试用版，Extreme 版不支持 /SST），' -ForegroundColor DarkGray
        Write-Host '        解压放入 tools\AIDA64\ 后重启本工具即可。' -ForegroundColor DarkGray
        return 'MISSING'
    }
    $existingAida = @(Get-Process -Name 'aida64' -ErrorAction SilentlyContinue)
    if ($existingAida.Count -gt 0) {
        if ($script:IsInteractiveConsole) {
            Write-Host '  [提示] 检测到 AIDA64 当前已在运行。' -ForegroundColor Yellow
            $killAns = (Read-SafeLine '  是否关闭现有 AIDA64 并启动终测？(Y=关闭并继续 / 回车=取消)').ToUpperInvariant()
            if ($killAns -ne 'Y') { return 'ABORTED' }
        }
        Stop-Process -Name 'aida64' -Force -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 1
    }

    if (-not $script:AidaIsAutomationCapable) {
        Write-SyncLog "AIDA64_WARN: 当前版本为 [$($script:AidaProductLabel)]，非 Business/Engineer 版可能忽略 /SST 命令行参数导致假通过！" ([ConsoleColor]::Yellow)
    }

    $runId = New-RunId
    $durationSec = $DurationMin * 60
    $start = Get-Date
    $proc = $null
    $lowLoadStreak = 0
    $failReason = $null
    $userAborted = $false
    $tick = 0
    $lastWheaCheck = Get-Date
    $lastWheaVal = $null

    Set-CtrlCIntercept $true
    Clear-PendingKeys
    Set-ActiveRun -RunId $runId -Stage 'PHASE2' -TestName 'AIDA64' -FmaxMHz $FmaxMHz -CO $CO -Round $Round -DurableFlush $true
    Write-SyncLog ("PHASE2_FINAL_START Round=$Round Test=AIDA64(CPU+FPU+Cache) Fmax=${FmaxMHz}MHz Duration=${DurationMin}m | " + (Format-CO $CO)) ([ConsoleColor]::Magenta)

    try {
        $proc = Start-Process -FilePath $AidaExe -ArgumentList "/SST CPU,FPU,Cache /SSTDUR $DurationMin /SSTDELAY 2" `
            -WorkingDirectory (Split-Path $AidaExe) -PassThru
        $script:AidaLaunchedByTool = $true

        [NativeCpuLoad]::Prime()
        for ($g = 0; $g -lt 8; $g++) {
            if (Test-UserAbortRequested 'AIDA64 烤机') { $userAborted = $true; break }
            Start-Sleep -Seconds 2
        }

        while (-not $userAborted) {
            $elapsed = [int]((Get-Date) - $start).TotalSeconds
            if ($elapsed -ge $durationSec) { break }

            if (Test-UserAbortRequested 'AIDA64 烤机') { $userAborted = $true; break }
            if ($proc.HasExited) {
                $failReason = "AIDA64_EXITED_EARLY (at t=${elapsed}s, Exit=$($proc.ExitCode))"
                break
            }

            $now = Get-Date
            if (($now - $lastWheaCheck).TotalSeconds -ge 12) {
                $lastWheaCheck = $now
                $whea = Get-WheaCount $start
                if ($null -ne $whea) { $lastWheaVal = $whea }
                if ($null -ne $whea -and $whea -gt 0) {
                    $failReason = "WHEA_DETECTED (count=$whea at t=${elapsed}s)"
                    break
                }
            }
            $wheaText = if (-not $script:EventLogAvailable) { 'N/A' } elseif ($null -eq $lastWheaVal) { '0' } else { "$lastWheaVal" }

            $cpuLoad = [NativeCpuLoad]::SamplePercent()
            $cpuLoadText = if ($cpuLoad -lt 0) { 'N/A' } else { (Format-InvariantDouble $cpuLoad 1) + '%' }

            $tick++
            if ($tick % 3 -eq 0) {
                # Compact <=76 col progress line
                Write-Host ("`r[AIDA64] $(Format-TimeSpanSec $elapsed)/$(Format-TimeSpanSec $durationSec) | CPU:$cpuLoadText | WHEA:$wheaText | Ctrl+C/Q中止   ") -NoNewline -ForegroundColor DarkGray
            }

            if ($cpuLoad -ge 0 -and $cpuLoad -lt 30.0 -and $elapsed -lt ($durationSec - 20)) {
                $lowLoadStreak++
                if ($lowLoadStreak -ge 7) {
                    $failReason = "AIDA64_STRESS_STOPPED (CPU load $cpuLoadText for ~14s at t=${elapsed}s)"
                    break
                }
            } elseif ($cpuLoad -ge 30.0) {
                $lowLoadStreak = 0
            }

            if ($tick % 10 -eq 0) {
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
            Write-SyncLog ("PHASE2_FINAL_ABORTED Round=$Round Elapsed=${finalElapsed}s (用户主动中止，未改动 CO) | " + (Format-CO $CO)) ([ConsoleColor]::Yellow)
            return 'ABORTED'
        }

        $finalWhea = Get-WheaCount $start
        $wheaLog = if ($null -eq $finalWhea) { 'N/A' } else { "$finalWhea" }
        if (-not $failReason -and $null -ne $finalWhea -and $finalWhea -gt 0) { $failReason = "WHEA_DETECTED (count=$finalWhea)" }
        if (-not $failReason -and $proc) {
            $uiErr = Check-AidaUiFailure $proc.Id
            if ($uiErr) { $failReason = "AIDA64_UI_FAILURE ($uiErr)" }
        }

        if (-not $failReason) {
            Write-SyncLog ("PHASE2_FINAL_PASS Round=$Round Elapsed=${finalElapsed}s WHEA=$wheaLog | " + (Format-CO $CO)) ([ConsoleColor]::Green)
            return 'PASS'
        } else {
            Write-SyncLog ("PHASE2_FINAL_FAIL Round=$Round Elapsed=${finalElapsed}s WHEA=$wheaLog | Reason=$failReason | " + (Format-CO $CO)) ([ConsoleColor]::Red)
            Write-CrashLog ("PHASE2_FINAL_FAIL AIDA64 Fmax=${FmaxMHz}MHz Reason=$failReason | " + (Format-CO $CO)) $runId
            return 'FAIL'
        }
    } finally {
        Set-CtrlCIntercept $false
        if ($script:AidaLaunchedByTool) {
            Stop-ProcessTreeSafe $proc
            $script:AidaLaunchedByTool = $false
        }
        if ($null -ne $proc) { try { $proc.Dispose() } catch {} }
        Clear-ActiveRun $runId
    }
}

# --- 10. Interactive Input Helpers & Pickers ---
function Read-IntInRange {
    param([string]$Prompt, [int]$MinVal, [int]$MaxVal, [switch]$AllowEmpty)
    while ($true) {
        $raw = Read-SafeLine $Prompt
        if ($AllowEmpty -and $raw -eq '') { return $null }
        $parsed = 0
        if ((Test-StrictIntValue $raw ([ref]$parsed)) -and $parsed -ge $MinVal -and $parsed -le $MaxVal) {
            return $parsed
        }
        Write-Host "  输入无效，请输入 $MinVal 到 $MaxVal 之间的整数$(if($AllowEmpty){'（或直接回车）'})。" -ForegroundColor Red
    }
}

function Read-ScreenTestChoice {
    param([string]$DefaultTest = 'BKT')
    $valid = (Get-ValidScreenTests) -join ' / '
    while ($true) {
        $raw = Read-SafeLine "3) 试错项目 ($valid) [默认 $DefaultTest]"
        if ($raw -eq '') { return $DefaultTest }
        $canon = Resolve-CanonicalScreenTest $raw
        if ($null -ne $canon) { return $canon }
        Write-Host "  无效测试项，请输入: $valid" -ForegroundColor Red
    }
}

function Get-FmaxRangeHint {
    if ($script:DetectedMinFmaxMHz -gt 0 -and $script:DetectedMaxFmaxMHz -gt 0) {
        return "范围 $($script:DetectedMinFmaxMHz)~$($script:DetectedMaxFmaxMHz)"
    }
    if ($script:DetectedMaxFmaxMHz -gt 0) {
        return "上限 $($script:DetectedMaxFmaxMHz)"
    }
    if ($script:DetectedMinFmaxMHz -gt 0) {
        return "下限 $($script:DetectedMinFmaxMHz)"
    }
    return ''
}

function Read-FmaxInput {
    param([string]$LabelPrefix, [int]$CurrentFmax)
    $offerReset = $false
    while ($true) {
        $hint = Get-FmaxRangeHint
        $prompt = if ($hint) { "$LabelPrefix [回车保持 ${CurrentFmax}, $hint]" } else { "$LabelPrefix [回车保持 ${CurrentFmax}]" }
        $raw = Read-SafeLine $prompt
        if ($raw -eq '') { return $null }
        if ($offerReset -and $raw.ToUpperInvariant() -eq 'R') {
            Reset-HardwareCaps
            $offerReset = $false
            Write-Host '  已清除旧的上下限记录，请重新输入目标频率。' -ForegroundColor Green
            continue
        }
        $parsed = 0
        if (Test-StrictIntValue $raw ([ref]$parsed)) {
            if ($script:DetectedMaxFmaxMHz -gt 0 -and $parsed -gt $script:DetectedMaxFmaxMHz) {
                Write-Host "  输入非法：当前 Fmax 上限为 $($script:DetectedMaxFmaxMHz) MHz，$parsed MHz 超出上限。" -ForegroundColor Red
                Write-Host "  若刚调整过 BIOS，可输入 R 重置检测；或输入其他数值 / 回车保持 ${CurrentFmax}。" -ForegroundColor DarkGray
                $offerReset = $true
                continue
            }
            if ($script:DetectedMinFmaxMHz -gt 0 -and $parsed -lt $script:DetectedMinFmaxMHz) {
                Write-Host "  输入非法：当前 Fmax 下限为 $($script:DetectedMinFmaxMHz) MHz，$parsed MHz 低于下限。" -ForegroundColor Red
                Write-Host "  若刚调整过 BIOS，可输入 R 重置检测；或输入其他数值 / 回车保持 ${CurrentFmax}。" -ForegroundColor DarkGray
                $offerReset = $true
                continue
            }
            if ($parsed -ge $script:HardMinFmaxMHz -and $parsed -le $script:HardMaxFmaxMHz) {
                return $parsed
            }
            Write-Host "  输入无效：请输入合理的频率整数（$($script:HardMinFmaxMHz)~$($script:HardMaxFmaxMHz) MHz，或直接回车）。" -ForegroundColor Red
            continue
        }
        Write-Host '  输入无效，请输入整数频率（或直接回车保持当前值）。' -ForegroundColor Red
    }
}

function Read-AndVerifyFmaxInput {
    param($Cpu, [string]$LabelPrefix, [int]$CurrentFmax)
    while ($true) {
        $inFreq = Read-FmaxInput -LabelPrefix $LabelPrefix -CurrentFmax $CurrentFmax
        if ($null -eq $inFreq) {
            return [pscustomobject]@{ TargetMHz = 0; AppliedMHz = $CurrentFmax; Changed = $false }
        }
        if ([int]$inFreq -eq $CurrentFmax) {
            return [pscustomobject]@{ TargetMHz = [int]$inFreq; AppliedMHz = $CurrentFmax; Changed = $false }
        }
        try {
            $applied = Set-FMaxVerified -Cpu $Cpu -TargetMHz ([uint32]$inFreq)
            return [pscustomobject]@{ TargetMHz = $applied; AppliedMHz = $applied; Changed = $true }
        } catch {
            if ($script:LastFmaxErrorWasClamp) {
                # Cap already persisted and Fmax already rolled back; re-prompt with updated limit immediately.
                continue
            }
            throw
        }
    }
}

function Read-AlignOptions {
    param([int]$TargetFmax)
    $parkMin = [Math]::Max(-45, $script:MinCOBound)
    $parkMax = [Math]::Min(-5, $script:MaxCOBound)
    $recPark = Get-RecommendedSafeParkCO -Records (Get-AllHistoryRecords) -TargetFmax $TargetFmax -DefaultParkCO $ParkCO -CoreCount $script:CoreCount
    if ($recPark -lt $parkMin) { $recPark = $parkMin }
    if ($recPark -gt $parkMax) { $recPark = $parkMax }
    $inBase = Read-IntInRange "  最差核基准 CO [回车=$BaseWorstCO, 范围 -40~0]" -40 0 -AllowEmpty
    $baseW = if ($null -eq $inBase) { $BaseWorstCO } else { [int]$inBase }
    Write-Host '  说明：测量单个核心电压时，其余核心会临时设为该负压值（也作为本次对齐的最低负压下限）。' -ForegroundColor DarkGray
    $inPark = Read-IntInRange "  其余核心临时负压值 [回车=$recPark, 范围 $parkMin~$parkMax]" $parkMin $parkMax -AllowEmpty
    $pk = if ($null -eq $inPark) { $recPark } else { [int]$inPark }
    if ($pk -gt $baseW) { $pk = $baseW }
    return [pscustomobject]@{ BaseWorstCO = $baseW; ParkCO = $pk }
}

function Confirm-FmaxSync {
    param($Cpu, [int]$CurrentFmax, [int]$SelectedFmax, [switch]$ApplyImmediately)
    if ($SelectedFmax -le 0 -or $SelectedFmax -eq $CurrentFmax) { return 0 }
    $syncF = (Read-SafeLine "  所选方案目标频率为 $SelectedFmax MHz，与当前 $CurrentFmax MHz 不同。同步切换目标频率？(Y=同步 / 回车=仅用 CO)").ToUpperInvariant()
    if ($syncF -eq 'Y') {
        if ($ApplyImmediately) { [void](Set-FMaxVerified $Cpu ([uint32]$SelectedFmax)) }
        return $SelectedFmax
    }
    return 0
}

function Select-ProfileInteractive {
    param([int]$CurFmax, [int[]]$CurCO)
    $onlyCurrentFmax = $false
    while ($true) {
        $items = @()
        $pFiles = @(Get-ChildItem -LiteralPath $profileDir -Filter '*.json' -ErrorAction SilentlyContinue |
            Where-Object { $_.BaseName -notmatch '^(active_run|pending_|hardware_caps)$' -and $_.BaseName -notmatch '^(active_run|pending_)[0-9a-fA-F_]+$' } |
            Sort-Object LastWriteTime -Descending)
        foreach ($pf in $pFiles) {
            try {
                $raw = Get-Content -LiteralPath $pf.FullName -Raw -Encoding UTF8
                $d = $raw.TrimStart([char]0xFEFF) | ConvertFrom-Json
                if (-not (Test-TuningCO -CO $d.co -ExpectedCount $script:CoreCount -MinCO $script:MinCOBound -MaxCO $script:MaxCOBound)) {
                    Write-Host ("  [跳过不匹配/越界方案] " + $pf.Name) -ForegroundColor DarkYellow
                    continue
                }
                $fm = [int]$d.fmax_mhz
                if ($onlyCurrentFmax -and $fm -ne $CurFmax) { continue }
                $items += [pscustomobject]@{
                    Group   = '已保存方案'
                    Label   = (Format-ProfileNameCn $pf.Name)
                    Source  = "已保存方案 · $(Format-ProfileNameCn $pf.Name)"
                    FmaxMHz = $fm
                    CO      = (ConvertTo-IntArray $d.co)
                    Time    = [string]$d.timestamp
                    Note    = (Format-NoteCn ([string]$d.note))
                }
            } catch {
                Write-Host ("  [跳过损坏 JSON] " + $pf.Name) -ForegroundColor DarkYellow
            }
        }

        $histRows = @(Get-AllHistoryRecords | Where-Object {
            $_.status -match '^(PASS_|FINAL_STABLE$)' -and (Test-TuningCO -CO $_.co -ExpectedCount $script:CoreCount -MinCO $script:MinCOBound -MaxCO $script:MaxCOBound)
        })
        [Array]::Reverse($histRows)
        $taken = 0
        foreach ($r in $histRows) {
            if ($taken -ge 10) { break }
            if ($onlyCurrentFmax -and $r.fmax_mhz -ne $CurFmax) { continue }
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
        Write-Host ("当前: ${CurFmax} MHz | " + (Format-CO $CurCO)) -ForegroundColor DarkGray
        Write-Host '------------------------------------------------------'
        if ($items.Count -eq 0) {
            Write-Host ($(if($onlyCurrentFmax){"未找到 ${CurFmax} MHz 的方案，按 F 显示全部。"}else{'profile\ 目录下暂无可用方案。'})) -ForegroundColor Yellow
        } else {
            $lastGroup = ''
            for ($idx = 0; $idx -lt $items.Count; $idx++) {
                $it = $items[$idx]
                if ($it.Group -ne $lastGroup) {
                    $lastGroup = $it.Group
                    if ($lastGroup -eq '历史通过记录') { Write-Host ''; Write-Host '【历史通过记录（最近 10 条）】' -ForegroundColor White }
                    else { Write-Host '【已保存方案】' -ForegroundColor White }
                }
                Write-Host ("  [{0}] {1} | {2} MHz | {3}" -f ($idx + 1), $it.Label, $it.FmaxMHz, (Format-CO $it.CO))
                Write-Host ("      时间: {0} | 说明: {1}" -f $it.Time, $it.Note) -ForegroundColor DarkGray
            }
        }
        Write-Host '------------------------------------------------------'
        $filterTip = if ($onlyCurrentFmax) { '[F] 显示全部频率' } else { "[F] 仅看 ${CurFmax} MHz" }
        $pick = Read-SafeLine "编号 [1-$($items.Count)] | $filterTip | [回车] 返回"
        if ($pick -eq '') { return $null }
        if ($pick.ToUpperInvariant() -eq 'F') { $onlyCurrentFmax = -not $onlyCurrentFmax; continue }
        $pickIdx = 0
        if ((Test-StrictIntValue $pick ([ref]$pickIdx)) -and $pickIdx -ge 1 -and $pickIdx -le $items.Count) {
            $chosen = $items[$pickIdx - 1]
            $fmaxTip = if ($chosen.FmaxMHz -eq $CurFmax) { "$($chosen.FmaxMHz) MHz（与当前一致）" } else { "$($chosen.FmaxMHz) MHz（与当前 ${CurFmax} MHz 不同）" }
            Write-Host ''
            Write-Host "--- 已选中方案 [$pickIdx] 预览 ---" -ForegroundColor Yellow
            Write-Host "  来源    : $($chosen.Source)（$($chosen.Time)）"
            Write-Host "  目标频率: $fmaxTip"
            Write-Host ('  当前 CO : ' + (Format-CO $CurCO))
            Write-Host ('  选中 CO : ' + (Format-CO $chosen.CO)) -ForegroundColor Green
            $confirm = (Read-SafeLine '确认使用这组参数？(回车/Y=确认，N=重选)').ToUpperInvariant()
            if ($confirm -eq '' -or $confirm -eq 'Y') { return $chosen }
        } else {
            Write-Host '  无效输入，请重新选择。' -ForegroundColor Red
        }
    }
}

function Select-COInteractive {
    param([int]$CurFmax, [int[]]$CurCO, [string]$Title = '设置 CO 参数')
    $maxIdx = $script:CoreCount - 1
    while ($true) {
        Write-Host ''
        Write-Host "--- $Title ---" -ForegroundColor Cyan
        Write-Host ('  当前 CO: ' + (Format-CO $CurCO)) -ForegroundColor DarkGray
        Write-Host '  [1] 沿用当前 CO'
        Write-Host '  [2] 全部核心同步偏移（负数如 -2 = 加大负压；正数如 2 = 回调减压）'
        Write-Host "  [3] 全部核心设为同一值（输入单个整数，范围 $($script:MinCOBound) ~ $($script:MaxCOBound)）"
        Write-Host "  [4] 逐核顺着填 C0~C$maxIdx（直接回车保留该核原值）"
        Write-Host '  [5] 从 profile\ 选择已保存方案'
        Write-Host '  [0] 取消返回'
        $mode = Read-SafeLine '请选择 [0-5，回车=1]'
        if ($mode -eq '') { $mode = '1' }

        $candidate = $null
        switch ($mode) {
            '0' { return $null }
            '1' { return [pscustomobject]@{ CO = [int[]]$CurCO; FmaxMHz = $null } }
            '2' {
                $delta = Read-IntInRange '输入同步偏移量（例：-2 加大负压，2 回调减压，范围 -30~30）' -30 30
                $candidate = [int[]]@(for ($i = 0; $i -lt $script:CoreCount; $i++) { [Math]::Max($script:MinCOBound, [Math]::Min($script:MaxCOBound, $CurCO[$i] + $delta)) })
            }
            '3' {
                $val = Read-IntInRange "输入全核统一 CO 值（范围 $($script:MinCOBound)~$($script:MaxCOBound)，例：-20）" $script:MinCOBound $script:MaxCOBound
                $candidate = [int[]]@(for ($i = 0; $i -lt $script:CoreCount; $i++) { $val })
            }
            '4' {
                Write-Host "  依次输入 C0~C$maxIdx 的值（范围 $($script:MinCOBound)~$($script:MaxCOBound)，直接回车保留原值）：" -ForegroundColor DarkGray
                $tmp = New-Object System.Collections.Generic.List[int]
                for ($i = 0; $i -lt $script:CoreCount; $i++) {
                    $v = Read-IntInRange ("    C$i [当前 $($CurCO[$i])] 新值（回车保留）") $script:MinCOBound $script:MaxCOBound -AllowEmpty
                    if ($null -eq $v) { [void]$tmp.Add($CurCO[$i]) } else { [void]$tmp.Add([int]$v) }
                }
                $candidate = [int[]]$tmp.ToArray()
            }
            '5' {
                $picked = Select-ProfileInteractive -CurFmax $CurFmax -CurCO $CurCO
                if ($null -eq $picked) { continue }
                return [pscustomobject]@{ CO = [int[]]$picked.CO; FmaxMHz = [int]$picked.FmaxMHz }
            }
            default { Write-Host '  无效选项，请输入 0-5。' -ForegroundColor Red; continue }
        }

        if ($null -ne $candidate) {
            Write-Host ''
            Write-Host '  预览修改结果:' -ForegroundColor Yellow
            Write-Host ('    修改前: ' + (Format-CO $CurCO))
            Write-Host ('    修改后: ' + (Format-CO $candidate)) -ForegroundColor Green
            $ok = (Read-SafeLine '  确认使用这组 CO？(回车/Y=确认，N=重选)').ToUpperInvariant()
            if ($ok -eq '' -or $ok -eq 'Y') { return [pscustomobject]@{ CO = $candidate; FmaxMHz = $null } }
        }
    }
}

# --- 11. Two-Phase Stress Pipeline ---
function Invoke-AutoTunePipeline {
    param($Cpu, [int[]]$InitCO, [int]$TargetMHz, [string]$STest, [int]$SIters, [int]$FMin, [int]$StepVal)
    [void][PowerKeepAwake]::SetThreadExecutionState([PowerKeepAwake]::ES_CONTINUOUS -bor [PowerKeepAwake]::ES_SYSTEM_REQUIRED)
    try {
        $curFmax = $Cpu.GetFMax()
        $effectiveFmax = if ($TargetMHz -gt 0) { $TargetMHz } else { $curFmax }
        $canonTest = Resolve-CanonicalScreenTest $STest
        if ($null -eq $canonTest) { throw "不支持的试错项目: $STest" }
        $STest = $canonTest

        $checkedCO = Confirm-FreezeRiskIfAny -TargetFmax $effectiveFmax -TargetCO $InitCO -StageLabel "${STest} 初筛"
        if ($null -eq $checkedCO) {
            Write-SyncLog 'PIPELINE_CANCELLED_BY_FREEZE_WARNING' ([ConsoleColor]::Yellow)
            return 'CANCELLED'
        }
        $InitCO = [int[]]$checkedCO

        Write-SyncLog '=============================================================='
        Write-SyncLog ("START Stress Pipeline | Cores=$($script:CoreCount) | Fmax=${curFmax}MHz | TargetFreq=${effectiveFmax}MHz | Screen=${STest}(${SIters}iters,Heartbeat=${HeartbeatSec}s) | Final=AIDA64(${FMin}m) | Step=$StepVal") ([ConsoleColor]::White)

        $origFmax = [uint32]$curFmax
        $pipelineChangedFmax = $false
        if ($TargetMHz -gt 0 -and $TargetMHz -ne $curFmax) {
            $curFmax = Set-FMaxVerified $Cpu ([uint32]$TargetMHz)
            $pipelineChangedFmax = $true
        }
        try {
            $curCO = Set-AllCOVerified $Cpu $InitCO
        } catch {
            if ($pipelineChangedFmax) { [void](Restore-FMaxToBefore -Cpu $Cpu -BeforeMHz $origFmax) }
            throw
        }

        $round = 0
        while ($true) {
            $round++
            $res = Run-YcScreen -Round $round -FmaxMHz $curFmax -CO $curCO -TestName $STest -TargetIters $SIters -HeartbeatSec $HeartbeatSec
            if ($res -eq 'ABORTED') {
                Write-SyncLog 'PIPELINE_ABORTED_BY_USER (保持当前 CO，返回主菜单)' ([ConsoleColor]::Yellow)
                return 'ABORTED'
            }
            if ($res -ne 'PASS') {
                Append-ProfileHistory -FmaxMHz $curFmax -CO $curCO -Status "FAIL_${STest}" -Note "第 $round 轮，未通过测试"
                $nextCO = [int[]]@(for ($i = 0; $i -lt $script:CoreCount; $i++) { [Math]::Min($script:MaxCOBound, $curCO[$i] + $StepVal) })
                Write-SyncLog "Screen failed -> Backing off +$StepVal and entering Phase 2 (AIDA64 ${FMin}m Final Test)" ([ConsoleColor]::Yellow)
                $curCO = Set-AllCOVerified $Cpu $nextCO
                break
            }

            Append-ProfileHistory -FmaxMHz $curFmax -CO $curCO -Status "PASS_${STest}" -Note "第 $round 轮，已通过测试"
            $blNow = Get-RecommendedBaseline -TargetFmax $curFmax -TestName $STest -StepVal $StepVal
            if ($blNow.HasBestPass -and (Get-COSum $curCO) -le (Get-COSum $blNow.BestPassCO)) {
                Save-Profile -FileName 'best_screened.json' -FmaxMHz $curFmax -CO $curCO -Note "${STest} 最深已通过测试"
            }

            $wouldBreach = $false
            $nextCO = New-Object System.Collections.Generic.List[int]
            for ($i = 0; $i -lt $script:CoreCount; $i++) {
                $v = $curCO[$i] - $StepVal
                if ($v -lt $script:MinCOBound) { $wouldBreach = $true }
                [void]$nextCO.Add($v)
            }
            if ($wouldBreach) {
                Write-SyncLog "Reached MinCO floor ($($script:MinCOBound)) -> Entering Phase 2 (AIDA64 ${FMin}m Final Test)" ([ConsoleColor]::Yellow)
                break
            }
            $nextArr = [int[]]$nextCO.ToArray()
            $nextHazard = Find-FreezeHazard -TargetFmax $curFmax -TargetCO $nextArr
            if ($null -ne $nextHazard) {
                Write-SyncLog ("AUTO_DEEPEN_STOP: 下一档 " + (Format-CO $nextArr) + " 命中历史硬冻屏记录 $($nextHazard.status) -> 直接在当前安全档进入 AIDA64 ${FMin}m 终测。") ([ConsoleColor]::Yellow)
                break
            }
            $curCO = Set-AllCOVerified $Cpu $nextArr
        }

        $finalRound = 0
        while ($true) {
            $finalRound++
            $res = Run-AidaFinal -Round $finalRound -FmaxMHz $curFmax -CO $curCO -DurationMin $FMin
            if ($res -eq 'ABORTED') {
                Write-SyncLog 'PIPELINE_ABORTED_BY_USER (保持当前 CO，返回主菜单)' ([ConsoleColor]::Yellow)
                return 'ABORTED'
            }
            if ($res -eq 'MISSING') {
                Write-SyncLog ("已跳过 AIDA64 烤机，当前推荐参数: Fmax=${curFmax}MHz | " + (Format-CO $curCO)) ([ConsoleColor]::Yellow)
                return 'DONE'
            }
            if ($res -eq 'PASS') {
                $stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
                Save-Profile -FileName "stable_${stamp}.json" -FmaxMHz $curFmax -CO $curCO -Note "已通过 AIDA64 三项 ${FMin} 分钟终测"
                Append-ProfileHistory -FmaxMHz $curFmax -CO $curCO -Status 'FINAL_STABLE' -Note "已通过 AIDA64 三项 ${FMin} 分钟终测"
                Write-SyncLog '================ CONVERGED! ALL TESTS PASSED ================' ([ConsoleColor]::Green)
                Write-SyncLog ("FINAL Fmax: ${curFmax}MHz | FINAL STABLE CO (请抄进 BIOS): " + (Format-CO $curCO)) ([ConsoleColor]::Green)
                Write-SyncLog "已归档至 profile\stable_${stamp}.json 与 profile\history_profiles.csv" ([ConsoleColor]::Green)
                Write-SyncLog '=============================================================' ([ConsoleColor]::Green)
                return 'DONE'
            }

            Append-ProfileHistory -FmaxMHz $curFmax -CO $curCO -Status 'FAIL_AIDA64' -Note "终测第 $finalRound 轮，未通过测试"
            if ((@($curCO | Where-Object { $_ -lt $script:MaxCOBound })).Count -eq 0) {
                Write-SyncLog 'STOP: Even CO=0 failed AIDA64 Final Test! Check RAM/VSOC/BIOS.' ([ConsoleColor]::Red)
                return 'DONE'
            }
            $nextCO = [int[]]@(for ($i = 0; $i -lt $script:CoreCount; $i++) { [Math]::Min($script:MaxCOBound, $curCO[$i] + $StepVal) })
            Write-SyncLog "Final test failed -> Backing off +$StepVal and re-running ${FMin}m AIDA64 Final Test" ([ConsoleColor]::Yellow)
            $curCO = Set-AllCOVerified $Cpu $nextCO
        }
    } finally {
        [void][PowerKeepAwake]::SetThreadExecutionState([PowerKeepAwake]::ES_CONTINUOUS)
    }
}

function Invoke-StabilityVerifyOnly {
    param($Cpu, [int]$SIters, [int]$FMin, [int]$HbSec)
    [void][PowerKeepAwake]::SetThreadExecutionState([PowerKeepAwake]::ES_CONTINUOUS -bor [PowerKeepAwake]::ES_SYSTEM_REQUIRED)
    try {
        $curFmax = [int]$Cpu.GetFMax()
        $curCO = Read-AllCO $Cpu
        $checkedCO = Confirm-FreezeRiskIfAny -TargetFmax $curFmax -TargetCO $curCO -StageLabel '当前参数稳定性测试'
        if ($null -eq $checkedCO) {
            Write-SyncLog 'VERIFY_CANCELLED_BY_FREEZE_WARNING' ([ConsoleColor]::Yellow)
            return 'CANCELLED'
        }
        if ((Format-CO $checkedCO) -ne (Format-CO $curCO)) {
            $curCO = Set-AllCOVerified $Cpu ([int[]]$checkedCO)
        }

        Write-SyncLog '=============================================================='
        Write-SyncLog ("START Stability Verify Only | Fmax=${curFmax}MHz | BKT(${SIters}iters) -> AIDA64(${FMin}m) | 不自动改动 CO | " + (Format-CO $curCO)) ([ConsoleColor]::White)

        $res1 = Run-YcScreen -Round 1 -FmaxMHz $curFmax -CO $curCO -TestName 'BKT' -TargetIters $SIters -HeartbeatSec $HbSec
        if ($res1 -eq 'ABORTED') {
            Write-SyncLog 'VERIFY_ABORTED_BY_USER (当前 CO 未改动)' ([ConsoleColor]::Yellow)
            return 'ABORTED'
        }
        if ($res1 -ne 'PASS') {
            Append-ProfileHistory -FmaxMHz $curFmax -CO $curCO -Status 'FAIL_BKT' -Note '仅测当前参数：BKT 未通过'
            Write-SyncLog 'BKT 未通过，已停止后续 AIDA64 烤机（当前负压未改动）。' ([ConsoleColor]::Red)
            return 'FAIL'
        }

        Append-ProfileHistory -FmaxMHz $curFmax -CO $curCO -Status 'PASS_BKT' -Note '仅测当前参数：BKT 已通过'
        Write-SyncLog "BKT 已通过，开始 AIDA64 烤机（${FMin} 分钟）..." ([ConsoleColor]::Green)

        $res2 = Run-AidaFinal -Round 1 -FmaxMHz $curFmax -CO $curCO -DurationMin $FMin
        if ($res2 -eq 'ABORTED') {
            Write-SyncLog 'VERIFY_ABORTED_BY_USER (当前 CO 未改动)' ([ConsoleColor]::Yellow)
            return 'ABORTED'
        }
        if ($res2 -eq 'MISSING') {
            Write-SyncLog 'BKT 已通过，因未安装 AIDA64 已跳过烤机步骤（当前负压未改动）。' ([ConsoleColor]::Yellow)
            return 'SKIPPED_AIDA64'
        }
        if ($res2 -ne 'PASS') {
            Append-ProfileHistory -FmaxMHz $curFmax -CO $curCO -Status 'FAIL_AIDA64' -Note '仅测当前参数：AIDA64 未通过'
            Write-SyncLog 'AIDA64 烤机未通过（当前负压未改动）。' ([ConsoleColor]::Red)
            return 'FAIL'
        }

        $stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
        Save-Profile -FileName "stable_${stamp}.json" -FmaxMHz $curFmax -CO $curCO -Note "仅测当前参数：通过 BKT ${SIters} 轮 + AIDA64 ${FMin} 分钟"
        Append-ProfileHistory -FmaxMHz $curFmax -CO $curCO -Status 'FINAL_STABLE' -Note "仅测当前参数：通过 BKT ${SIters} 轮 + AIDA64 ${FMin} 分钟"
        Write-SyncLog '================ 当前参数稳定性测试全部通过 ================' ([ConsoleColor]::Green)
        Write-SyncLog ("STABLE Fmax: ${curFmax}MHz | CO: " + (Format-CO $curCO)) ([ConsoleColor]::Green)
        Write-SyncLog '============================================================' ([ConsoleColor]::Green)
        return 'PASS'
    } finally {
        [void][PowerKeepAwake]::SetThreadExecutionState([PowerKeepAwake]::ES_CONTINUOUS)
    }
}

# --- Main Entry (Self-elevate interactively if launched unprivileged) ---
if (-not (Test-IsAdministrator)) {
    if ($script:IsInteractiveConsole) {
        try {
            $elevArgs = '-NoProfile -ExecutionPolicy Bypass -File "' + $PSCommandPath + '"'
            Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList $elevArgs
            exit 0
        } catch {
            Write-Host '错误：需要管理员权限才能读写 SMU 寄存器（已取消提权）。' -ForegroundColor Red
            [void](Read-Host '按回车退出')
            exit 3
        }
    }
    Write-Host '错误：请以管理员身份运行此工具（读写 SMU 寄存器需要管理员权限）。' -ForegroundColor Red
    exit 3
}
if (-not (Test-Path -LiteralPath $DllPath)) {
    Write-Host '找不到 tools\SMUDebugTool\ZenStates-Core.dll' -ForegroundColor Red
    Write-Host '请从 https://github.com/irusanov/SMUDebugTool/releases 下载解压到 tools\SMUDebugTool\（确保 ZenStates-Core.dll 直接在该目录下）。' -ForegroundColor Yellow
    if ($script:IsInteractiveConsole) { [void](Read-Host '按回车退出') }
    exit 1
}
if (-not (Test-Path -LiteralPath $YcExe)) {
    Write-Host '找不到 tools\y-cruncher\y-cruncher.exe' -ForegroundColor Red
    Write-Host '请从 http://www.numberworld.org/y-cruncher/#Download 下载解压到 tools\y-cruncher\（确保 y-cruncher.exe 直接在该目录下）。' -ForegroundColor Yellow
    if ($script:IsInteractiveConsole) { [void](Read-Host '按回车退出') }
    exit 1
}

# AIDA64 is optional (BYO, mirrors CoreCycler's approach to avoid redistribution issues)
$script:AidaAvailable = Test-Path -LiteralPath $AidaExe
if ($script:AidaAvailable) {
    try {
        $vi = (Get-Item -LiteralPath $AidaExe).VersionInfo
        $script:AidaProductLabel = "$($vi.ProductName) $($vi.FileVersion)".Trim()
        $script:AidaIsAutomationCapable = ($script:AidaProductLabel -match 'Business|Engineer')
    } catch {
        $script:AidaProductLabel = '已检测到（版本未知）'
    }
} else {
    $script:AidaProductLabel = '未安装（可选，不影响对齐与 BKT）'
}

$mutex = $null
$hasMutex = $false
$cpu = $null

try {
    try {
        $createdNew = $false
        $mutex = New-Object System.Threading.Mutex($false, 'Global\Ryzen_CO_AutoTune_Instance', [ref]$createdNew)
        try {
            $hasMutex = $mutex.WaitOne(0, $false)
        } catch [System.Threading.AbandonedMutexException] {
            $hasMutex = $true
            Write-SyncLog 'MUTEX_ABANDONED: 检测到上一个实例异常终止，已接管单实例锁。' ([ConsoleColor]::Yellow)
        }
    } catch {
        Write-Host ("无法获取单实例锁: " + $_.Exception.Message) -ForegroundColor Red
        if ($script:IsInteractiveConsole) { [void](Read-Host '按回车退出') }
        exit 2
    }
    if (-not $hasMutex) {
        Write-Host 'Ryzen CO 自动调优工具已在另一个窗口中运行，请勿重复打开！' -ForegroundColor Red
        if ($script:IsInteractiveConsole) { [void](Read-Host '按回车退出') }
        exit 2
    }

    # Initialize journal & recover pending sentinels BEFORE touching SMU
    Import-LegacyCsvToJournalIfNeeded
    Resolve-PendingSentinels

    try {
        Unblock-File -LiteralPath $DllPath -ErrorAction SilentlyContinue
        [System.Reflection.Assembly]::LoadFrom($DllPath) | Out-Null
        $cpu = [ZenStates.Core.Cpu]::new($null)
    } catch {
        Write-Host ("SMU 驱动初始化失败: " + $_.Exception.Message) -ForegroundColor Red
        Write-Host '提示：若已开启内存完整性/内核隔离(HVCI)或易受攻击驱动阻止列表，可能会拦截 InpOutx64 驱动。' -ForegroundColor Yellow
        if ($script:IsInteractiveConsole) { [void](Read-Host '按回车退出') }
        exit 4
    }

    # Dynamic single-CCD topology detection
    $topoInfo = Resolve-SingleCcdTopology -Topology $cpu.info.topology
    if (-not $topoInfo.Supported) {
        Write-Host ("不支持的处理器拓扑: " + $topoInfo.Reason) -ForegroundColor Red
        if ($script:IsInteractiveConsole) { [void](Read-Host '按回车退出') }
        exit 5
    }
    $script:CoreCount = $topoInfo.CoreCount
    $script:CoreSlots = $topoInfo.CoreSlots
    Load-HardwareCaps -Cpu $cpu -CurrentFmax ([int]$cpu.GetFMax())
    Sync-HistoryCsvFromJournal

    if (-not $script:IsInteractiveConsole) {
        $base = Read-AllCO $cpu
        $init = Parse-COInputStrict -InputStr $StartCO -CurrentCO $base -MinCO $script:MinCOBound -MaxCO $script:MaxCOBound
        Invoke-AutoTunePipeline -Cpu $cpu -InitCO $init -TargetMHz $TargetFreqMHz -STest $ScreenTest -SIters $ScreenIters -FMin $FinalMinutes -StepVal $Step
        exit 0
    }

    if (Test-CanUseRawConsoleInput) {
        $script:GlobalCtrlCIntercept = $true
        Set-CtrlCIntercept $true
    }

    while ($true) {
        Clear-Host
        $curFmax = $cpu.GetFMax()
        $curCO   = Read-AllCO $cpu
        $blInfo  = Get-RecommendedBaseline -TargetFmax $curFmax -TestName 'BKT' -StepVal 2
        $evTip   = if ($script:EventLogAvailable) { '运行中' } else { '未启用(WHEA显示N/A)' }
        $aidaTip = if (-not $script:AidaAvailable) {
            $script:AidaProductLabel
        } elseif ($script:AidaIsAutomationCapable) {
            $script:AidaProductLabel
        } else {
            "$($script:AidaProductLabel) [注意:可能不支持/SST自动烤机]"
        }
        $slotStr = ($script:CoreSlots -join ',')
        Write-Host '================================================================' -ForegroundColor Cyan
        Write-Host '   Ryzen 9000 (Zen 5) CO 自动调优工具 (v1.5.7 · 单CCD动态适配)' -ForegroundColor Cyan
        Write-Host '================================================================' -ForegroundColor Cyan
        Write-Host ("  CPU 型号  : $($cpu.info.cpuName) ($($script:CoreCount) 核, 物理槽位 [$slotStr])")
        Write-Host ("  当前 Fmax : ${curFmax} MHz") -ForegroundColor Yellow
        Write-Host ('  当前 CO   : ' + (Format-CO $curCO)) -ForegroundColor Green
        Write-Host ("  环境检测  : EventLog=$evTip | UIA=$(if($script:UiaAvailable){'可用'}else{'不可用'}) | AIDA64=$aidaTip") -ForegroundColor DarkGray
        if ($blInfo.HasBestPass) {
            Write-Host ('  推荐基线  : ' + (Format-CO $blInfo.BestPassCO) + " [$(Format-StatusCn $blInfo.BestPassStatus)]") -ForegroundColor Yellow
        } elseif ($blInfo.HasAlignedBase) {
            Write-Host ('  对齐基线  : ' + (Format-CO $blInfo.AlignedCO) + " [尚无 BKT 通过记录]") -ForegroundColor DarkGray
        } else {
            Write-Host "  推荐基线  : 当前 ${curFmax} MHz 无匹配基线（[1]将自动对齐）" -ForegroundColor DarkGray
        }
        Write-Host '----------------------------------------------------------------'
        Write-Host '  [1] 一键自动调优     （自动对齐 -> BKT快测 -> 最终稳定性测试）' -ForegroundColor White
        Write-Host '  [2] 分核负压对齐电压 （按最差和基准对齐电压）'
        Write-Host '  [3] 自动稳定性测试   （测当前参数稳定性，或直接寻找极限负压）'
        Write-Host '  [4] 自定义模式       （手动改参数、换方案、看记录）'
        Write-Host '  [0] 退出'
        Write-Host '----------------------------------------------------------------'
        try {
            $choice = Read-SafeLine '请选择 [0-4]' -AtMainMenu
        } catch {
            if (Test-IsExitAppError $_) { break }
            if (Test-IsReturnMainError $_) { continue }
            throw
        }

        switch ($choice) {
            '1' {
                $origFmax = [uint32]$curFmax
                $fmaxChanged = $false
                $fmaxCommitted = $false
                try {
                    Write-Host ''
                    $fmaxReq = Read-AndVerifyFmaxInput -Cpu $cpu -LabelPrefix '目标最高频率 Fmax MHz' -CurrentFmax $curFmax
                    $tFreq = $fmaxReq.TargetMHz
                    $curFmax = $fmaxReq.AppliedMHz
                    $fmaxChanged = $fmaxReq.Changed
                    $effectiveFmax = $curFmax

                    [int[]]$autoStartCO = $null
                    $bl = Get-RecommendedBaseline -TargetFmax $effectiveFmax -TestName 'BKT' -StepVal 2
                    if ($bl.HasBestPass) {
                        Write-Host "  检测到同频 (${effectiveFmax} MHz) BKT 已通过的最深安全值:" -ForegroundColor Yellow
                        Write-Host ('    [安全基线] ' + (Format-CO $bl.BestPassCO) + " ($(Format-StatusCn $bl.BestPassStatus) @ $($bl.BestPassTime))") -ForegroundColor Green
                        if ($bl.HasAlignedBase) {
                            Write-Host ('    [初始对齐] ' + (Format-CO $bl.AlignedCO) + " (@ $($bl.AlignedTime))") -ForegroundColor DarkGray
                        }
                        if ($null -ne $bl.NextDeeperCO) {
                            if ($bl.NextAlreadyFailed) {
                                Write-Host ('    [提示] 再深一档 ' + (Format-CO $bl.NextDeeperCO) + " 历史已失败（$(Format-StatusCn $bl.NextFailStatus)）。") -ForegroundColor DarkYellow
                                $opt = (Read-SafeLine '  回车=安全基线 | B=初始对齐值 | R=重新对齐 | 0=取消').ToUpperInvariant()
                            } else {
                                Write-Host ('    [再深一档] ' + (Format-CO $bl.NextDeeperCO)) -ForegroundColor DarkCyan
                                $opt = (Read-SafeLine '  回车=安全基线 | N=再深一档(-2) | B=初始对齐值 | R=重新对齐 | 0=取消').ToUpperInvariant()
                            }
                        } else {
                            $opt = (Read-SafeLine '  回车=安全基线 | B=初始对齐值 | R=重新对齐 | 0=取消').ToUpperInvariant()
                        }

                        if ($opt -eq '0') { continue }
                        if ($opt -eq 'R') {
                            $ao = Read-AlignOptions $effectiveFmax
                            $autoStartCO = Invoke-AutoVidAlign -Cpu $cpu -AlignBaseWorstCO $ao.BaseWorstCO -AlignParkCO $ao.ParkCO
                            if ($null -ne $autoStartCO) { $fmaxCommitted = $true }
                        } elseif ($opt -eq 'B' -and $bl.HasAlignedBase) {
                            $autoStartCO = [int[]]$bl.AlignedCO
                        } elseif ($opt -eq 'N' -and $null -ne $bl.NextDeeperCO -and -not $bl.NextAlreadyFailed) {
                            $autoStartCO = [int[]]$bl.NextDeeperCO
                        } elseif ($opt -eq '') {
                            $autoStartCO = [int[]]$bl.BestPassCO
                        } else {
                            Write-Host '  无效选项，已取消。' -ForegroundColor Red
                            continue
                        }
                    } elseif ($bl.HasAlignedBase) {
                        Write-Host ('  检测到同频初始对齐基线: ' + (Format-CO $bl.AlignedCO)) -ForegroundColor Yellow
                        $realign = (Read-SafeLine '  回车=沿用该基线 | R=重新对齐 | 0=取消').ToUpperInvariant()
                        if ($realign -eq '0') { continue }
                        if ($realign -eq 'R') {
                            $ao = Read-AlignOptions $effectiveFmax
                            $autoStartCO = Invoke-AutoVidAlign -Cpu $cpu -AlignBaseWorstCO $ao.BaseWorstCO -AlignParkCO $ao.ParkCO
                            if ($null -ne $autoStartCO) { $fmaxCommitted = $true }
                        } elseif ($realign -eq '') {
                            $autoStartCO = [int[]]$bl.AlignedCO
                        } else { continue }
                    } else {
                        Write-Host "  当前 ${effectiveFmax} MHz 无匹配基线，将先执行分核电压对齐。" -ForegroundColor Cyan
                        $goAlign = (Read-SafeLine '  确认开始对齐并自动寻优？(Y/回车=开始，0=取消)').ToUpperInvariant()
                        if ($goAlign -eq '0') { continue }
                        $ao = Read-AlignOptions $effectiveFmax
                        $autoStartCO = Invoke-AutoVidAlign -Cpu $cpu -AlignBaseWorstCO $ao.BaseWorstCO -AlignParkCO $ao.ParkCO
                        if ($null -ne $autoStartCO) { $fmaxCommitted = $true }
                    }

                    if ($null -ne $autoStartCO) {
                        $pipeRes = Invoke-AutoTunePipeline -Cpu $cpu -InitCO ([int[]]$autoStartCO) -TargetMHz $tFreq -STest 'BKT' -SIters $ScreenIters -FMin $FinalMinutes -StepVal $Step
                        if ($pipeRes -ne 'CANCELLED') { $fmaxCommitted = $true }
                    }
                } catch {
                    if (Test-IsReturnMainError $_) { continue }
                    Write-SyncLog ('MENU1_ERROR: ' + $_.Exception.Message) ([ConsoleColor]::Red)
                } finally {
                    if ($fmaxChanged -and -not $fmaxCommitted) {
                        [void](Restore-FMaxToBefore -Cpu $cpu -BeforeMHz $origFmax)
                    }
                }
                Wait-ReturnPrompt "`n按回车返回主菜单"
            }
            '2' {
                $origFmax = [uint32]$curFmax
                $fmaxChanged = $false
                $fmaxCommitted = $false
                try {
                    Write-Host ''
                    $fmaxReq = Read-AndVerifyFmaxInput -Cpu $cpu -LabelPrefix '对齐前目标 Fmax MHz' -CurrentFmax $curFmax
                    $effFmax = $fmaxReq.AppliedMHz
                    $fmaxChanged = $fmaxReq.Changed
                    $ao = Read-AlignOptions $effFmax
                    $alignRes = Invoke-AutoVidAlign -Cpu $cpu -AlignBaseWorstCO $ao.BaseWorstCO -AlignParkCO $ao.ParkCO
                    if ($null -ne $alignRes) { $fmaxCommitted = $true }
                } catch {
                    if (Test-IsReturnMainError $_) { continue }
                    Write-SyncLog ('MENU2_ERROR: ' + $_.Exception.Message) ([ConsoleColor]::Red)
                } finally {
                    if ($fmaxChanged -and -not $fmaxCommitted) {
                        [void](Restore-FMaxToBefore -Cpu $cpu -BeforeMHz $origFmax)
                    }
                }
                Wait-ReturnPrompt "`n按回车返回主菜单"
            }
            '3' {
                while ($true) {
                    Clear-Host
                    $curFmax = 0
                    $curCO = @()
                    try {
                        $curFmax = $cpu.GetFMax()
                        $curCO   = Read-AllCO $cpu
                    } catch {
                        Write-SyncLog ('MENU3_READ_ERROR: ' + $_.Exception.Message) ([ConsoleColor]::Red)
                        Wait-ReturnPrompt '按回车返回主菜单'
                        break
                    }
                    Write-Host '================ 自动稳定性测试 ================' -ForegroundColor Cyan
                    Write-Host ("  当前: ${curFmax} MHz | " + (Format-CO $curCO)) -ForegroundColor DarkGray
                    Write-Host '------------------------------------------------'
                    Write-Host "  [1] 仅测试当前参数稳定性（BKT ${ScreenIters}轮 + AIDA64 ${FinalMinutes}分钟，不改负压）"
                    Write-Host '  [2] 寻找极限负压稳定性测试（跳过对齐，从当前参数继续往下测）'
                    Write-Host '  [0] 返回主菜单'
                    Write-Host '------------------------------------------------'
                    try {
                        $stabSub = Read-SafeLine '请选择 [0-2]'
                    } catch {
                        if (Test-IsReturnMainError $_) { break }
                        throw
                    }
                    try {
                        switch ($stabSub) {
                            '1' {
                                $svRes = Invoke-StabilityVerifyOnly -Cpu $cpu -SIters $ScreenIters -FMin $FinalMinutes -HbSec $HeartbeatSec
                                if ($svRes -eq 'ABORTED' -or $svRes -eq 'CANCELLED') { $stabSub = '0'; break }
                                Wait-ReturnPrompt "`n按回车继续"
                            }
                            '2' {
                                $pRes = Invoke-AutoTunePipeline -Cpu $cpu -InitCO ([int[]]$curCO) -TargetMHz 0 -STest 'BKT' -SIters $ScreenIters -FMin $FinalMinutes -StepVal $Step
                                if ($pRes -eq 'ABORTED' -or $pRes -eq 'CANCELLED') { $stabSub = '0'; break }
                                Wait-ReturnPrompt "`n按回车继续"
                            }
                            '0' { break }
                            default { Write-Host '无效输入。' -ForegroundColor Red; Start-Sleep -Seconds 1 }
                        }
                    } catch {
                        if (Test-IsReturnMainError $_) { break }
                        Write-SyncLog ('MENU3_ERROR: ' + $_.Exception.Message) ([ConsoleColor]::Red)
                        Wait-ReturnPrompt "`n操作出错，按回车继续"
                    }
                    if ($stabSub -eq '0') { break }
                }
            }
            '4' {
                while ($true) {
                    Clear-Host
                    $curFmax = 0
                    $curCO = @()
                    try {
                        $curFmax = $cpu.GetFMax()
                        $curCO   = Read-AllCO $cpu
                    } catch {
                        Write-SyncLog ('MENU4_READ_ERROR: ' + $_.Exception.Message) ([ConsoleColor]::Red)
                        Wait-ReturnPrompt '按回车返回主菜单'
                        break
                    }
                    Write-Host '================ 自定义模式 ================' -ForegroundColor Yellow
                    Write-Host ("  当前: ${curFmax} MHz | " + (Format-CO $curCO)) -ForegroundColor DarkGray
                    Write-Host '--------------------------------------------'
                    Write-Host '  [1] 自定参数跑自动调优（自选测试项目、轮数和调整幅度）'
                    Write-Host '  [2] 手动改频率或各核负压'
                    Write-Host '  [3] 切换以前保存的参数方案'
                    Write-Host '  [4] 单独跑一次 AIDA64 烤机（CPU + FPU + Cache）'
                    Write-Host '  [5] 查看最近的运行记录'
                    Write-Host '  [6] 查看历史失败记录'
                    Write-Host '  [0] 返回主菜单'
                    Write-Host '--------------------------------------------'
                    try {
                        $sub = Read-SafeLine '请选择 [0-6]'
                    } catch {
                        if (Test-IsReturnMainError $_) { break }
                        throw
                    }

                    try {
                        switch ($sub) {
                            '1' {
                                $origFmax = [uint32]$curFmax
                                $fmaxChanged = $false
                                $fmaxCommitted = $false
                                try {
                                    $fmaxReq = Read-AndVerifyFmaxInput -Cpu $cpu -LabelPrefix '1) 目标频率 Fmax MHz' -CurrentFmax $curFmax
                                    $tFreq = $fmaxReq.TargetMHz
                                    $curFmax = $fmaxReq.AppliedMHz
                                    $fmaxChanged = $fmaxReq.Changed
                                    $activeFmax = $curFmax
                                    $sel = Select-COInteractive -CurFmax $activeFmax -CurCO $curCO -Title '2) 选择起始 CO'
                                    if ($null -eq $sel) { break }
                                    $initCO = [int[]]$sel.CO
                                    if ($null -ne $sel.FmaxMHz) {
                                        $synced = Confirm-FmaxSync -Cpu $cpu -CurrentFmax $activeFmax -SelectedFmax ([int]$sel.FmaxMHz)
                                        if ($synced -gt 0) { $tFreq = $synced }
                                    }
                                    $sTest = Read-ScreenTestChoice -DefaultTest $ScreenTest
                                    $inSIters = Read-IntInRange "4) 每档测试轮数（不含第0轮自检）[默认 $ScreenIters, 范围 1~200]" 1 200 -AllowEmpty
                                    $sIters = if ($null -eq $inSIters) { $ScreenIters } else { [int]$inSIters }
                                    $inFMin = Read-IntInRange "5) AIDA64 烤机时长（分钟）[默认 $FinalMinutes, 范围 1~1440]" 1 1440 -AllowEmpty
                                    $fMin = if ($null -eq $inFMin) { $FinalMinutes } else { [int]$inFMin }
                                    $inStep = Read-IntInRange "6) 每次调整幅度 [默认 $Step, 范围 1~20]" 1 20 -AllowEmpty
                                    $st = if ($null -eq $inStep) { $Step } else { [int]$inStep }
                                    Write-Host ''
                                    Write-Host ('  即将开始: 目标={0} MHz | CO={1} | 快测={2}({3}轮) | 烤机=AIDA64({4}m) | 调整幅度={5}' -f $(if($tFreq -gt 0){$tFreq}else{$curFmax}), (Format-CO $initCO), $sTest, $sIters, $fMin, $st) -ForegroundColor Yellow
                                    $go = (Read-SafeLine '确认开跑？输入 Y 开始').ToUpperInvariant()
                                    if ($go -eq 'Y') {
                                        $pipeRes = Invoke-AutoTunePipeline -Cpu $cpu -InitCO $initCO -TargetMHz $tFreq -STest $sTest -SIters $sIters -FMin $fMin -StepVal $st
                                        if ($pipeRes -ne 'CANCELLED') { $fmaxCommitted = $true }
                                        if ($pipeRes -eq 'ABORTED' -or $pipeRes -eq 'CANCELLED') { $sub = '0'; break }
                                        Wait-ReturnPrompt "`n流程结束，按回车继续"
                                    }
                                } finally {
                                    if ($fmaxChanged -and -not $fmaxCommitted) {
                                        [void](Restore-FMaxToBefore -Cpu $cpu -BeforeMHz $origFmax)
                                    }
                                }
                            }
                            '2' {
                                $fmaxReq = Read-AndVerifyFmaxInput -Cpu $cpu -LabelPrefix '新目标频率 Fmax MHz' -CurrentFmax $curFmax
                                $curFmax = $fmaxReq.AppliedMHz
                                $sel = Select-COInteractive -CurFmax $curFmax -CurCO $curCO -Title "修改 $($script:CoreCount) 核 CO"
                                if ($null -ne $sel) {
                                    if ($null -ne $sel.FmaxMHz) {
                                        [void](Confirm-FmaxSync -Cpu $cpu -CurrentFmax $curFmax -SelectedFmax ([int]$sel.FmaxMHz) -ApplyImmediately)
                                    }
                                    [void](Set-AllCOVerified $cpu ([int[]]$sel.CO))
                                }
                                Wait-ReturnPrompt '按回车继续'
                            }
                            '3' {
                                $chosen = Select-ProfileInteractive -CurFmax $curFmax -CurCO $curCO
                                if ($null -ne $chosen) {
                                    $origFmax = [uint32]$curFmax
                                    $syncedFmax = Confirm-FmaxSync -Cpu $cpu -CurrentFmax $curFmax -SelectedFmax ([int]$chosen.FmaxMHz) -ApplyImmediately
                                    $coApplied = $false
                                    try {
                                        [void](Set-AllCOVerified $cpu ([int[]]$chosen.CO))
                                        $coApplied = $true
                                    } finally {
                                        if ($syncedFmax -gt 0 -and -not $coApplied) {
                                            [void](Restore-FMaxToBefore -Cpu $cpu -BeforeMHz $origFmax)
                                        }
                                    }
                                }
                                Wait-ReturnPrompt '按回车继续'
                            }
                            '4' {
                                $inMin = Read-IntInRange "AIDA64 三项终测时长（分钟）[默认 $FinalMinutes, 范围 1~1440]" 1 1440 -AllowEmpty
                                $m = if ($null -eq $inMin) { $FinalMinutes } else { [int]$inMin }
                                $checkedCO = Confirm-FreezeRiskIfAny -TargetFmax $curFmax -TargetCO $curCO -StageLabel 'AIDA64 三项终测'
                                if ($null -eq $checkedCO) { break }
                                if ((Format-CO $checkedCO) -ne (Format-CO $curCO)) {
                                    $curCO = Set-AllCOVerified $cpu ([int[]]$checkedCO)
                                }
                                [void][PowerKeepAwake]::SetThreadExecutionState([PowerKeepAwake]::ES_CONTINUOUS -bor [PowerKeepAwake]::ES_SYSTEM_REQUIRED)
                                $aidaSoloRes = 'FAIL'
                                try { $aidaSoloRes = Run-AidaFinal -Round 1 -FmaxMHz $curFmax -CO $curCO -DurationMin $m }
                                finally { [void][PowerKeepAwake]::SetThreadExecutionState([PowerKeepAwake]::ES_CONTINUOUS) }
                                if ($aidaSoloRes -eq 'ABORTED') { $sub = '0'; break }
                                Wait-ReturnPrompt "`n测试结束，按回车继续"
                            }
                            '5' {
                                if (Test-Path -LiteralPath $LogPath) { Get-Content -LiteralPath $LogPath -Tail 25 -Encoding UTF8 } else { Write-Host '暂无主日志。' }
                                if (Test-Path -LiteralPath $FallbackLog) {
                                    Write-Host '--- 备用日志 (autotune_fallback.log) ---' -ForegroundColor Yellow
                                    Get-Content -LiteralPath $FallbackLog -Tail 10 -Encoding UTF8
                                }
                                Wait-ReturnPrompt "`n按回车继续"
                            }
                            '6' {
                                if (Test-Path -LiteralPath $CrashLogPath) { Get-Content -LiteralPath $CrashLogPath -Tail 30 -Encoding UTF8 } else { Write-Host '暂无测试失败记录。' }
                                Wait-ReturnPrompt "`n按回车继续"
                            }
                            '0' { break }
                        }
                    } catch {
                        if (Test-IsReturnMainError $_) { break }
                        Write-SyncLog ('MENU4_ERROR: ' + $_.Exception.Message) ([ConsoleColor]::Red)
                        Wait-ReturnPrompt "`n操作出错，按回车继续"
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
    Set-CtrlCIntercept $false -Force
    [SteadyMemLoader]::Stop()
    if ($script:AidaLaunchedByTool) {
        Stop-Process -Name 'aida64' -Force -ErrorAction SilentlyContinue
    }
    [void][PowerKeepAwake]::SetThreadExecutionState([PowerKeepAwake]::ES_CONTINUOUS)
    if ($null -ne $cpu) { try { $cpu.Dispose() } catch {} }
    if ($hasMutex -and $null -ne $mutex) { try { $mutex.ReleaseMutex() } catch {} }
    if ($null -ne $mutex) { try { $mutex.Dispose() } catch {} }
}

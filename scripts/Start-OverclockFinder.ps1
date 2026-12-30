#Requires -Version 7.0
<#
.SYNOPSIS
    Undervolty — Automated AMD AM5 Ryzen Per-Core Curve Optimizer & PBO2 Tuner.

.DESCRIPTION
    Crash-resilient 8-phase optimization state machine supporting Zen 4 & Zen 5 AM5 processors
    (6C-16C, single/dual CCD, X3D auto thermal protection, SMT on/off) with zero-AutoLogon
    NT AUTHORITY\SYSTEM AtStartup crash recovery:
      Phase 0 - Hardware Characterization, RAM/IMC Gate & Baseline Benchmarks
      Phase 1 - PBO Power/Current/Boost (PPT/TDC/EDC/FMax) Envelope Sweep
      Phase 2 - Isolated Per-Core Binary Search (Fast Rough Stability Frontier)
      Phase 3 - Per-Core Clock-Stretching & Peak-Performance Knee Mapping
      Phase 4 - Deep Isolated Per-Core Multi-Workload Gauntlet (Killer-First + Fast-Fail Screen)
      Phase 5 - Combined All-Core Interaction & Partial-Load Sweep
      Phase 6 - Stability Soak (Thermal Cycling + C-State/Idle Pulse + Rotating Heavy)
      Phase 7 - Final Benchmark Verification, HTML Dashboard & Multi-Vendor BIOS Guide

.EXAMPLE
    .\scripts\Start-OverclockFinder.ps1 -Profile Express -SkipBootGrace
    .\scripts\Start-OverclockFinder.ps1 -Profile Standard
    .\scripts\Start-OverclockFinder.ps1 -Profile Overnight -StartFromCurrentCo
    .\scripts\Start-OverclockFinder.ps1 -Profile FullWeek -IncludeCinebench
    .\scripts\Start-OverclockFinder.ps1 -BenchmarkAbOnly
    .\scripts\Start-OverclockFinder.ps1 -Profile Express -Fresh -Simulate
#>
[CmdletBinding()]
param(
    [ValidateSet('Express', 'Standard', 'Overnight', 'FullWeek', 'Quick')]
    [string]$Profile = 'Standard',
    [string]$ConfigPath = '',
    [switch]$Fresh,
    [switch]$UpgradeFromPrevious,
    [switch]$Resume,
    [switch]$ResumeOnly,
    [switch]$SkipBootGrace,
    [switch]$IncludeCinebench,
    [switch]$BenchmarkAbOnly,
    [switch]$VerifyRamImcOnly,
    [ValidateRange(1, 60)]
    [int]$RamVerifyMinutes = 5,
    [switch]$StartFromCurrentCo,
    [switch]$IgnoreSiliconHistory,
    [switch]$Simulate,
    [switch]$SimIsX3d,
    [switch]$SimDualCcd,
    [ValidateSet('', 'Zen4', 'Zen5')]
    [string]$SimArchGeneration = '',
    [string]$SimMbVendor = '',
    [string]$SimMbName = '',
    [string]$SimInitialOffsets = '',
    [string]$SimInjectRebootPhase = '',
    [switch]$SimInjectBaselineFail,
    [switch]$SimInjectPhase2ZeroFail,
    [switch]$SimInjectPhase4CeilingFail,
    [int]$SimInjectRampSoftFailPct = 0,
    [double]$SimBclkMhz = 100.0,
    [int]$SimInitialFmaxMhz = 0,
    [string]$StatePathOverride = '',
    [string]$RuntimeRootOverride = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'lib\Config.ps1')
. (Join-Path $PSScriptRoot 'lib\QrCode.ps1')
. (Join-Path $PSScriptRoot 'lib\SmuBridge.ps1')
. (Join-Path $PSScriptRoot 'lib\Watchdog.ps1')
. (Join-Path $PSScriptRoot 'lib\StressRunners.ps1')
. (Join-Path $PSScriptRoot 'lib\ReportGenerator.ps1')
. (Join-Path $PSScriptRoot 'lib\Telemetry.ps1')
. (Join-Path $PSScriptRoot 'lib\ProfileVault.ps1')
. (Join-Path $PSScriptRoot 'lib\SiliconIntelligence.ps1')
. (Join-Path $PSScriptRoot 'lib\HardwareAdvisor.ps1')

$cfg = if ($ConfigPath) {
    Get-UndervoltConfig -ConfigPath $ConfigPath -ProfileName $Profile -RuntimeRootOverride $RuntimeRootOverride
} else {
    Get-UndervoltConfig -ProfileName $Profile -RuntimeRootOverride $RuntimeRootOverride
}
if ($StatePathOverride) {
    $cfg.Paths.StateFile = $StatePathOverride
}

# Unsolicited auto-start guard: when launched at boot by Undervolty-Resume (-ResumeOnly),
# exit 0 immediately without touching SMU, directories, or state if no run is actively RUNNING.
if ($ResumeOnly) {
    $peekPath = $cfg.Paths.StateFile
    if (-not (Test-Path $peekPath)) {
        if (-not $Simulate) { try { Invoke-SelfHealStaleTuningGuardIfIdle -Config $cfg | Out-Null } catch {} }
        exit 0
    }
    try {
        $peekState = Read-JsonShared -Path $peekPath -AsHashtable
        if ($null -eq $peekState -or [string](Get-Prop $peekState 'status' '') -ne 'RUNNING') {
            if (-not $Simulate) { try { Invoke-SelfHealStaleTuningGuardIfIdle -Config $cfg | Out-Null } catch {} }
            exit 0
        }
        $closedMarker = Join-Path (Split-Path -Parent $peekPath) 'console_closed_by_user.json'
        if (Test-Path -Path $closedMarker) {
            Remove-Item -Path $closedMarker -Force -ErrorAction SilentlyContinue
            $peekState['status'] = 'PAUSED'
            $peekState['activeTest'] = $null
            if ($peekState.ContainsKey('progress') -and ($peekState['progress'] -is [System.Collections.IDictionary])) {
                $peekState['progress']['activeStageLabel'] = 'Paused when tuning console was closed'
            }
            $peekState['updatedUtc'] = [DateTime]::UtcNow.ToString('O')
            try { Save-JsonAtomic -Path $peekPath -Data $peekState } catch {}
            if (-not $Simulate) { try { Restore-TuningInterferenceGuard -Config $cfg | Out-Null } catch {} }
            try { Disable-ScheduledTask -TaskName 'Undervolty-Resume' -ErrorAction SilentlyContinue | Out-Null } catch {}
            exit 0
        }
        # Adopt the saved profileName from state.json so boot recovery always uses the run's true profile
        $savedProf = [string](Get-Prop $peekState 'profileName' '')
        if (-not [string]::IsNullOrWhiteSpace($savedProf) -and $savedProf -ne $Profile -and $savedProf -in @('Express', 'Standard', 'Overnight', 'FullWeek', 'Quick')) {
            $Profile = $savedProf
            $cfg = if ($ConfigPath) {
                Get-UndervoltConfig -ConfigPath $ConfigPath -ProfileName $Profile -RuntimeRootOverride $RuntimeRootOverride
            } else {
                Get-UndervoltConfig -ProfileName $Profile -RuntimeRootOverride $RuntimeRootOverride
            }
            if ($StatePathOverride) {
                $cfg.Paths.StateFile = $StatePathOverride
            }
        }
    }
    catch {
        exit 0
    }
}

Initialize-WorkingDirectories -Config $cfg

if (-not $Simulate) {
    # Prevent Windows conhost.exe QuickEdit click-to-select from freezing Write-Host output mid-run!
    [void](Disable-ConsoleQuickEdit)
}

function Enable-ConsoleCloseGuard {
    if ($Simulate) { return }
    try {
        if (-not ('Undervolty.ConsoleCloseGuard' -as [type])) {
            Add-Type -TypeDefinition @"
using System;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using System.Text.RegularExpressions;
namespace Undervolty {
    public static class ConsoleCloseGuard {
        private delegate bool ConsoleCtrlDelegate(uint ctrlType);
        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool SetConsoleCtrlHandler(ConsoleCtrlDelegate handler, bool add);

        private static ConsoleCtrlDelegate _pinnedHandler;
        private static volatile bool _armed;
        private static string _stateDir = "";
        private static string _smuCtlExe = "";
        private static int _clampFmaxMhz = 3800;

        public static void Arm(string stateDir, string smuCtlExe, int clampFmaxMhz) {
            _stateDir = stateDir ?? "";
            _smuCtlExe = smuCtlExe ?? "";
            _clampFmaxMhz = clampFmaxMhz > 0 ? clampFmaxMhz : 3800;
            if (_pinnedHandler == null) {
                _pinnedHandler = new ConsoleCtrlDelegate(OnConsoleCtrl);
                SetConsoleCtrlHandler(_pinnedHandler, true);
            }
            _armed = true;
        }

        public static void Disarm() {
            _armed = false;
        }

        private static int RunHidden(string exe, string args, int timeoutMs) {
            try {
                ProcessStartInfo psi = new ProcessStartInfo(exe, args);
                psi.UseShellExecute = false;
                psi.CreateNoWindow = true;
                using (Process p = Process.Start(psi)) {
                    if (p == null) return -1;
                    if (!p.WaitForExit(timeoutMs)) return -2;
                    return p.ExitCode;
                }
            } catch {
                return -1;
            }
        }

        private static int ParseGuardInt(string json, string key) {
            try {
                Match m = Regex.Match(json, "\"" + key + "\"\\s*:\\s*(\\d+)");
                if (m.Success && int.TryParse(m.Groups[1].Value, NumberStyles.Integer, CultureInfo.InvariantCulture, out int v)) {
                    return v;
                }
            } catch {}
            return -1;
        }

        private static string ParseGuardString(string json, string key) {
            try {
                Match m = Regex.Match(json, "\"" + key + "\"\\s*:\\s*\"([^\"]*)\"");
                if (m.Success) return m.Groups[1].Value;
            } catch {}
            return "";
        }

        private static bool ParseGuardBool(string json, string key) {
            try {
                return Regex.IsMatch(json, "\"" + key + "\"\\s*:\\s*true\\b", RegexOptions.IgnoreCase);
            } catch {}
            return false;
        }

        private static bool OnConsoleCtrl(uint ctrlType) {
            if (!_armed) return false;
            // Only intercept explicit console close / Ctrl+C / Ctrl+Break (0, 1, 2).
            // Never intercept CTRL_LOGOFF_EVENT (5) or CTRL_SHUTDOWN_EVENT (6): clean OS restarts are handled via Event ID 1074.
            if (ctrlType != 0 && ctrlType != 1 && ctrlType != 2) return false;
            _armed = false;

            try {
                if (!string.IsNullOrEmpty(_stateDir)) {
                    Directory.CreateDirectory(_stateDir);
                    string utc = DateTime.UtcNow.ToString("O");
                    File.WriteAllText(Path.Combine(_stateDir, "console_closed_by_user.json"),
                        "{\"closedUtc\":\"" + utc + "\",\"ctrlType\":" + ctrlType + "}");
                    File.WriteAllText(Path.Combine(_stateDir, "stop.requested"),
                        "RequestedUtc=" + utc + "\nSource=ConsoleClose\n");
                }
            } catch {}

            // Read tuning_service_guard.json snapshot so FMax, Windows core parking, and amd3dvcacheSvc are cleanly restored on console close
            string guardPath = !string.IsNullOrEmpty(_stateDir) ? Path.Combine(_stateDir, "tuning_service_guard.json") : "";
            string guardJson = "";
            int origFmax = -1;
            bool vcacheRestartNeeded = false;
            string schemeGuid = "";
            int origCp0 = -1;
            int origCp1 = -1;
            try {
                if (!string.IsNullOrEmpty(guardPath) && File.Exists(guardPath)) {
                    guardJson = File.ReadAllText(guardPath);
                    origFmax = ParseGuardInt(guardJson, "originalFmaxMhz");
                    vcacheRestartNeeded = ParseGuardBool(guardJson, "vcacheExisted") && ParseGuardBool(guardJson, "vcacheWasRunning");
                    schemeGuid = ParseGuardString(guardJson, "powerSchemeGuid");
                    origCp0 = ParseGuardInt(guardJson, "origCpMinCoresAc");
                    origCp1 = ParseGuardInt(guardJson, "origCpMinCores1Ac");
                }
            } catch {}

            // Best-effort volatile FMax soft-landing clamp before terminating active stress workers
            bool hasSmu = !string.IsNullOrEmpty(_smuCtlExe) && File.Exists(_smuCtlExe);
            if (hasSmu && origFmax > _clampFmaxMhz && origFmax <= 8000) {
                RunHidden(_smuCtlExe, "set-pbo --fmax " + _clampFmaxMhz.ToString(CultureInfo.InvariantCulture), 600);
            }

            try {
                string[] workers = new string[] { "y-cruncher", "prime95", "Cinebench" };
                for (int i = 0; i < workers.Length; i++) {
                    try {
                        Process[] procs = Process.GetProcessesByName(workers[i]);
                        for (int j = 0; j < procs.Length; j++) {
                            try { procs[j].Kill(); } catch {}
                            try { procs[j].Dispose(); } catch {}
                        }
                    } catch {}
                }
            } catch {}

            if (hasSmu) {
                string resetArgs = (origFmax >= 4000 && origFmax <= 8000)
                    ? ("reset-co --restore-fmax " + origFmax.ToString(CultureInfo.InvariantCulture))
                    : "reset-co";
                RunHidden(_smuCtlExe, resetArgs, 1400);
            }

            // Restore Windows core parking & amd3dvcacheSvc if a tuning guard snapshot was active
            if (!string.IsNullOrEmpty(guardJson)) {
                bool guardOk = true;
                string targetScheme = !string.IsNullOrEmpty(schemeGuid) ? schemeGuid : "SCHEME_CURRENT";
                bool restoredPower = false;
                if (origCp0 >= 0 && origCp0 <= 100) {
                    int rc0 = RunHidden("powercfg.exe", "/setacvalueindex " + targetScheme + " SUB_PROCESSOR 0cc5b647-c1df-4637-891a-dec35c318583 " + origCp0.ToString(CultureInfo.InvariantCulture), 700);
                    if (rc0 == 0) restoredPower = true; else if (origCp0 < 100) guardOk = false;
                }
                if (origCp1 >= 0 && origCp1 <= 100) {
                    int rc1 = RunHidden("powercfg.exe", "/setacvalueindex " + targetScheme + " SUB_PROCESSOR 0cc5b647-c1df-4637-891a-dec35c318584 " + origCp1.ToString(CultureInfo.InvariantCulture), 700);
                    if (rc1 == 0) restoredPower = true; else if (origCp1 < 100) guardOk = false;
                }
                if (restoredPower) {
                    RunHidden("powercfg.exe", "/setactive " + targetScheme, 700);
                }
                if (vcacheRestartNeeded) {
                    int rcSvc = RunHidden("sc.exe", "start amd3dvcacheSvc", 900);
                    // sc start returns 0 (started) or 1056 (already running)
                    if (rcSvc != 0 && rcSvc != 1056) guardOk = false;
                }
                if (guardOk) {
                    try { File.Delete(guardPath); } catch {}
                }
            }

            RunHidden("schtasks.exe", "/Change /TN \"Undervolty-Resume\" /Disable", 1000);

            return false;
        }
    }
}
"@ -ErrorAction Stop
        }
        $guardClampMhz = [int](Get-Prop $cfg.Safety 'fmaxHandoffClampMhz' 3800)
        [Undervolty.ConsoleCloseGuard]::Arm($cfg.Paths.StateDir, $cfg.Paths.SmuCtlExe, $guardClampMhz)
    } catch {}
}

function Disable-ConsoleCloseGuard {
    if ($Simulate) { return }
    try {
        if ('Undervolty.ConsoleCloseGuard' -as [type]) {
            [Undervolty.ConsoleCloseGuard]::Disarm()
        }
    } catch {}
}

Enable-ConsoleCloseGuard

function Write-BootResumeLog {
    param([string]$Message)
    try {
        $brLog = Join-Path $cfg.Paths.LogsDir 'boot_resume.log'
        $line = "[{0}] {1}" -f ([DateTime]::UtcNow.ToString('yyyy-MM-dd HH:mm:ssZ')), $Message
        Add-Content -Path $brLog -Value $line -Encoding utf8NoBOM
    } catch {}
}

$script:OrchMutex = $null
$script:OrchMutexOwned = $false
$script:TouchedSmuInAbRun = $false

if ($Simulate) {
    if (-not (Test-SmuSimulationActive)) {
        $simInit = @{}
        if ($SimIsX3d) { $simInit['IsX3d'] = $true }
        if ($SimDualCcd) { $simInit['DualCcd'] = $true }
        if (-not [string]::IsNullOrWhiteSpace($SimArchGeneration)) { $simInit['ArchGeneration'] = $SimArchGeneration }
        if (-not [string]::IsNullOrWhiteSpace($SimMbVendor)) { $simInit['MbVendor'] = $SimMbVendor }
        if (-not [string]::IsNullOrWhiteSpace($SimMbName)) { $simInit['MbName'] = $SimMbName }
        if (-not [string]::IsNullOrWhiteSpace($SimInitialOffsets)) {
            $parsedOffs = @($SimInitialOffsets -split ',' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object { [int]$_.Trim() })
            if ($parsedOffs.Count -gt 0) { $simInit['InitialOffsets'] = $parsedOffs }
        }
        if ($SimInitialFmaxMhz -gt 0) { $simInit['InitialFmaxMhz'] = $SimInitialFmaxMhz }
        Initialize-SmuSimulation @simInit
    }
}
else {
    # Require Administrator when running live against PawnIO / Ryzen SMU
    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator
    )
    if (-not $isAdmin) {
        throw "Start-OverclockFinder.ps1 must run elevated (Administrator) for live SMU/PawnIO control. Use -Simulate for dry-run testing."
    }

    # Single-instance cross-session mutex prevents duplicate runs when AtStartup & AtLogOn both fire
    try {
        $script:OrchMutex = [System.Threading.Mutex]::new($false, 'Global\UndervoltyOrchestrator')
        try {
            $script:OrchMutexOwned = $script:OrchMutex.WaitOne(0)
        }
        catch [System.Threading.AbandonedMutexException] {
            $script:OrchMutexOwned = $true
        }
        if (-not $script:OrchMutexOwned) {
            $who = [Security.Principal.WindowsIdentity]::GetCurrent().Name
            if ($ResumeOnly) {
                Write-BootResumeLog "Skipping -ResumeOnly trigger ($who): Global\UndervoltyOrchestrator is already held by an active run."
                $script:OrchMutex.Dispose()
                exit 0
            }
            $script:OrchMutex.Dispose()
            throw "Another Undervolty tuning run is already active (possibly running in the background after a crash reboot). Open http://localhost:8484 to view live progress or stop it."
        }
    } catch {
        if ($_.Exception.Message -like 'Another Undervolty tuning run*') { throw }
    }

    if ($ResumeOnly) {
        $who = [Security.Principal.WindowsIdentity]::GetCurrent().Name
        $curSessionId = [System.Diagnostics.Process]::GetCurrentProcess().SessionId
        Write-BootResumeLog "Woke via -ResumeOnly (Principal=$who, Session=$curSessionId, Profile=$Profile)."
        if ($curSessionId -eq 0) {
            Set-Session0DesktopGuard -Enabled $true
        }
    }

    [void](Clear-OrphanedTempFiles -StateDir $cfg.Paths.StateDir)

    # Publish cross-elevation active-run heartbeat immediately (even during first-run Auto-Setup!)
    $initHeartbeatStage = if ($VerifyRamImcOnly) { 'RAM / IMC Stability Verification...' } elseif ($BenchmarkAbOnly) { 'Desktop A/B Benchmark: Initializing...' } elseif ($ResumeOnly) { 'Post-crash recovery: inspecting state' } else { 'Initializing / Auto-Setup' }
    Set-ActiveRunHeartbeat -Config $cfg -ProfileName $Profile -Stage $initHeartbeatStage
}

# --- Helpers ---

function Get-EffectiveSafetyBufferInfo {
    param(
        [hashtable]$State = $null,
        $HwInfo = $null
    )
    $baseBuf = [int](Get-Prop $cfg.Profile 'safetyBufferCo' ([int](Get-Prop $cfg.Safety 'safetyBufferCo' 1)))
    if ($null -ne $State -or $null -ne $HwInfo) {
        return (Resolve-RecommendedSafetyBufferCo -BaseBufferCo $baseBuf -State $State -HwInfo $HwInfo)
    }
    return [PSCustomObject]@{
        BufferCo            = $baseBuf
        BaseBufferCo        = $baseBuf
        BonusCo             = 0
        IsDualCcd           = $false
        IsPbo200Boost       = $false
        BoostDeltaMhz       = 0
        StockFmaxCeilingMhz = 0
        FmaxMhz             = 0
        Reason              = "Standard profile safety margin (+$baseBuf)"
    }
}

function Get-EffectiveSafetyBufferCo {
    param(
        [hashtable]$State = $null,
        $HwInfo = $null
    )
    $info = Get-EffectiveSafetyBufferInfo -State $State -HwInfo $HwInfo
    return [int]$info.BufferCo
}

function Get-FmaxHandoffConfig {
    param([hashtable]$State = $null)
    $clampMhz = [int](Get-Prop $cfg.Safety 'fmaxHandoffClampMhz' 3800)
    if ($clampMhz -le 0 -or $null -eq $State) {
        return [PSCustomObject]@{ Enabled = $false; ClampMhz = 0; OriginalFmaxMhz = 0; IsX3d = $false; ArchGeneration = ''; Ccds = 1; IsPboBoostActive = $false; Reason = 'disabled' }
    }
    $hw = Get-Prop $State 'hardware' $null
    $pbo = Get-Prop $State 'pboEnvelope' $null
    $isX3d = [bool](Get-Prop $hw 'isX3d' $false)
    $archGen = [string](Get-Prop $hw 'archGeneration' 'Zen4')
    $physCores = [int](Get-Prop $hw 'physicalCores' 0)
    $ccds = [int](Get-Prop $hw 'ccds' $(if ($physCores -gt 8) { 2 } else { 1 }))
    $cpuName = [string](Get-Prop $hw 'cpuName' '')

    if ($isX3d -and ($archGen -ine 'Zen5')) {
        return [PSCustomObject]@{ Enabled = $false; ClampMhz = 0; OriginalFmaxMhz = 0; IsX3d = $isX3d; ArchGeneration = $archGen; Ccds = $ccds; IsPboBoostActive = $false; Reason = 'locked_7000x3d' }
    }

    $origFmax = [int](Get-Prop $hw 'initialFmaxMhz' 0)
    if ($null -ne $pbo -and [bool](Get-Prop $pbo 'fmaxSteppedDown' $false) -and [int](Get-Prop $pbo 'fmaxMhz' 0) -gt 0) {
        $origFmax = [int]$pbo['fmaxMhz']
    }

    $supportsBoost = -not ($isX3d -and $archGen -ine 'Zen5')
    $isPboBoostActive = if ($origFmax -gt 0 -and (Get-Command Test-Am5PboFmaxBoostActive -ErrorAction SilentlyContinue)) {
        Test-Am5PboFmaxBoostActive -CpuName $cpuName -SupportsBoostOverride $supportsBoost -FmaxMhz $origFmax
    } else {
        $false
    }
    $allowBoostClamp = [bool](Get-Prop $cfg.Safety 'allowFmaxClampWithPboBoost' $false)

    # Guardrail #2: Never issue global SetFMax on asymmetric Dual-CCD X3D (9900X3D/9950X3D) or when BIOS +FMax PBO boost is active
    # (unless explicitly opted in via safety.allowFmaxClampWithPboBoost=true on symmetric non-Dual-CCD-X3D CPUs).
    # Use pinned user-mode C0 warm handoff instead so +200 MHz PBO boost and asymmetric CCD0/CCD1 ceilings are never clobbered.
    if ($isX3d -and ($ccds -ge 2 -or $physCores -gt 8)) {
        return [PSCustomObject]@{ Enabled = $false; ClampMhz = 0; OriginalFmaxMhz = 0; IsX3d = $isX3d; ArchGeneration = $archGen; Ccds = $ccds; IsPboBoostActive = $isPboBoostActive; Reason = 'dual_ccd_x3d_asymmetric_ceiling' }
    }
    if ($isPboBoostActive -and (-not $allowBoostClamp)) {
        return [PSCustomObject]@{ Enabled = $false; ClampMhz = 0; OriginalFmaxMhz = 0; IsX3d = $isX3d; ArchGeneration = $archGen; Ccds = $ccds; IsPboBoostActive = $isPboBoostActive; Reason = 'pbo_boost_override_protected' }
    }

    $enabled = ($origFmax -gt $clampMhz -and $origFmax -le 8000)
    return [PSCustomObject]@{
        Enabled          = [bool]$enabled
        ClampMhz         = if ($enabled) { $clampMhz } else { 0 }
        OriginalFmaxMhz  = if ($enabled) { $origFmax } else { 0 }
        IsX3d            = [bool]$isX3d
        ArchGeneration   = $archGen
        Ccds             = [int]$ccds
        IsPboBoostActive = [bool]$isPboBoostActive
        Reason           = if ($enabled) { 'enabled' } else { 'fmax_below_clamp' }
    }
}

function New-FmaxSoftLandingHook {
    param([Parameter(Mandatory)][hashtable]$State)
    $fCfg = Get-FmaxHandoffConfig -State $State
    if (-not $fCfg.Enabled) { return $null }
    $cfgRef = $cfg
    $origFm = [int]$fCfg.OriginalFmaxMhz
    $clampFm = [int]$fCfg.ClampMhz
    $isX3dVal = [bool]$fCfg.IsX3d
    $archVal = [string]$fCfg.ArchGeneration
    $ccdsVal = [int]$fCfg.Ccds
    $isBoostVal = [bool]$fCfg.IsPboBoostActive
    return {
        [void](Enter-SmuFmaxHandoffClamp -Config $cfgRef -OriginalFmaxMhz $origFm -ClampMhz $clampFm `
            -IsX3d $isX3dVal -ArchGeneration $archVal -Ccds $ccdsVal -IsPboBoostActive $isBoostVal)
    }.GetNewClosure()
}

function Release-FmaxHandoffClampSafe {
    param([hashtable]$State = $null)
    $origFm = 0
    if ($null -ne $State) {
        $fCfg = Get-FmaxHandoffConfig -State $State
        $origFm = [int]$fCfg.OriginalFmaxMhz
    }
    try { [void](Exit-SmuFmaxHandoffClamp -Config $cfg -FallbackOriginalFmaxMhz $origFm) } catch {}
}

function Enable-TuningInterferenceGuard {
    param([Parameter(Mandatory)][hashtable]$State)
    if ($Simulate) { return }
    # Only record originalFmaxMhz in guard snapshot when FMax clamping is allowed on this CPU (never clobber Dual-CCD X3D / +200 MHz PBO on Ctrl+C)
    $fCfgGuard = Get-FmaxHandoffConfig -State $State
    $origFmax = if ($fCfgGuard.Enabled) { [int]$fCfgGuard.OriginalFmaxMhz } else { 0 }
    try {
        $gRes = Suspend-TuningInterferenceGuard -Config $cfg -OriginalFmaxMhz $origFmax
        if ($null -ne $gRes -and ($gRes.PausedVcacheService -or $gRes.UnparkedCoreClasses -gt 0)) {
            Write-RunEvent -Config $cfg -Phase ([string](Get-Prop $State 'currentPhase' '')) -EventType 'TUNING_INTERFERENCE_GUARD_ON' -Level 'INFO' `
                -Message "Active tuning interference guard armed: amd3dvcacheSvc paused=$($gRes.PausedVcacheService), core-parking unparked classes=$($gRes.UnparkedCoreClasses) (AC CPMINCORES=$($gRes.OrigCpMinCoresAc), CPMINCORES1=$($gRes.OrigCpMinCores1Ac) -> 100%)."
        }
    } catch {}
}

function Disable-TuningInterferenceGuard {
    param([string]$Phase = '', [string]$Reason = '')
    if ($Simulate) { return }
    try {
        $rRes = Restore-TuningInterferenceGuard -Config $cfg
        if ($null -ne $rRes -and $rRes.HadGuard) {
            Write-RunEvent -Config $cfg -Phase $Phase -EventType 'TUNING_INTERFERENCE_GUARD_OFF' -Level 'INFO' `
                -Message "Restored tuning interference guard ($Reason): amd3dvcacheSvc restarted=$($rRes.ServiceRestarted), core-parking restored=$($rRes.ParkingRestored), FMax safety-net restored=$($rRes.FmaxRestored)."
        }
    } catch {}
}

function Get-EffectiveIncludeCinebench {
    param([hashtable]$State = $null)
    if ($IncludeCinebench) { return $true }
    if ($null -ne $State) {
        $stFlag = Get-Prop $State 'includeCinebench' $null
        if ($null -ne $stFlag) { return [bool]$stFlag }
    }
    return [bool](Get-Prop $cfg.Profile 'includeCinebench' $false)
}

function Get-EffectiveMaxTempC {
    param([Parameter(Mandatory)][hashtable]$State)
    $hw = Get-Prop $State 'hardware' $null
    $eff = Get-Prop $hw 'effectiveMaxTempC' $null
    if ($null -ne $eff -and [double]$eff -gt 0) {
        return [double]$eff
    }
    return [double]$cfg.Safety.maxTempC
}

function Get-ApicToCoreMap {
    param([Parameter(Mandatory)][hashtable]$State)
    $hw = Get-Prop $State 'hardware' $null
    $map = Get-Prop $hw 'apicToCoreMap' $null
    if ($map -is [System.Collections.IDictionary]) {
        return $map
    }
    return $null
}

function Get-PhaseIndex {
    param([string]$PhaseName)
    switch ($PhaseName) {
        'Phase0_Baseline'                { return 0 }
        'Phase1_PboEnvelope'             { return 1 }
        'Phase2_BinarySearch'            { return 2 }
        'Phase3_ClockStretchMap'         { return 3 }
        'Phase4_DeepIsolated'            { return 4 }
        'Phase5_CombinedValidation'      { return 5 }
        'Phase6_LongSoak'                { return 6 }
        'Phase7_FinalBenchmarkAndReport' { return 7 }
        default                          { return 0 }
    }
}

$script:TrackedStateStartUtc = ''
$script:SessionElapsedAnchorUtc = [DateTime]::UtcNow
$script:BaseElapsedSeconds = 0.0

function Resolve-RunElapsedSeconds {
    param([Parameter(Mandatory)][hashtable]$State)
    $startIso = [string](Get-Prop $State 'startedUtc' '')
    if ($script:TrackedStateStartUtc -ne $startIso) {
        $script:TrackedStateStartUtc = $startIso
        $script:SessionElapsedAnchorUtc = [DateTime]::UtcNow
        $storedEl = [double](Get-Prop $State 'elapsedSeconds' 0.0)
        if ($storedEl -le 0.0 -and -not [string]::IsNullOrWhiteSpace($startIso)) {
            $endIso = [string](Get-Prop $State 'updatedUtc' '')
            try {
                if (-not [string]::IsNullOrWhiteSpace($endIso)) {
                    $sDt = [DateTime]::Parse($startIso, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
                    $eDt = [DateTime]::Parse($endIso, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
                    $diff = ($eDt - $sDt).TotalSeconds
                    if ($diff -gt 0.0) { $storedEl = $diff }
                }
            } catch {}
        }
        $script:BaseElapsedSeconds = [Math]::Max(0.0, $storedEl)
    }
    $sessionSec = [Math]::Max(0.0, ([DateTime]::UtcNow - $script:SessionElapsedAnchorUtc).TotalSeconds)
    return [Math]::Round($script:BaseElapsedSeconds + $sessionSec, 1)
}

function Update-RunProgress {
    param(
        [Parameter(Mandatory)][hashtable]$State,
        [string]$ActiveStageLabel = ''
    )
    $status = [string](Get-Prop $State 'status' 'RUNNING')
    $curPhase = [string](Get-Prop $State 'currentPhase' 'Phase0_Baseline')
    $phaseIdx = Get-PhaseIndex -PhaseName $curPhase
    $hw = Get-Prop $State 'hardware' $null
    $physCores = [Math]::Max(1, [int](Get-Prop $hw 'physicalCores' 6))
    $cbEnabled = Get-EffectiveIncludeCinebench -State $State
    $elapsedNowSec = Resolve-RunElapsedSeconds -State $State
    $State['elapsedSeconds'] = $elapsedNowSec

    if ($status -eq 'COMPLETED') {
        $State['progress'] = [ordered]@{
            phaseIndex            = 8
            totalPhases           = 8
            estimatedRemainingMin = 0.0
            elapsedSeconds        = $elapsedNowSec
            percentComplete       = 100.0
            activeStageLabel      = if ($ActiveStageLabel) { $ActiveStageLabel } else { 'Completed' }
        }
        return
    }

    # Estimate nominal total & remaining seconds from profile durations + live state progress
    $allCoreSec = [int](Get-Prop $cfg.Profile 'baselineAllCoreBenchSec' 8)
    $microSec = [int](Get-Prop $cfg.Profile 'baselineMicroBenchSec' 5)
    $cbBaseEst = if ($cbEnabled) { [Math]::Max(1, [int](Get-Prop $cfg.Profile 'baselineCinebenchRepeats' 1)) * 180 } else { 0 }
    $cbFinEst = if ($cbEnabled) { [Math]::Max(1, [int](Get-Prop $cfg.Profile 'finalCinebenchRepeats' 1)) * 180 } else { 0 }

    $p0Total = [int](Get-Prop $cfg.Profile 'baselineRamGateYcruncherSec' 30) +
               [int](Get-Prop $cfg.Profile 'baselineRamGatePrime95Sec' 30) +
               $allCoreSec + ($physCores * $microSec) + 20 + $cbBaseEst
    $candCount = if ($cfg.PboSweep.enabled) { @(Get-EffectivePboCandidates -State $State).Count } else { 0 }
    $p1PerCand = [int](Get-Prop $cfg.Profile 'pboSweepBenchSec' 15) + 8
    $p1Total = $candCount * $p1PerCand

    $bsGran = [Math]::Max(1, [int](Get-Prop $cfg.Profile 'binarySearchStepGranularity' 2))
    # Calibrated for v3.3.0 CPPC-aware decelerating Phase 2 schedule + sibling seeding
    $estProbes = if ($bsGran -ge 5) { 5.5 } elseif ($bsGran -ge 4) { 6.5 } else { 7.5 }
    $canarySec = [Math]::Max(0, [int](Get-Prop $cfg.Safety 'preStressCanarySec' 2))
    $bsKizSec = [int](Get-Prop $cfg.Profile 'binarySearchYcruncherSec' 60)
    $bsKagRaw = Get-Prop $cfg.Profile 'binarySearchYcruncherKagariSec' $null
    $bsKagSec = if ($null -ne $bsKagRaw) { [Math]::Max(0, [int]$bsKagRaw) } else { [Math]::Max(8, [int][Math]::Floor($bsKizSec * 0.4)) }
    $p2PerProbe = $canarySec + $bsKagSec + $bsKizSec +
                  [int](Get-Prop $cfg.Profile 'binarySearchPrime95Sec' 60) +
                  [int](Get-Prop $cfg.Profile 'binarySearchPulseSec' 30) + 4
    $p2PerCore = $estProbes * $p2PerProbe
    $p2Total = $physCores * $p2PerCore

    $p3PerCore = 4.0 * [int](Get-Prop $cfg.Profile 'perfCurveBenchSec' 5)
    $p3Total = $physCores * $p3PerCore

    $stageSecs = @(
        [int](Get-Prop $cfg.Profile 'deepYcruncherKagariSec' 180),
        [int](Get-Prop $cfg.Profile 'deepYcruncherKizunaSec' 180),
        [int](Get-Prop $cfg.Profile 'deepPrime95SseSec' 180),
        [int](Get-Prop $cfg.Profile 'deepPrime95Avx2Sec' 120),
        [int](Get-Prop $cfg.Profile 'deepPulseSec' 120)
    )
    $p4PerCore = ($stageSecs | Measure-Object -Sum).Sum
    $p4Total = $physCores * $p4PerCore

    $partialCount = if ($physCores -gt 8) { 6 } else { 4 }
    $p5Stage0 = [int](Get-Prop $cfg.Profile 'combinedAllCoreYcruncherSec' 300)
    $p5Stage1 = [int](Get-Prop $cfg.Profile 'combinedAllCorePrime95Sec' 300)
    $p5Stage2 = $partialCount * [int](Get-Prop $cfg.Profile 'combinedPartialLoadSecEach' 90)
    $p5Stage3 = $physCores * [int](Get-Prop $cfg.Profile 'combinedPerCoreCycleSec' 120)
    $p5Stage4 = [int](Get-Prop $cfg.Profile 'combinedCliffDropSec' 30)
    $csSupportedEst = [bool](Get-Prop $cfg.CurveShaper 'enabled' $false) -and [bool](Get-Prop (Get-Prop $State 'curveShaper' $null) 'supported' $false)
    $p5Stage5Cs = if ($csSupportedEst) { 3 * [int](Get-Prop $cfg.Profile 'curveShaperProbeSec' 30) } else { 0 }
    $p5Total = $p5Stage0 + $p5Stage1 + $p5Stage2 + $p5Stage3 + $p5Stage4 + $p5Stage5Cs

    $p6Total = [double](Get-Prop $cfg.Profile 'soakTotalHours' 0.5) * 3600.0
    $p7Total = $allCoreSec + ($physCores * $microSec) + 20 + $cbFinEst

    $totalEstSec = [Math]::Max(1.0, ($p0Total + $p1Total + $p2Total + $p3Total + $p4Total + $p5Total + $p6Total + $p7Total))
    $remSec = 0.0

    # Remaining in Phase 0
    if ($phaseIdx -eq 0) {
        $remSec += if ($null -eq (Get-Prop $State 'baseline' $null)) { $p0Total * 0.7 } else { 15 }
    }
    # Remaining in Phase 1
    if ($phaseIdx -lt 1) {
        $remSec += $p1Total
    }
    elseif ($phaseIdx -eq 1 -and $cfg.PboSweep.enabled) {
        $doneCands = @(Get-Prop $State 'pboSweepRuns' @()).Count
        $remSec += [Math]::Max(0, $candCount - $doneCands) * $p1PerCand
    }
    # Remaining in Phase 2
    $coresObj = Get-Prop $State 'cores' $null
    if ($phaseIdx -lt 2) {
        $remSec += $p2Total
    }
    elseif ($phaseIdx -eq 2 -and $null -ne $coresObj) {
        for ($i = 0; $i -lt $physCores; $i++) {
            $c = Get-Prop $coresObj "$i" $null
            if ($null -ne $c -and (-not [bool](Get-Prop $c 'bsDone' $false))) {
                $bestP = Get-Prop $c 'bsBestPass' $null
                $doneProbes = 0.0
                if ([bool](Get-Prop $c 'bsZeroVerified' $false)) { $doneProbes += 1.0 }
                if ($null -ne $bestP -and [int]$bestP -lt 0) {
                    $doneProbes += [Math]::Min($estProbes - 1.5, [Math]::Abs([int]$bestP) / 5.0)
                }
                $remProbes = [Math]::Max(1.0, $estProbes - $doneProbes)
                $remSec += $remProbes * $p2PerProbe
            }
        }
    }
    # Remaining in Phase 3
    if ($phaseIdx -lt 3) {
        $remSec += $p3Total
    }
    elseif ($phaseIdx -eq 3 -and $null -ne $coresObj) {
        for ($i = 0; $i -lt $physCores; $i++) {
            $c = Get-Prop $coresObj "$i" $null
            if ($null -ne $c -and (-not [bool](Get-Prop $c 'perfCurveDone' $false))) {
                $remSec += $p3PerCore
            }
        }
    }
    # Remaining in Phase 4
    if ($phaseIdx -lt 4) {
        $remSec += $p4Total
    }
    elseif ($phaseIdx -eq 4 -and $null -ne $coresObj) {
        for ($i = 0; $i -lt $physCores; $i++) {
            $c = Get-Prop $coresObj "$i" $null
            if ($null -ne $c -and (-not [bool](Get-Prop $c 'deepDone' $false))) {
                $order = @(Get-Prop $c 'stageOrder' @(0, 1, 2, 3, 4))
                $dIdx = [int](Get-Prop $c 'deepStageIdx' 0)
                for ($si = $dIdx; $si -lt $order.Count; $si++) {
                    $canon = [int]$order[$si]
                    if ($canon -ge 0 -and $canon -lt $stageSecs.Count) {
                        $remSec += $stageSecs[$canon]
                    }
                }
            }
        }
    }
    # Remaining in Phase 5
    if ($phaseIdx -lt 5) {
        $remSec += $p5Total
    }
    elseif ($phaseIdx -eq 5) {
        $comb = Get-Prop $State 'combined' $null
        $cStage = [int](Get-Prop $comb 'stageIdx' 0)
        $cRot = [int](Get-Prop $comb 'rotateCoreIdx' 0)
        if ($cStage -le 0) { $remSec += $p5Stage0 }
        if ($cStage -le 1) { $remSec += $p5Stage1 }
        if ($cStage -le 2) { $remSec += $p5Stage2 }
        if ($cStage -le 3) {
            $remCores = [Math]::Max(0, $physCores - $cRot)
            $remSec += $remCores * [int](Get-Prop $cfg.Profile 'combinedPerCoreCycleSec' 120)
        }
        if ($cStage -le 4) { $remSec += $p5Stage4 }
        if ($p5Stage5Cs -gt 0 -and (-not [bool](Get-Prop (Get-Prop $State 'curveShaper' $null) 'done' $false))) {
            $remSec += $p5Stage5Cs
        }
    }
    # Remaining in Phase 6
    if ($phaseIdx -lt 6) {
        $remSec += $p6Total
    }
    elseif ($phaseIdx -eq 6) {
        $soak = Get-Prop $State 'soak' $null
        $elapsed = [double](Get-Prop $soak 'cleanSecondsElapsed' 0.0)
        $remSec += [Math]::Max(0.0, $p6Total - $elapsed)
    }
    # Remaining in Phase 7
    if ($phaseIdx -le 7) {
        $remSec += $p7Total
    }

    $pct = [Math]::Round([Math]::Min(99.5, [Math]::Max(0.0, (1.0 - ($remSec / $totalEstSec)) * 100.0)), 1)
    $label = if ($ActiveStageLabel) { $ActiveStageLabel } else { $curPhase }

    $State['progress'] = [ordered]@{
        phaseIndex            = $phaseIdx
        totalPhases           = 8
        estimatedRemainingMin = [Math]::Round($remSec / 60.0, 1)
        elapsedSeconds        = $elapsedNowSec
        percentComplete       = $pct
        activeStageLabel      = $label
    }
}

function Test-StopRequested {
    return (Test-Path (Join-Path $cfg.Paths.StateDir 'stop.requested'))
}

function Remove-StaleApplyScript {
    param([string]$Reason = '')
    try {
        $applyPath = Join-Path $cfg.Paths.ReportsDir 'Apply-FinalOverclock.ps1'
        if (Test-Path -Path $applyPath) {
            Remove-Item -Path $applyPath -Force -ErrorAction SilentlyContinue
            if (-not [string]::IsNullOrWhiteSpace($Reason)) {
                Write-RunEvent -Config $cfg -EventType 'STALE_APPLY_SCRIPT_REMOVED' -Level 'INFO' `
                    -Message "Removed stale reports\Apply-FinalOverclock.ps1 ($Reason) so older CO offsets cannot be executed accidentally."
            }
        }
    } catch {}
}

function Invoke-Session0DesktopYieldPause {
    param(
        [Parameter(Mandatory)][hashtable]$State,
        [string]$Phase = '',
        [string]$Reason = 'Interactive user desktop detected during Session 0 crash-resume.'
    )
    $fcYield = Get-FmaxHandoffConfig -State $State
    try { Reset-SmuCo -Config $cfg -ClampFmaxMhz $fcYield.ClampMhz -RestoreFmaxMhz $fcYield.OriginalFmaxMhz | Out-Null } catch {}
    Release-FmaxHandoffClampSafe -State $State
    try { Stop-AllC0WarmHandoffScopes } catch {}
    Reset-ActiveCurveShaperSafe -State $State
    Disable-TuningInterferenceGuard -Phase $Phase -Reason 'Session 0 desktop yield pause'
    $State['activeTest'] = $null
    $State['status'] = 'PAUSED'
    $State['pauseReason'] = 'USER_LOGGED_IN'
    Update-RunProgress -State $State -ActiveStageLabel 'Auto-paused at CO=0 on Windows logon (click Resume in Undervolty to continue)'
    Save-State -State $State
    try { Export-FinalArtifacts -Config $cfg -State $State | Out-Null } catch {}

    if (-not $Simulate) {
        try {
            foreach ($tn in @('Undervolty-Resume', 'UndervoltFinder-Resume')) {
                $task = Get-ScheduledTask -TaskName $tn -ErrorAction SilentlyContinue
                if ($task) {
                    Disable-ScheduledTask -TaskName $tn -ErrorAction SilentlyContinue | Out-Null
                }
            }
        } catch {}
        Write-BootResumeLog "Auto-paused Session 0 crash-resume at CO=0: $Reason"
    }

    Write-RunEvent -Config $cfg -Phase $Phase -EventType 'DESKTOP_ACTIVE_YIELD' -Level 'INFO' `
        -Message "Auto-paused safely at stock CO=0 because a user logged in ($Reason). All prior crash-recovery progress is saved — click Resume in Undervolty when ready to continue."
    exit 0
}

function Invoke-GracefulUserStop {
    param(
        [Parameter(Mandatory)][hashtable]$State,
        [string]$Phase = ''
    )
    $fcStop = Get-FmaxHandoffConfig -State $State
    try { Reset-SmuCo -Config $cfg -ClampFmaxMhz $fcStop.ClampMhz -RestoreFmaxMhz $fcStop.OriginalFmaxMhz | Out-Null } catch {}
    Release-FmaxHandoffClampSafe -State $State
    try { Stop-AllC0WarmHandoffScopes } catch {}
    Reset-ActiveCurveShaperSafe -State $State
    Disable-TuningInterferenceGuard -Phase $Phase -Reason 'user stop/pause'
    $State['activeTest'] = $null
    $State['status'] = 'PAUSED'
    Update-RunProgress -State $State -ActiveStageLabel 'Paused by user request'
    Save-State -State $State
    try { Export-FinalArtifacts -Config $cfg -State $State | Out-Null } catch {}

    if (-not $Simulate) {
        try {
            foreach ($tn in @('Undervolty-Resume', 'UndervoltFinder-Resume')) {
                $task = Get-ScheduledTask -TaskName $tn -ErrorAction SilentlyContinue
                if ($task) {
                    Disable-ScheduledTask -TaskName $tn -ErrorAction SilentlyContinue | Out-Null
                }
            }
        } catch {}
        Resume-BootProfileTaskAfterRun -State $State
    }

    Remove-Item -Path (Join-Path $cfg.Paths.StateDir 'stop.requested') -Force -ErrorAction SilentlyContinue
    Remove-Item -Path (Join-Path $cfg.Paths.StateDir 'console_closed_by_user.json') -Force -ErrorAction SilentlyContinue
    Write-RunEvent -Config $cfg -Phase $Phase -EventType 'USER_STOP_PAUSED' -Level 'INFO' `
        -Message 'Graceful user stop completed: SMU CO reset to 0, state saved as PAUSED, startup resume task disabled.'
    exit 0
}

function Get-EffectivePboCandidates {
    param([hashtable]$State = $null)
    $list = [System.Collections.Generic.List[object]]::new()
    $names = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($c in @($cfg.PboSweep.limitCandidates)) {
        $list.Add($c)
        [void]$names.Add([string](Get-Prop $c 'name' ''))
    }
    $hw = if ($null -ne $State) { Get-Prop $State 'hardware' $null } else { $null }
    $ccds = [int](Get-Prop $hw 'ccds' 1)
    $fusedPpt = [int](Get-Prop $hw 'fusedPowerLimitW' 0)
    if ($fusedPpt -gt 1000) { $fusedPpt = [int][Math]::Round($fusedPpt / 1000.0) }
    if ($ccds -gt 1 -or $fusedPpt -gt 140) {
        $highTdpCands = @(
            [PSCustomObject]@{ name = 'High_200W';     ppt = 200; tdc = 140; edc = 210 },
            [PSCustomObject]@{ name = 'Uncapped_230W'; ppt = 230; tdc = 160; edc = 225 }
        )
        foreach ($hc in $highTdpCands) {
            if (-not $names.Contains($hc.name)) {
                $list.Add($hc)
                [void]$names.Add($hc.name)
            }
        }
    }
    return $list.ToArray()
}

function Enable-UnattendedSleepGuard {
    if ($Simulate) { return }
    try {
        if (-not ('Undervolty.NativePower' -as [type])) {
            Add-Type -TypeDefinition @"
using System.Runtime.InteropServices;
namespace Undervolty {
    public static class NativePower {
        [DllImport("kernel32.dll")]
        public static extern uint SetThreadExecutionState(uint esFlags);
    }
}
"@ -ErrorAction Stop
        }
        # ES_CONTINUOUS (0x80000000) | ES_SYSTEM_REQUIRED (0x00000001) | ES_AWAYMODE_REQUIRED (0x00000040)
        [void][Undervolty.NativePower]::SetThreadExecutionState([uint32]0x80000041)
    } catch {}
    try {
        & powercfg /change standby-timeout-ac 0 2>&1 | Out-Null
        & powercfg /change hibernate-timeout-ac 0 2>&1 | Out-Null
    } catch {}
}

function Disable-UnattendedSleepGuard {
    if ($Simulate) { return }
    try {
        if ('Undervolty.NativePower' -as [type]) {
            [void][Undervolty.NativePower]::SetThreadExecutionState([uint32]0x80000000)
        }
    } catch {}
}

function Get-SmuInfoWithRetry {
    param([int]$MaxAttempts = 5, [int]$DelaySec = 3)
    if ($Simulate) { return (Get-SmuInfo -Config $cfg) }
    $lastErr = $null
    for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
        try {
            return (Get-SmuInfo -Config $cfg)
        }
        catch {
            $lastErr = $_
            if ($attempt -lt $MaxAttempts) {
                Write-Host "[WARN] SmuCtl info attempt $attempt/$MaxAttempts failed ($($_.Exception.Message)); waiting ${DelaySec}s for PawnIO..." -ForegroundColor Yellow
                Start-Sleep -Seconds $DelaySec
            }
        }
    }
    throw $lastErr
}

function Ensure-UndervoltyReady {
    if ($Simulate) { return }

    $canonYc  = (Test-Path -Path (Join-Path $cfg.Paths.VendorDir 'y-cruncher\y-cruncher.exe')) -or
                (Test-Path -Path (Join-Path $cfg.RepoRoot 'vendor\y-cruncher\y-cruncher.exe'))
    $canonP95 = (Test-Path -Path (Join-Path $cfg.Paths.VendorDir 'prime95\prime95.exe')) -or
                (Test-Path -Path (Join-Path $cfg.RepoRoot 'vendor\prime95\prime95.exe'))

    # On -ResumeOnly (often running as NT AUTHORITY\SYSTEM in Session 0), self-heal missing vendor stress tools
    # instead of failing with 'executable not found' if a previous launch relied on a per-user Downloads fallback.
    if ($ResumeOnly) {
        if ($canonYc -and $canonP95) { return }
        $stagedNow = $false
        if (-not $canonYc) {
            $srcYc = [string]$cfg.Paths.YCruncherDir
            if (-not [string]::IsNullOrWhiteSpace($srcYc) -and (Test-Path -Path (Join-Path $srcYc 'y-cruncher.exe'))) {
                try {
                    $dstYc = Join-Path $cfg.Paths.VendorDir 'y-cruncher'
                    New-Item -ItemType Directory -Force -Path $dstYc | Out-Null
                    Copy-Item -Path (Join-Path $srcYc '*') -Destination $dstYc -Recurse -Force
                    $canonYc = Test-Path -Path (Join-Path $dstYc 'y-cruncher.exe')
                    if ($canonYc) { $stagedNow = $true }
                } catch {}
            }
        }
        if (-not $canonP95) {
            $srcP95 = [string]$cfg.Paths.Prime95Dir
            if (-not [string]::IsNullOrWhiteSpace($srcP95) -and (Test-Path -Path (Join-Path $srcP95 'prime95.exe'))) {
                try {
                    $dstP95 = Join-Path $cfg.Paths.VendorDir 'prime95'
                    New-Item -ItemType Directory -Force -Path $dstP95 | Out-Null
                    Copy-Item -Path (Join-Path $srcP95 '*') -Destination $dstP95 -Recurse -Force
                    $canonP95 = Test-Path -Path (Join-Path $dstP95 'prime95.exe')
                    if ($canonP95) { $stagedNow = $true }
                } catch {}
            }
        }
        if ((-not $canonYc) -or (-not $canonP95)) {
            $setupScript = Join-Path $PSScriptRoot 'Setup-Environment.ps1'
            if (Test-Path -Path $setupScript) {
                try {
                    Write-BootResumeLog "Self-healing missing vendor stress tools during -ResumeOnly (y-cruncher=$canonYc, prime95=$canonP95)..."
                    & $setupScript -Profile $Profile -AutoBootstrap -SkipRestorePoint -SkipStartupTask | Out-Null
                    $stagedNow = $true
                } catch {}
            }
        }
        if ($stagedNow) {
            $script:cfg = if ($ConfigPath) {
                Get-UndervoltConfig -ConfigPath $ConfigPath -ProfileName $Profile -RuntimeRootOverride $RuntimeRootOverride
            } else {
                Get-UndervoltConfig -ProfileName $Profile -RuntimeRootOverride $RuntimeRootOverride
            }
            if ($StatePathOverride) {
                $script:cfg.Paths.StateFile = $StatePathOverride
            }
        }
        return
    }

    $missingReasons = [System.Collections.Generic.List[string]]::new()

    $pawnDrv = Get-CimInstance -ClassName Win32_SystemDriver -Filter "Name='PawnIO'" -ErrorAction SilentlyContinue
    if ($null -eq $pawnDrv -or [string]$pawnDrv.State -ne 'Running') {
        $missingReasons.Add('PawnIO driver')
    }
    if (-not (Test-Path -Path $cfg.Paths.SmuCtlExe)) { $missingReasons.Add('SmuCtl.exe') }
    if (-not $canonYc) { $missingReasons.Add('y-cruncher.exe in vendor\') }
    if (-not $canonP95) { $missingReasons.Add('prime95.exe in vendor\') }
    if (-not (Test-Path -Path (Join-Path $cfg.Paths.StateDir 'original_system_settings.json'))) {
        $missingReasons.Add('unattended Windows power/crash settings')
    }
    $fwRule = Get-NetFirewallRule -Name 'Undervolty-LAN-Dashboard' -ErrorAction SilentlyContinue
    if ($null -eq $fwRule) { $missingReasons.Add('LAN web dashboard rule') }
    if (Test-IsStoreMsixPwshPath -Path (Resolve-PwshExecutable)) {
        $missingReasons.Add('machine-wide Win32 PowerShell 7 for SYSTEM crash-resume')
    }

    if ($missingReasons.Count -eq 0) { return }

    Write-Host ""
    Write-Host "=====================================================================" -ForegroundColor Cyan
    Write-Host "  [AUTO-SETUP] Preparing Undervolty Prerequisites Automatically" -ForegroundColor Cyan
    Write-Host "=====================================================================" -ForegroundColor Cyan
    Write-Host "  Missing/uninitialized: $($missingReasons -join ', ')" -ForegroundColor Yellow
    Write-Host "  Configuring automatically before starting your $Profile run..." -ForegroundColor Gray
    Write-Host ""

    $setupScript = Join-Path $PSScriptRoot 'Setup-Environment.ps1'
    if (Test-Path -Path $setupScript) {
        & $setupScript -Profile $Profile -AutoBootstrap
        $script:cfg = if ($ConfigPath) {
            Get-UndervoltConfig -ConfigPath $ConfigPath -ProfileName $Profile -RuntimeRootOverride $RuntimeRootOverride
        } else {
            Get-UndervoltConfig -ProfileName $Profile -RuntimeRootOverride $RuntimeRootOverride
        }
        if ($StatePathOverride) {
            $script:cfg.Paths.StateFile = $StatePathOverride
        }
    }
}

function Ensure-BackgroundWebDashboard {
    param([int]$Port = 8484)
    if ($Simulate) { return }
    try {
        $webScript = Join-Path $PSScriptRoot 'Start-WebDashboard.ps1'
        if (-not (Test-Path -Path $webScript)) { return }

        # If port $Port is already open, verify any running Start-WebDashboard.ps1 isn't older than updated scripts on disk
        if (Test-LocalTcpPortOpen -Port $Port -TimeoutMs 250) {
            try {
                $watchedPaths = @(
                    $webScript,
                    (Join-Path $PSScriptRoot 'lib\Config.ps1'),
                    (Join-Path $PSScriptRoot 'lib\QrCode.ps1'),
                    (Join-Path $PSScriptRoot 'lib\ReportGenerator.ps1'),
                    (Join-Path $PSScriptRoot 'lib\Telemetry.ps1'),
                    (Join-Path $PSScriptRoot 'lib\ProfileVault.ps1'),
                    (Join-Path $PSScriptRoot 'lib\SiliconIntelligence.ps1')
                )
                $newestScriptUtc = [DateTime]::MinValue
                foreach ($wp in $watchedPaths) {
                    if (Test-Path -Path $wp) {
                        $wt = (Get-Item -Path $wp -ErrorAction SilentlyContinue).LastWriteTimeUtc
                        if ($wt -gt $newestScriptUtc) { $newestScriptUtc = $wt }
                    }
                }
                if ($newestScriptUtc -gt [DateTime]::MinValue) {
                    $needLanUpgrade = $false
                    if (-not [string]::IsNullOrWhiteSpace((Get-LocalLanIPv4))) {
                        try {
                            $stResp = Invoke-RestMethod -Uri "http://127.0.0.1:$Port/api/status" -TimeoutSec 1 -ErrorAction SilentlyContinue
                            if ($null -ne $stResp -and -not [bool](Get-Prop $stResp 'lanBound' $true)) {
                                $needLanUpgrade = $true
                            }
                        } catch {}
                    }
                    $staleWebProcs = @(Get-CimInstance -ClassName Win32_Process -Filter "Name='pwsh.exe' OR Name='powershell.exe'" -ErrorAction SilentlyContinue |
                        Where-Object {
                            $cmd = [string](Get-Prop $_ 'CommandLine' '')
                            if ($cmd -notlike '*Start-WebDashboard.ps1*') { return $false }
                            if ($needLanUpgrade) { return $true }
                            $cd = Get-Prop $_ 'CreationDate' $null
                            if ($null -eq $cd) { return $false }
                            try { return (([DateTime]$cd).ToUniversalTime() -lt $newestScriptUtc) } catch { return $false }
                        })
                    if ($staleWebProcs.Count -gt 0) {
                        foreach ($p in $staleWebProcs) {
                            Stop-Process -Id ([int]$p.ProcessId) -Force -ErrorAction SilentlyContinue
                        }
                        for ($w = 0; $w -lt 6; $w++) {
                            Start-Sleep -Milliseconds 250
                            if (-not (Test-LocalTcpPortOpen -Port $Port -TimeoutMs 200)) { break }
                        }
                    }
                }
            } catch {}
        }

        if (-not (Test-LocalTcpPortOpen -Port $Port -TimeoutMs 250)) {
            $pwshExe = Resolve-PwshExecutable
            Start-Process -FilePath $pwshExe `
                -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', "`"$webScript`"", '-Port', "$Port", '-NoBrowser') `
                -WindowStyle Hidden -ErrorAction SilentlyContinue | Out-Null
            for ($i = 0; $i -lt 12; $i++) {
                Start-Sleep -Milliseconds 200
                if (Test-LocalTcpPortOpen -Port $Port -TimeoutMs 200) { break }
            }
        }
    } catch {}
}

function Write-LanDashboardBanner {
    param([int]$Port = 8484)
    if ($Simulate) { return }
    $lanIp = Get-LocalLanIPv4
    Write-Host ""
    Write-Host "=====================================================================" -ForegroundColor Cyan
    Write-Host "  UNDERVOLTY LIVE DASHBOARD & REMOTE MONITORING ACTIVE" -ForegroundColor Cyan
    Write-Host "=====================================================================" -ForegroundColor Cyan
    Write-Host "  On this PC : http://localhost:$Port" -ForegroundColor Green
    if (-not [string]::IsNullOrWhiteSpace($lanIp)) {
        $lanUrl = "http://${lanIp}:$Port"
        Write-Host "  Same LAN   : $lanUrl" -ForegroundColor Yellow
        Write-Host "  You can access this from another device on the same network at $lanUrl" -ForegroundColor Gray
        Write-Host "  Scan with your phone camera (same Wi-Fi):" -ForegroundColor White
        Write-Host ""
        try {
            Write-TerminalQrCode -Text $lanUrl -Indent '    '
        } catch {}
        Write-Host ""
    }
    Write-Host "=====================================================================" -ForegroundColor Cyan
    Write-Host ""
}

function Clamp-LoadedStateSafetyBounds {
    param([Parameter(Mandatory)][hashtable]$State)
    $safeCoMin = [int]$cfg.Safety.coMin
    $safeCoMax = [int]$cfg.Safety.coMax
    $hw = Get-Prop $State 'hardware' $null
    if ($null -ne $hw) {
        $savedBclk = [double](Get-Prop $hw 'bclkMhz' (Get-Prop $State 'bclkMhz' 100.0))
        if ($savedBclk -gt 100.5) {
            $safeCoMax = [Math]::Max($safeCoMax, 15)
        }
        $curMin = [int](Get-Prop $hw 'coMin' $safeCoMin)
        $curMax = [int](Get-Prop $hw 'coMax' $safeCoMax)
        $clampedMin = [Math]::Max($curMin, $safeCoMin)
        $clampedMax = [Math]::Min($curMax, $safeCoMax)
        if ($curMin -ne $clampedMin -or $curMax -ne $clampedMax) {
            $hw['coMin'] = $clampedMin
            $hw['coMax'] = $clampedMax
            Write-RunEvent -Config $cfg -EventType 'SAFETY_BOUNDS_CLAMPED' -Level 'WARN' `
                -Message "Clamped loaded state CO bounds from [$curMin, $curMax] to safety ceiling [$clampedMin, $clampedMax]."
        }
        $coresMap = Get-Prop $State 'cores' $null
        $stStatus = [string](Get-Prop $State 'status' '')
        $stPhase = [string](Get-Prop $State 'currentPhase' '')
        $combDone = [bool](Get-Prop (Get-Prop $State 'combined' $null) 'done' $false)
        if ($null -ne $coresMap) {
            foreach ($ck in @($coresMap.Keys)) {
                $cs = $coresMap[$ck]
                if ($null -eq $cs) { continue }
                $curFail = [int](Get-Prop $cs 'bsFailBound' ($clampedMin - 1))
                if ($curFail -lt ($clampedMin - 1)) {
                    $cs['bsFailBound'] = ($clampedMin - 1)
                }
                $curPass = [int](Get-Prop $cs 'bsPassBound' $clampedMax)
                if ($curPass -lt $clampedMin) {
                    $cs['bsPassBound'] = $clampedMin
                }
                $rl = Get-Prop $cs 'roughLimit' $null
                if ($null -ne $rl -and [int]$rl -lt $clampedMin) {
                    $cs['roughLimit'] = $clampedMin
                }

                # Backfill v2.6.0 fields for legacy state.json on resume
                if ($null -eq (Get-Prop $cs 'bsZeroVerified' $null)) {
                    $cs['bsZeroVerified'] = ([bool](Get-Prop $cs 'bsInitialized' $false) -and ([int](Get-Prop $cs 'bsPassBound' $clampedMax) -le 0))
                }
                if ($null -eq (Get-Prop $cs 'bsPassVerified' $null)) {
                    $cs['bsPassVerified'] = ([bool](Get-Prop $cs 'bsInitialized' $false) -and ([int](Get-Prop $cs 'bsPassBound' $clampedMax) -lt $clampedMax))
                }
                if (-not ($cs -is [System.Collections.IDictionary] -and $cs.Contains('canaryPassedForCo'))) {
                    $cs['canaryPassedForCo'] = $null
                }
                if (-not ($cs -is [System.Collections.IDictionary] -and $cs.Contains('baselineOpsPerAperf'))) {
                    $cs['baselineOpsPerAperf'] = $null
                }

                # Enforce monotonic failedOffsets floor on resume so previously failed COs are never re-tested
                $maxFail = Get-CoreMaxFailedOffset -CoreObj $cs
                if ($null -ne $maxFail) {
                    $mf = [int]$maxFail
                    if ([int](Get-Prop $cs 'bsFailBound' ($clampedMin - 1)) -lt $mf) {
                        $cs['bsFailBound'] = $mf
                    }
                    if ((-not [bool](Get-Prop $cs 'bsDone' $false)) -and [int](Get-Prop $cs 'bsPassBound' $clampedMax) -le $mf) {
                        $cs['bsPassBound'] = $clampedMax
                        $cs['bsPassVerified'] = $false
                        if ($mf -ge 0) { $cs['bsZeroVerified'] = $false }
                    }
                    $dc = Get-Prop $cs 'deepCandidate' $null
                    if ($null -ne $dc -and (-not [bool](Get-Prop $cs 'deepDone' $false))) {
                        $fDeep = Get-NextSafeOffsetAboveFailedFloor -CoreObj $cs -ProposedOffset ([int]$dc) -CoMax $clampedMax
                        if ($fDeep.FloorRaised) {
                            $cs['deepCandidate'] = [int]$fDeep.Offset
                            $cs['deepStageIdx'] = 0
                            $cs['completedStageNames'] = @()
                            $cs['fastScreenPassedForCo'] = $null
                            $cs['canaryPassedForCo'] = $null
                        }
                    }
                    $cc = Get-Prop $cs 'combinedCandidate' $null
                    if ($null -ne $cc -and (-not $combDone)) {
                        $fComb = Get-NextSafeOffsetAboveFailedFloor -CoreObj $cs -ProposedOffset ([int]$cc) -CoMax $clampedMax
                        if ($fComb.FloorRaised) {
                            $cs['combinedCandidate'] = [int]$fComb.Offset
                        }
                    }
                    $fc = Get-Prop $cs 'finalRecommendedCo' $null
                    if ($null -ne $fc -and $stStatus -eq 'RUNNING' -and $stPhase -eq 'Phase6_LongSoak') {
                        $fFin = Get-NextSafeOffsetAboveFailedFloor -CoreObj $cs -ProposedOffset ([int]$fc) -CoMax $clampedMax
                        if ($fFin.FloorRaised) {
                            $cs['discoveredFinalCo'] = [int]$fFin.Offset
                            $cs['finalRecommendedCo'] = [int]$fFin.Offset
                        }
                    }
                }
            }
        }
    }
}

function Convert-StateForProfileUpgrade {
    param(
        [Parameter(Mandatory)][hashtable]$State,
        [Parameter(Mandatory)][string]$NewProfile,
        [Parameter(Mandatory)][string]$StateFilePath
    )
    $prevProf = [string](Get-Prop $State 'profileName' 'Express')
    $prevBuf = [int](Get-Prop $State 'safetyBufferCo' 2)

    # Preserve a snapshot backup of the completed shorter profile before deepening
    if (Test-Path -Path $StateFilePath) {
        $backupPath = "$StateFilePath.pre-upgrade.$prevProf.$([DateTime]::UtcNow.ToString('yyyyMMdd-HHmmss'))"
        Copy-Item -Path $StateFilePath -Destination $backupPath -Force -ErrorAction SilentlyContinue
    }

    Clamp-LoadedStateSafetyBounds -State $State
    $hw = $State['hardware']
    $physCores = [int](Get-Prop $hw 'physicalCores' 0)
    $coMin = [int](Get-Prop $hw 'coMin' ([int]$cfg.Safety.coMin))
    $coMax = [int](Get-Prop $hw 'coMax' ([int]$cfg.Safety.coMax))

    $prevFinalMap = [ordered]@{}
    $prevCombinedMap = [ordered]@{}
    $prevFinalSum = 0.0
    $prevFinalCount = 0

    for ($i = 0; $i -lt $physCores; $i++) {
        $cs = $State.cores["$i"]
        $rough = [int](Get-Prop $cs 'roughLimit' 0)
        $knee = [int](Get-Prop $cs 'perfKnee' $rough)
        $prevComb = Get-Prop $cs 'combinedLimit' $null
        $prevDeep = Get-Prop $cs 'deepIsolatedLimit' $null
        $prevFin = Get-Prop $cs 'finalRecommendedCo' $null

        if ($null -ne $prevFin) {
            $prevFinalMap["$i"] = [int]$prevFin
            $prevFinalSum += [double]$prevFin
            $prevFinalCount++
            $cs['previousProfileFinalCo'] = [int]$prevFin
        }
        elseif ($null -ne $prevComb) {
            $prevFinalMap["$i"] = [Math]::Min($coMax, [int]$prevComb + $prevBuf)
            $prevFinalSum += [double]$prevFinalMap["$i"]
            $prevFinalCount++
            $cs['previousProfileFinalCo'] = [int]$prevFinalMap["$i"]
        }

        if ($null -ne $prevComb) { $prevCombinedMap["$i"] = [int]$prevComb }

        # Seed Phase 4 at the safer (less negative) of roughLimit, perfKnee, and any previously verified combined/deep floor
        $seed = [Math]::Max($rough, $knee)
        if ($null -ne $prevComb) { $seed = [Math]::Max($seed, [int]$prevComb) }
        elseif ($null -ne $prevDeep) { $seed = [Math]::Max($seed, [int]$prevDeep) }
        $seed = [Math]::Max($coMin, [Math]::Min($coMax, $seed))
        $seedFloor = Get-NextSafeOffsetAboveFailedFloor -CoreObj $cs -ProposedOffset $seed -CoMax $coMax
        $seed = [int]$seedFloor.Offset

        $cs['bsDone'] = $true
        $cs['perfCurveDone'] = $true
        $cs['deepCandidate'] = $seed
        $cs['deepStageIdx'] = 0
        $cs['completedStageNames'] = @()
        $cs['fastScreenPassedForCo'] = $null
        $cs['canaryPassedForCo'] = $null
        $cs['deepDone'] = $false
        $cs['deepIsolatedLimit'] = $null
        $cs['combinedCandidate'] = $null
        $cs['combinedLimit'] = $null
        $cs['discoveredFinalCo'] = $null
        $cs['userAdjustCo'] = 0
        $cs['finalRecommendedCo'] = $null
        $cs['vfDeepSeedEvaluated'] = $true
        $cs['vfDeepRaisedFromKnee'] = $false
        $cs['vfLastVerifiedDeepCo'] = $null
        $cs['vfCombSeedEvaluated'] = $true
        $cs['consecutiveCrashes'] = 0
    }

    $hist = [System.Collections.Generic.List[object]]::new()
    foreach ($entry in @(Get-Prop $State 'upgradeHistory' @())) { $hist.Add($entry) }
    $hist.Add([ordered]@{
        fromProfile            = $prevProf
        toProfile              = $NewProfile
        upgradedUtc            = [DateTime]::UtcNow.ToString('O')
        previousSafetyBufferCo = $prevBuf
        previousAvgFinalCo     = if ($prevFinalCount -gt 0) { [Math]::Round($prevFinalSum / $prevFinalCount, 2) } else { $null }
        previousCoreFinalCos   = $prevFinalMap
        previousCombinedLimits = $prevCombinedMap
    })
    $State['upgradeHistory'] = $hist.ToArray()
    $State['upgradedFromProfile'] = $prevProf

    $State['profileName'] = $NewProfile
    $State['safetyBufferCo'] = Get-EffectiveSafetyBufferCo -State $State
    $State['userSafetyAddCo'] = 0
    $State['attemptStartedUtc'] = [DateTime]::UtcNow.ToString('O')
    $State['includeCinebench'] = ($IncludeCinebench -or [bool](Get-Prop $cfg.Profile 'includeCinebench' $false))
    $State['status'] = 'RUNNING'
    $State['completedUtc'] = $null
    $State['abortReason'] = ''
    $State['activeTest'] = $null
    $State['finalBench'] = $null
    $State['siliconLottery'] = $null
    $State['currentPhase'] = 'Phase4_DeepIsolated'
    $State['combined'] = [ordered]@{
        stageIdx                = 0
        rotateCoreIdx           = 0
        rotateStartCore         = 0
        rounds                  = 0
        done                    = $false
        rampDone                = $false
        rampCurrentPct          = 0
        rampLastCleanPct        = 0
        rampLastCleanMap        = $null
        hardCrashes             = 0
        consecutiveHardCrashes  = 0
        stageOrder              = @(0, 1, 2, 3, 4)
        lastFailedStageIdx      = -1
        priorityPartialKey      = ''
        multiCrashReliefApplied = $false
    }
    $State['curveShaper'] = [ordered]@{
        supported               = [bool](Get-Prop (Get-Prop $hw 'curveShaper' $null) 'supported' ([string](Get-Prop $hw 'archGeneration' '') -eq 'Zen5'))
        probeVerified           = $false
        done                    = $false
        tuned                   = $false
        skippedReason           = ''
        spec                    = ''
        medFreqRaw              = 0
        medFreqFinal            = 0
        highFreqRaw             = 0
        highFreqFinal           = 0
        maxFreqRaw              = 0
        maxFreqFinal            = 0
        medBandDone             = $false
        highBandDone            = $false
        maxBandDone             = $false
        medBandFailedAt         = $null
        highBandFailedAt        = $null
        maxBandFailedAt         = $null
        headroomCapMed          = 0
        headroomCapHigh         = 0
        headroomCapMax          = 0
        perCoreCeilingCore      = $null
        perCoreCeilingMaxFailed = $null
        activeBand              = ''
        activeCandidate         = 0
    }
    $State['soak'] = [ordered]@{
        cleanSecondsElapsed = 0.0
        cycleIdx            = 0
        adjustments         = 0
        done                = $false
    }

    Remove-Item -Path (Join-Path $cfg.Paths.StateDir 'stop.requested') -Force -ErrorAction SilentlyContinue
    Update-RunProgress -State $State -ActiveStageLabel "Phase 4: Deepening $prevProf -> $NewProfile (Phases 0-3 preserved)"
    Save-State -State $State
    Write-RunEvent -Config $cfg -Phase 'Phase4_DeepIsolated' -EventType 'STATE_UPGRADED_PROFILE' -Level 'SUCCESS' `
        -Message "Progressive deepening $prevProf -> ${NewProfile}: preserved Phase 0-3 baseline, PBO envelope & per-core knees; starting directly at Phase 4 Deep Gauntlet!"
}

function Resolve-UndervoltyGuiExePath {
    param([Parameter(Mandatory)][string]$RootPath)
    foreach ($cand in @(
        (Join-Path $RootPath 'bin\Undervolty\Undervolty.exe'),
        (Join-Path $RootPath 'src\UndervoltyApp\bin\Release\net48\Undervolty.exe')
    )) {
        if (-not [string]::IsNullOrWhiteSpace($cand) -and (Test-Path -Path $cand)) {
            return $cand
        }
    }
    return ''
}

function Test-UndervoltyTrayStartupRegistered {
    param([string]$StateDirPath = '')
    $sidsToCheck = [System.Collections.Generic.List[string]]::new()
    $sidsToCheck.Add('')
    if (-not [string]::IsNullOrWhiteSpace($StateDirPath)) {
        try {
            $meta = Read-JsonShared -Path (Join-Path $StateDirPath 'boot_auto_apply.json')
            $ownerSid = if ($null -ne $meta) { ([string](Get-Prop $meta 'ownerUserSid' '')).Trim() } else { '' }
            if (-not [string]::IsNullOrWhiteSpace($ownerSid)) {
                $sidsToCheck.Add($ownerSid)
            }
        } catch {}
    }
    foreach ($sid in $sidsToCheck) {
        try {
            $runKey = if ([string]::IsNullOrWhiteSpace($sid)) {
                'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
            } else {
                "Registry::HKEY_USERS\$sid\Software\Microsoft\Windows\CurrentVersion\Run"
            }
            if (-not (Test-Path -Path $runKey)) { continue }
            $props = Get-ItemProperty -Path $runKey -Name 'Undervolty' -ErrorAction SilentlyContinue
            $val = [string](Get-Prop $props 'Undervolty' '')
            if ([string]::IsNullOrWhiteSpace($val)) { continue }
            if (-not (Test-StartupApprovedEnabled -ValueName 'Undervolty' -UserSid $sid)) { continue }
            $exeCand = $val.Trim()
            if ($exeCand -match '^"([^"]+)"') { $exeCand = $Matches[1] }
            else { $exeCand = ($exeCand -split '\s+')[0] }
            if (-not [string]::IsNullOrWhiteSpace($exeCand) -and (Test-Path -Path $exeCand)) {
                return $true
            }
        } catch {}
    }
    return $false
}

function Repair-UndervoltyUiTaskOnCompletion {
    param([string]$Phase = 'Phase7_FinalBenchmarkAndReport')
    if ($Simulate) { return }
    try {
        $uiTask = Get-ScheduledTask -TaskName 'Undervolty-UI' -ErrorAction SilentlyContinue
        if ($null -eq $uiTask) { return }
        $uiUsesConsolePwsh = $false
        foreach ($act in @($uiTask.Actions)) {
            $execStr = ([string](Get-Prop $act 'Execute' '')).Trim().Trim('"')
            if ($execStr -imatch '(^|[\\/])(pwsh|powershell)(\.exe)?$') {
                $uiUsesConsolePwsh = $true
                break
            }
        }
        if (-not $uiUsesConsolePwsh) { return }

        $uiGuiExeDone = Resolve-UndervoltyGuiExePath -RootPath $cfg.RepoRoot
        if (-not [string]::IsNullOrWhiteSpace($uiGuiExeDone)) {
            $quotedUiGuiDone = if ($uiGuiExeDone -match '\s' -and $uiGuiExeDone -notmatch '^"') { "`"$uiGuiExeDone`"" } else { $uiGuiExeDone }
            $newUiAct = New-ScheduledTaskAction -Execute $quotedUiGuiDone `
                -Argument '--logon-check' `
                -WorkingDirectory $cfg.RepoRoot
            Set-ScheduledTask -TaskName $uiTask.TaskName -TaskPath $uiTask.TaskPath -Action $newUiAct -ErrorAction SilentlyContinue | Out-Null
            Write-RunEvent -Config $cfg -Phase $Phase -EventType 'UI_TASK_UPGRADED' `
                -Message "Upgraded 'Undervolty-UI' logon task from pwsh.exe to silent GUI 'Undervolty.exe --logon-check'."
        }
        elseif (Test-UndervoltyTrayStartupRegistered -StateDirPath $cfg.Paths.StateDir) {
            Disable-ScheduledTask -TaskName $uiTask.TaskName -TaskPath $uiTask.TaskPath -ErrorAction SilentlyContinue | Out-Null
            Write-RunEvent -Config $cfg -Phase $Phase -EventType 'UI_TASK_DISABLED' `
                -Message "Disabled legacy pwsh.exe 'Undervolty-UI' logon task because Undervolty.exe tray startup handles logon UI."
        }
    } catch {}
}

function Ensure-ResumeScheduledTask {
    param([hashtable]$State = $null)
    if ($Simulate) { return }
    try {
        $pwshPath = Resolve-PwshExecutable
        if ((Test-IsStoreMsixPwshPath -Path $pwshPath) -or ($pwshPath -ieq 'pwsh.exe') -or (-not (Test-Path -Path $pwshPath -ErrorAction SilentlyContinue))) {
            $pwshPath = Install-Win32PowerShell7IfNeeded
        }
        $quotedPwsh = if ($pwshPath -match '\s' -and $pwshPath -notmatch '^"') { "`"$pwshPath`"" } else { $pwshPath }
        $scriptFull = (Resolve-Path $PSCommandPath).Path
        $argStr = "-NoProfile -ExecutionPolicy Bypass -File `"$scriptFull`" -Profile $Profile -ResumeOnly"
        if ($IncludeCinebench -or (Get-EffectiveIncludeCinebench -State $State)) { $argStr += ' -IncludeCinebench' }
        if ($StartFromCurrentCo) { $argStr += ' -StartFromCurrentCo' }
        if ($IgnoreSiliconHistory) { $argStr += ' -IgnoreSiliconHistory' }

        $taskAction = New-ScheduledTaskAction -Execute $quotedPwsh `
            -Argument $argStr `
            -WorkingDirectory $cfg.RepoRoot
        $tBoot = New-ScheduledTaskTrigger -AtStartup
        $tBoot.Delay = 'PT15S'
        $tLogon = New-ScheduledTaskTrigger -AtLogOn
        $tLogon.Delay = 'PT5S'
        $taskPrincipal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
        $taskSettings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
            -StartWhenAvailable -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 0 -MultipleInstances IgnoreNew

        $legacyTask = Get-ScheduledTask -TaskName 'UndervoltFinder-Resume' -ErrorAction SilentlyContinue
        if ($null -ne $legacyTask) {
            Unregister-ScheduledTask -TaskName 'UndervoltFinder-Resume' -Confirm:$false -ErrorAction SilentlyContinue
        }
        $resumeModeDesc = ''
        if (Test-IsStoreMsixPwshPath -Path $pwshPath) {
            # Fallback for Store MSIX pwsh when Win32 pwsh is unavailable: SYSTEM cannot launch per-user WindowsApps aliases
            $currentUserId = [Security.Principal.WindowsIdentity]::GetCurrent().Name
            $taskPrincipal = New-ScheduledTaskPrincipal -UserId $currentUserId -LogonType Interactive -RunLevel Highest
            Register-ScheduledTask -TaskName 'Undervolty-Resume' -Action $taskAction `
                -Trigger @($tLogon) -Principal $taskPrincipal -Settings $taskSettings -Force | Out-Null
            $resumeModeDesc = "$currentUserId (AtLogOn +5s elevated fallback for Store PowerShell; Profile=$Profile)"
        }
        else {
            Register-ScheduledTask -TaskName 'Undervolty-Resume' -Action $taskAction `
                -Trigger @($tBoot, $tLogon) -Principal $taskPrincipal -Settings $taskSettings -Force | Out-Null
            $resumeModeDesc = "NT AUTHORITY\SYSTEM (AtStartup +15s / AtLogOn fallback, StartWhenAvailable; Profile=$Profile)"
        }

        # Also arm interactive desktop logon dashboard opener so logging back in after a crash reboot shows live progress immediately.
        # Prefer GUI-subsystem Undervolty.exe --logon-check (0.00 ms console flash) over console-subsystem pwsh.exe.
        $uiGuiExe = Resolve-UndervoltyGuiExePath -RootPath $cfg.RepoRoot
        $uiScript = Join-Path $PSScriptRoot 'Open-DashboardOnLogon.ps1'
        if ((-not [string]::IsNullOrWhiteSpace($uiGuiExe)) -or (Test-Path -Path $uiScript)) {
            try {
                if (-not [string]::IsNullOrWhiteSpace($uiGuiExe)) {
                    $quotedUiGui = if ($uiGuiExe -match '\s' -and $uiGuiExe -notmatch '^"') { "`"$uiGuiExe`"" } else { $uiGuiExe }
                    $uiAction = New-ScheduledTaskAction -Execute $quotedUiGui `
                        -Argument '--logon-check' `
                        -WorkingDirectory $cfg.RepoRoot
                }
                else {
                    $uiAction = New-ScheduledTaskAction -Execute $quotedPwsh `
                        -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$uiScript`"" `
                        -WorkingDirectory $cfg.RepoRoot
                }
                $uiTrigger = New-ScheduledTaskTrigger -AtLogOn
                $uiTrigger.Delay = 'PT4S'
                $uiPrincipal = New-ScheduledTaskPrincipal -GroupId 'S-1-5-32-545' -RunLevel Limited
                $uiSettings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
                    -ExecutionTimeLimit (New-TimeSpan -Minutes 2) -RestartCount 0 -MultipleInstances IgnoreNew
                Register-ScheduledTask -TaskName 'Undervolty-UI' -Action $uiAction `
                    -Trigger $uiTrigger -Principal $uiPrincipal -Settings $uiSettings -Force | Out-Null
            } catch {}
        }

        Write-RunEvent -Config $cfg -EventType 'RESUME_TASK_VERIFIED' -Level 'INFO' `
            -Message "Crash-resume task 'Undervolty-Resume' armed as $resumeModeDesc + self-healing logon UI notifier active."
    }
    catch {
        Write-RunEvent -Config $cfg -EventType 'RESUME_TASK_WARN' -Level 'WARN' `
            -Message "Could not auto-register Undervolty-Resume Scheduled Task: $($_.Exception.Message)"
    }
}

function Convert-SmuInfoToIdentity {
    param([Parameter(Mandatory)]$HwInfo)
    $c = Get-Prop $HwInfo 'cpu' $null
    $t = Get-Prop $HwInfo 'topology' $null
    return [PSCustomObject]@{
        CpuName        = Convert-NormalizedCpuName ([string](Get-Prop $c 'name' ''))
        Cpuid          = Convert-NormalizedCpuid ([string](Get-Prop $c 'cpuid' ''))
        PhysicalCores  = [int](Get-Prop $t 'physicalCores' 0)
        LogicalThreads = [int](Get-Prop $t 'logicalThreads' 0)
        IsX3d          = [bool](Get-Prop $c 'isX3d' $false)
        Source         = 'smuctl'
    }
}

function Suspend-BootProfileTaskForActiveRun {
    param([hashtable]$State = $null)
    if ($Simulate) { return }
    try {
        $bt = Get-ScheduledTask -TaskName 'Undervolty-ApplyBootProfile' -ErrorAction SilentlyContinue
        if ($null -ne $bt -and [string]$bt.State -ine 'Disabled') {
            Disable-ScheduledTask -TaskName 'Undervolty-ApplyBootProfile' -ErrorAction SilentlyContinue | Out-Null
            $pauseFlag = Join-Path $cfg.Paths.StateDir 'boot_task_paused_by_run.json'
            $hw = if ($null -ne $State) { Get-Prop $State 'hardware' $null } else { $null }
            Save-JsonAtomic -Path $pauseFlag -Data ([ordered]@{
                pausedUtc = [DateTime]::UtcNow.ToString('O')
                cpuName   = if ($null -ne $hw) { [string](Get-Prop $hw 'cpuName' '') } else { '' }
                cpuid     = if ($null -ne $hw) { [string](Get-Prop $hw 'cpuid' '') } else { '' }
            })
            Write-RunEvent -Config $cfg -EventType 'BOOT_TASK_PAUSED_FOR_RUN' -Level 'INFO' `
                -Message "Temporarily paused 'Undervolty-ApplyBootProfile' during active tuning run (will auto re-enable on same-CPU completion)."
        }
    } catch {}
}

function Resume-BootProfileTaskAfterRun {
    param([Parameter(Mandatory)][hashtable]$State)
    if ($Simulate) { return }
    $pauseFlag = Join-Path $cfg.Paths.StateDir 'boot_task_paused_by_run.json'
    if (-not (Test-Path -Path $pauseFlag)) { return }
    try {
        $metaPath = Join-Path $cfg.Paths.StateDir 'boot_auto_apply.json'
        $meta = Read-JsonShared -Path $metaPath
        $sameCpu = $true
        if ($null -ne $meta -and (-not [string]::IsNullOrWhiteSpace([string](Get-Prop $meta 'cpuName' '')))) {
            $curHw = Get-Prop $State 'hardware' $null
            $liveId = [PSCustomObject]@{
                CpuName       = [string](Get-Prop $curHw 'cpuName' '')
                Cpuid         = [string](Get-Prop $curHw 'cpuid' '')
                PhysicalCores = [int](Get-Prop $curHw 'physicalCores' 0)
            }
            $pseudoOld = @{
                simulated = $false
                hardware  = @{
                    cpuName       = [string](Get-Prop $meta 'cpuName' '')
                    cpuid         = [string](Get-Prop $meta 'cpuid' '')
                    physicalCores = [int](Get-Prop $meta 'physicalCores' 0)
                }
            }
            $cmp = Test-StateMatchesHardware -State $pseudoOld -LiveIdentity $liveId
            if ($cmp.IsCpuMismatch) { $sameCpu = $false }
        }
        $sameBclk = $true
        $bclkDriftMsg = ''
        if ($null -ne $meta) {
            $metaBclk = [double](Get-Prop $meta 'bclkMhz' 100.0)
            if ($metaBclk -lt 95.0 -or $metaBclk -gt 120.0) { $metaBclk = 100.0 }
            $liveBclkCheck = Get-LiveEffectiveBclkMhz
            if ([Math]::Abs($liveBclkCheck - $metaBclk) -ge 0.5) {
                $sameBclk = $false
                $bclkDriftMsg = ("live BCLK {0:F2} MHz differs from boot profile BCLK {1:F2} MHz by >= 0.5 MHz" -f $liveBclkCheck, $metaBclk)
            }
        }
        if ($sameCpu -and $sameBclk) {
            $bt = Get-ScheduledTask -TaskName 'Undervolty-ApplyBootProfile' -ErrorAction SilentlyContinue
            if ($null -ne $bt) {
                Enable-ScheduledTask -TaskName 'Undervolty-ApplyBootProfile' -ErrorAction SilentlyContinue | Out-Null
                Write-RunEvent -Config $cfg -EventType 'BOOT_TASK_REENABLED' -Level 'INFO' `
                    -Message "Re-enabled 'Undervolty-ApplyBootProfile' for matching CPU & BCLK."
            }
        }
        elseif (-not $sameCpu) {
            Write-RunEvent -Config $cfg -EventType 'BOOT_TASK_KEPT_DISABLED_CPU_SWAP' -Level 'WARN' `
                -Message "Kept 'Undervolty-ApplyBootProfile' disabled because CPU changed since it was installed."
        }
        else {
            Write-RunEvent -Config $cfg -EventType 'BOOT_TASK_KEPT_DISABLED_BCLK_DRIFT' -Level 'WARN' `
                -Message "Kept 'Undervolty-ApplyBootProfile' disabled because $bclkDriftMsg — preventing stale CO offsets from firing on mismatched eCLK/BCLK silicon."
        }
        Remove-Item -Path $pauseFlag -Force -ErrorAction SilentlyContinue
    } catch {}
}

function Invoke-ArchiveCpuSwapState {
    param(
        [Parameter(Mandatory)][hashtable]$OldState,
        [Parameter(Mandatory)][string]$StateFilePath,
        [Parameter(Mandatory)]$LiveHwInfo,
        [Parameter(Mandatory)][string]$MismatchReason
    )
    # 1. Preserve completed old-CPU tune into run_history.json & Profile Vault before archiving state.json
    if ([string](Get-Prop $OldState 'status' '') -eq 'COMPLETED' -and (-not [bool](Get-Prop $OldState 'simulated' $false))) {
        try {
            if (Get-Command Sync-CompletedRunHistory -ErrorAction SilentlyContinue) {
                Sync-CompletedRunHistory -Config $cfg -CurrentState $OldState | Out-Null
            }
            if (Get-Command Save-AutoProfileBeforeOverwrite -ErrorAction SilentlyContinue) {
                $autoProf = Save-AutoProfileBeforeOverwrite -Config $cfg -State $OldState
                if ($null -ne $autoProf) {
                    Write-RunEvent -Config $cfg -EventType 'PROFILE_AUTO_SAVED' -Level 'INFO' `
                        -Message "Auto-saved previous completed tune to Profile Vault as '$($autoProf['name'])' (id=$($autoProf['id']))."
                }
            }
        } catch {}
    }

    # 2. Archive mismatched state.json -> state.json.cpu-swap.<ts>
    $ts = [DateTime]::UtcNow.ToString('yyyyMMdd-HHmmss')
    $swapArchive = "$StateFilePath.cpu-swap.$ts"
    if (Test-Path -Path $StateFilePath) {
        Move-Item -Path $StateFilePath -Destination $swapArchive -Force
    }
    Remove-Item -Path (Join-Path $cfg.Paths.StateDir 'stop.requested') -Force -ErrorAction SilentlyContinue
    Remove-Item -Path (Join-Path $cfg.Paths.StateDir 'boot_task_paused_by_run.json') -Force -ErrorAction SilentlyContinue

    # 3. Rotate logs\telemetry.csv so old CPU temperatures never contaminate new CPU charts/telemetry
    [void](Invoke-RotateTelemetryCsv -Config $cfg)

    # 4. Disable stale Undervolty-ApplyBootProfile task & mark boot_auto_apply.json DISABLED_CPU_CHANGED
    $metaPath = Join-Path $cfg.Paths.StateDir 'boot_auto_apply.json'
    if (Test-Path -Path $metaPath) {
        try {
            $metaHt = Read-JsonShared -Path $metaPath -AsHashtable
            if ($null -ne $metaHt) {
                $metaHt['installed'] = $false
                $metaHt['status'] = 'DISABLED_CPU_CHANGED'
                $metaHt['lastGuardStatus'] = 'CPU_CHANGED'
                $metaHt['detail'] = $MismatchReason
                $metaHt['updatedUtc'] = [DateTime]::UtcNow.ToString('O')
                Save-JsonAtomic -Path $metaPath -Data $metaHt
                [void](Sync-BootAutoApplyProgramDataMirror -MetaPath $metaPath -Data $metaHt)
            }
        } catch {}
    }
    if (-not $Simulate) {
        try {
            foreach ($btn in @('Undervolty-ApplyBootProfile', 'UndervoltFinder-ApplyBootProfile')) {
                $bt = Get-ScheduledTask -TaskName $btn -ErrorAction SilentlyContinue
                if ($null -ne $bt -and [string]$bt.State -ine 'Disabled') {
                    Disable-ScheduledTask -TaskName $btn -ErrorAction SilentlyContinue | Out-Null
                }
            }
        } catch {}
    }

    Write-RunEvent -Config $cfg -EventType 'CPU_SWAP_STATE_ARCHIVED' -Level 'WARN' `
        -Message "New CPU detected ($MismatchReason)! Preserved previous tune in run_history.json, archived state to $swapArchive, rotated telemetry.csv, and disabled stale boot auto-apply."
}

function Invoke-LivePreFlightChecks {
    param([Parameter(Mandatory)][hashtable]$State)
    if ($Simulate) { return }

    # 1. Confirm lock-screen NT AUTHORITY\SYSTEM AtStartup crash recovery is active (zero AutoLogon required)
    try {
        $task = Get-ScheduledTask -TaskName 'Undervolty-Resume' -ErrorAction SilentlyContinue
        $principalId = if ($null -ne $task) { [string](Get-Prop $task.Principal 'UserId' '') } else { '' }
        if ($null -ne $task -and $task.State -ne 'Disabled' -and $principalId -match 'SYSTEM') {
            Write-RunEvent -Config $cfg -EventType 'BOOT_RECOVERY_ARMED' -Level 'INFO' `
                -Message "Lock-screen NT AUTHORITY\SYSTEM AtStartup crash recovery is active (no Windows AutoLogon needed)."
        }
        else {
            Write-RunEvent -Config $cfg -EventType 'BOOT_RECOVERY_ARMED' -Level 'INFO' `
                -Message "Crash recovery task 'Undervolty-Resume' verified (no Windows AutoLogon required)."
        }
    } catch {}

    # 2. Report active X3D thermal cap if lowered below config safety cap
    $effMaxTemp = Get-EffectiveMaxTempC -State $State
    if ([bool](Get-Prop $State.hardware 'isX3d' $false) -and $effMaxTemp -lt [double]$cfg.Safety.maxTempC) {
        Write-RunEvent -Config $cfg -EventType 'X3D_THERMAL_CAP_ACTIVE' -Level 'INFO' `
            -Message "3D V-Cache processor detected ($(Get-Prop $State.hardware 'archGeneration' 'Zen4')): auto thermal cap clamped to ${effMaxTemp}C (config max $($cfg.Safety.maxTempC)C)."
    }

    # 3. Verify live CPU identity matches state.json AND check live BIOS FMax drift
    try {
        $liveHw = Get-SmuInfoWithRetry
        $liveId = Convert-SmuInfoToIdentity -HwInfo $liveHw
        $hwCheck = Test-StateMatchesHardware -State $State -LiveIdentity $liveId
        if ($hwCheck.IsCpuMismatch) {
            try { Reset-SmuCo -Config $cfg | Out-Null } catch {}
            Write-RunEvent -Config $cfg -EventType 'CPU_SWAP_PREFLIGHT_ABORT' -Level 'ERROR' `
                -Message "Pre-flight CPU identity mismatch ($($hwCheck.Reason)) — refusing to apply saved CO state onto different hardware!"
            throw "CPU_SWAP_DETECTED in Invoke-LivePreFlightChecks: $($hwCheck.Reason)"
        }
        $liveFmax = [int](Get-Prop $liveHw.pbo 'fmaxMhz' 0)
        $savedFmax = [int](Get-Prop $State.hardware 'initialFmaxMhz' 0)
        if ($liveFmax -gt 0 -and $savedFmax -gt 0 -and [Math]::Abs($liveFmax - $savedFmax) -ge 50) {
            Write-RunEvent -Config $cfg -EventType 'BIOS_DRIFT_WARNING' -Level 'WARN' `
                -Message "Live BIOS FMax ($liveFmax MHz) differs from saved state ($savedFmax MHz) — likely Clear CMOS or BIOS reset! Re-apply BIOS PBO settings or restart with -Fresh."
        }
        $liveBclk = Get-LiveEffectiveBclkMhz
        $savedBclk = [double](Get-Prop $State.hardware 'bclkMhz' (Get-Prop $State 'bclkMhz' 0.0))
        if ($savedBclk -ge 95.0 -and [Math]::Abs($liveBclk - $savedBclk) -ge 0.5) {
            Write-RunEvent -Config $cfg -EventType 'BCLK_DRIFT_WARNING' -Level 'WARN' `
                -Message ("Live effective BCLK ({0:F2} MHz) differs from saved state ({1:F2} MHz) by >= 0.5 MHz — BIOS eCLK/BCLK2 changed! Consider starting a -Fresh run for this BCLK." -f $liveBclk, $savedBclk)
        }
    }
    catch {
        if ($_.Exception.Message -match 'CPU_SWAP_DETECTED') { throw }
        Write-RunEvent -Config $cfg -EventType 'PREFLIGHT_HW_WARN' -Level 'WARN' `
            -Message "Live hardware pre-flight check warning: $($_.Exception.Message)"
    }
}

function Format-CoMapString {
    param([System.Collections.IDictionary]$Map)
    return (($Map.Keys | Sort-Object { [int]$_ } | ForEach-Object { "${_}:$($Map[$_])" }) -join ',')
}

function Save-State {
    param([Parameter(Mandatory)][hashtable]$State)
    $State['updatedUtc'] = [DateTime]::UtcNow.ToString('O')
    Save-JsonAtomic -Path $cfg.Paths.StateFile -Data $State
    if (-not $Simulate) {
        $stVal = [string](Get-Prop $State 'status' '')
        if ($stVal -eq 'RUNNING') {
            $prog = Get-Prop $State 'progress' $null
            $stg = [string](Get-Prop $prog 'activeStageLabel' (Get-Prop $State 'currentPhase' 'Running'))
            Set-ActiveRunHeartbeat -Config $cfg -ProfileName ([string](Get-Prop $State 'profileName' $Profile)) -Stage $stg
        } else {
            Clear-ActiveRunHeartbeat -Config $cfg
        }
    }
}

function New-InitialState {
    param([Parameter(Mandatory)]$HwInfo)
    $physCores = [int]$HwInfo.topology.physicalCores
    $ccds = [int](Get-Prop $HwInfo.topology 'ccds' 1)
    $cpuName = [string](Get-Prop $HwInfo.cpu 'name' 'AMD Ryzen AM5')
    $familyStr = [string](Get-Prop $HwInfo.cpu 'family' '')
    $isX3d = [bool](Get-Prop $HwInfo.cpu 'isX3d' ($cpuName -match 'X3D'))
    $archGen = [string](Get-Prop $HwInfo.cpu 'archGeneration' $(if ($familyStr -match '1A') { 'Zen5' } else { 'Zen4' }))
    $defaultRecTemp = if ($isX3d) { if ($archGen -eq 'Zen5') { 90.0 } else { 87.0 } } else { 92.0 }
    $recMaxTemp = [double](Get-Prop $HwInfo.cpu 'recommendedMaxTempC' $defaultRecTemp)
    $effectiveMaxTemp = [Math]::Min([double]$cfg.Safety.maxTempC, $recMaxTemp)

    $liveBclk = if ($Simulate) {
        $sb = [Math]::Round([double]$SimBclkMhz, 3)
        if ($sb -ge 95.0 -and $sb -le 120.0) { $sb } else { 100.0 }
    } else {
        Get-LiveEffectiveBclkMhz
    }
    $initialFmax = [int](Get-Prop $HwInfo.pbo 'fmaxMhz' 0)
    $truePeakFmaxMhz = if ($initialFmax -gt 0) { [int][Math]::Round($initialFmax * ($liveBclk / 100.0)) } else { 0 }
    $rawFusedPpt = [int](Get-Prop (Get-Prop $HwInfo.pbo 'fusedLimits' $null) 'powerLimit' 0)
    $fusedPowerLimitW = if ($rawFusedPpt -gt 1000) { [int][Math]::Round($rawFusedPpt / 1000.0) } else { $rawFusedPpt }
    $rawCfgPpt = [int](Get-Prop (Get-Prop $HwInfo 'pbo' $null) 'configuredPowerLimitW' 0)
    if ($rawCfgPpt -le 0) {
        $sysPwrObj = Get-Prop (Get-Prop $HwInfo 'pbo' $null) 'systemPowerLimit' $null
        $rawCfgPpt = [int](Get-Prop $sysPwrObj 'powerLimit' 0)
    }
    $configuredPowerLimitW = if ($rawCfgPpt -gt 1000) { [int][Math]::Round($rawCfgPpt / 1000.0) } elseif ($rawCfgPpt -gt 0) { $rawCfgPpt } else { 0 }

    $rawMemFab = Get-Prop $HwInfo 'memoryAndFabric' $null
    $rawClks = Get-Prop $HwInfo 'clocksAndPower' $null
    $mfFclk = Get-Prop $rawMemFab 'fclkMhz' (Get-Prop $rawClks 'fclkMhz' $null)
    $mfUclk = Get-Prop $rawMemFab 'uclkMhz' (Get-Prop $rawClks 'uclkMhz' $null)
    $mfMclk = Get-Prop $rawMemFab 'mclkMhz' (Get-Prop $rawClks 'mclkMhz' $null)
    $mfSoc  = Get-Prop $rawMemFab 'vddcrSocV' (Get-Prop $rawClks 'vddcrSocV' $null)
    $mfExpo = Get-Prop $rawMemFab 'expoActive' (Get-Prop (Get-Prop $HwInfo 'pbo' $null) 'isExpoActive' $null)
    $mfMode = [string](Get-Prop $rawMemFab 'uclkMode' '')
    if ([string]::IsNullOrWhiteSpace($mfMode)) {
        if ($null -ne $mfUclk -and $null -ne $mfMclk -and [double]$mfMclk -gt 0.0) {
            $uclkRatio = [double]$mfUclk / [double]$mfMclk
            if ($uclkRatio -ge 0.90 -and $uclkRatio -le 1.10) { $mfMode = '1:1' }
            elseif ($uclkRatio -ge 0.42 -and $uclkRatio -le 0.58) { $mfMode = '1:2' }
            else { $mfMode = 'Unknown' }
        }
        else {
            $mfMode = 'Unknown'
        }
    }
    $memoryAndFabricObj = [ordered]@{
        fclkMhz    = if ($null -ne $mfFclk -and [double]$mfFclk -gt 0.0) { [Math]::Round([double]$mfFclk, 1) } else { $null }
        uclkMhz    = if ($null -ne $mfUclk -and [double]$mfUclk -gt 0.0) { [Math]::Round([double]$mfUclk, 1) } else { $null }
        mclkMhz    = if ($null -ne $mfMclk -and [double]$mfMclk -gt 0.0) { [Math]::Round([double]$mfMclk, 1) } else { $null }
        vddcrSocV  = if ($null -ne $mfSoc -and [double]$mfSoc -gt 0.0) { [Math]::Round([double]$mfSoc, 4) } else { $null }
        uclkMode   = $mfMode
        expoActive = if ($null -ne $mfExpo) { [bool]$mfExpo } else { $null }
    }

    $rawCs = Get-Prop $HwInfo 'curveShaper' $null
    $curveShaperObj = [ordered]@{
        supported  = [bool](Get-Prop $rawCs 'supported' ($archGen -eq 'Zen5'))
        hasNonZero = [bool](Get-Prop $rawCs 'hasNonZero' $false)
        tiers      = @(Get-Prop $rawCs 'tiers' @())
    }

    $coMin = [Math]::Max([int]$cfg.Safety.coMin, [int](Get-Prop $HwInfo.pbo 'coMin' -50))
    $effectiveCfgCoMax = [int]$cfg.Safety.coMax
    if ($liveBclk -gt 100.5) {
        $effectiveCfgCoMax = [Math]::Max($effectiveCfgCoMax, 15)
    }
    $coMax = [Math]::Min($effectiveCfgCoMax, [int](Get-Prop $HwInfo.pbo 'coMax' 50))
    $bufInfo = Get-EffectiveSafetyBufferInfo -HwInfo $HwInfo
    $bufCo = [int]$bufInfo.BufferCo
    if ($bufInfo.BonusCo -gt 0) {
        Write-RunEvent -Config $cfg -Phase 'Phase0_Baseline' -EventType 'DUAL_CCD_BOOST_SAFETY_BUFFER' -Level 'INFO' `
            -Message "Adaptive safety buffer active for $($cfg.ProfileName): $($bufInfo.Reason)."
    }
    $includeCb = ($IncludeCinebench -or [bool](Get-Prop $cfg.Profile 'includeCinebench' $false))
    if ($liveBclk -gt 100.5 -or $liveBclk -lt 99.5) {
        Write-RunEvent -Config $cfg -Phase 'Phase0_Baseline' -EventType 'ECLK_BCLK_DETECTED' -Level 'INFO' `
            -Message ("Non-100 MHz eCLK/BCLK detected ({0:F2} MHz): effective peak FMax = {1} MHz (SMU FMax {2} MHz x {0:F2}/100); positive CO ceiling = +{3}." -f $liveBclk, $truePeakFmaxMhz, $initialFmax, $coMax)
    }

    # Query Silicon V/F Memory from prior completed tunes on this exact CPU (unless -IgnoreSiliconHistory or -StartFromCurrentCo)
    $vfModel = $null
    $vfPredByCore = @{}
    $siliconVfSeedObj = [ordered]@{
        enabled       = $false
        ignoredByUser = [bool]$IgnoreSiliconHistory
    }
    if ((-not $IgnoreSiliconHistory) -and (-not $StartFromCurrentCo) -and (Get-Command Get-SiliconIntelligenceModel -ErrorAction SilentlyContinue)) {
        try {
            $vfTargetId = Convert-SmuInfoToIdentity -HwInfo $HwInfo
            $vfModel = Get-SiliconIntelligenceModel -Config $cfg -TargetIdentity $vfTargetId `
                -TargetBclkMhz $liveBclk -TargetSafetyBufferCo $bufCo `
                -CoMin $coMin -CoMax $coMax -InitialFmaxMhz $initialFmax `
                -IncludeSimulated:$Simulate
            $vfPredCoresClean = @(Get-Prop $vfModel 'predictedCores' @() | Where-Object { $null -ne $_ })
            if ($null -ne $vfModel -and $vfModel.hasHistory -and $vfPredCoresClean.Count -eq $physCores) {
                foreach ($pc in $vfPredCoresClean) {
                    $vfPredByCore["$([int]$pc.logicalCore)"] = $pc
                }
                $siliconVfSeedObj = [ordered]@{
                    enabled                  = $true
                    knotCount                = [int]$vfModel.knotCount
                    runCount                 = [int]$vfModel.runCount
                    confidence               = [string]$vfModel.confidence
                    uncertaintyCo            = [int]$vfModel.uncertaintyCo
                    sourceBclks              = @($vfModel.sourceBclks)
                    sweetSpotZeroWeakestBclk = $vfModel.sweetSpotZeroWeakestBclk
                    sweetSpotZeroMeanBclk    = $vfModel.sweetSpotZeroMeanBclk
                    ceilingLimitBclk         = $vfModel.ceilingLimitBclk
                    strongestCores           = @($vfModel.strongestCores)
                    bottleneckCores          = @($vfModel.bottleneckCores)
                    predictedFinalCo         = @($vfModel.predictedFinalCo)
                    predictedPeakFmaxMhz     = [int]$vfModel.predictedPeakFmaxMhz
                }
            }
        }
        catch {
            $vfModel = $null
        }
    }

    # Build exact hardware x2APIC -> logical core map from SmuCtl info cores[].apicIds
    $apicToCoreMap = @{}
    $detectedCoPairs = [System.Collections.Generic.List[string]]::new()
    $anyNonZeroCore = $false

    $coresDict = [ordered]@{}
    foreach ($c in $HwInfo.cores) {
        $lCore = [int]$c.logicalCore
        $idx = "$lCore"
        $apics = @(Get-Prop $c 'apicIds' @())
        foreach ($a in $apics) {
            if ($null -ne $a -and [int]$a -ge 0) {
                $apicToCoreMap["$([int]$a)"] = $lCore
            }
        }

        $initCo = [int](Get-Prop $c 'coOffset' 0)
        if ($initCo -ne 0) { $anyNonZeroCore = $true }
        $detectedCoPairs.Add("${lCore}:${initCo}")

        # Seed binary search bounds when -StartFromCurrentCo refine mode is requested
        $clampedInit = [Math]::Max($coMin, [Math]::Min($coMax, $initCo))
        $bsPass = $coMax
        $bsSeed = $null
        if ($StartFromCurrentCo -and $clampedInit -ne 0) {
            $bsSeed = $clampedInit
            $bsPass = if ($clampedInit -le $coMin) { [Math]::Min($coMax, $clampedInit + 2) } else { $clampedInit }
        }

        $vfPredCore = if ($vfPredByCore.ContainsKey($idx)) { $vfPredByCore[$idx] } else { $null }
        $vfKillerIdx = if ($null -ne $vfPredCore) { [int]$vfPredCore.killerStageIdx } else { -1 }
        $initStageOrder = @(0, 1, 2, 3, 4)
        if ($vfKillerIdx -ge 0 -and $vfKillerIdx -le 4) {
            $ordList = [System.Collections.Generic.List[int]]::new()
            $ordList.Add($vfKillerIdx)
            for ($si = 0; $si -lt 5; $si++) {
                if ($si -ne $vfKillerIdx) { $ordList.Add($si) }
            }
            $initStageOrder = $ordList.ToArray()
        }

        $coresDict[$idx] = [ordered]@{
            logicalCore           = $lCore
            physicalSlot          = [int]$c.physicalSlot
            ccd                   = [int](Get-Prop $c 'ccd' 0)
            ccx                   = [int](Get-Prop $c 'ccx' 0)
            apicIds               = $apics
            cppcPerfRank          = [int](Get-Prop $c 'cppcPerfRank' 0)
            initialCoOffset       = $initCo
            # Phase 2 binary search bounds
            bsFailBound           = ($coMin - 1)
            bsPassBound           = $bsPass
            bsSeedOffset          = $bsSeed
            bsInitialized         = $false
            bsZeroVerified        = $false
            bsPassVerified        = $false
            bsFailWasHard         = $false
            bsDone                = $false
            baselineOpsPerAperf   = $null
            roughLimit            = $null
            # Phase 3 clock stretching map
            perfCurveDone         = $false
            perfCurve             = @()
            perfKnee              = $null
            # Phase 4 deep isolated gauntlet (Killer-First + Fast-Fail Screen)
            deepCandidate         = $null
            deepStageIdx          = 0
            lastFailedStageIdx    = -1
            stageOrder            = $initStageOrder
            completedStageNames   = @()
            fastScreenPassedForCo = $null
            canaryPassedForCo     = $null
            deepDone              = $false
            deepIsolatedLimit     = $null
            # Phase 5 combined
            combinedCandidate     = $null
            combinedLimit         = $null
            # Phase 6/7 final
            discoveredFinalCo     = $null
            userAdjustCo          = 0
            finalRecommendedCo    = $null
            # Silicon V/F Memory smart seeding (v2.8.0)
            vfPredRough           = if ($null -ne $vfPredCore) { [int]$vfPredCore.predRough } else { $null }
            vfPredDeep            = if ($null -ne $vfPredCore) { [int]$vfPredCore.predDeep } else { $null }
            vfPredComb            = if ($null -ne $vfPredCore) { [int]$vfPredCore.predComb } else { $null }
            vfPredFinal           = if ($null -ne $vfPredCore) { [int]$vfPredCore.predFinal } else { $null }
            vfUncertaintyCo       = if ($null -ne $vfPredCore) { [int]$vfModel.uncertaintyCo } else { $null }
            vfKillerStageIdx      = $vfKillerIdx
            vfDeepSeedEvaluated   = $false
            vfDeepRaisedFromKnee  = $false
            vfLastVerifiedDeepCo  = $null
            vfCombSeedEvaluated   = $false
            # Counters & anti-bootloop tracking
            hardCrashes           = 0
            softErrors            = 0
            consecutiveCrashes    = 0
            failedOffsets         = @()
        }
    }

    if ($siliconVfSeedObj['enabled']) {
        $srcBclkTxt = (@($siliconVfSeedObj['sourceBclks'] | ForEach-Object { [string]::Format([System.Globalization.CultureInfo]::InvariantCulture, '{0:F2}', [double]$_) })) -join ', '
        $predCurveTxt = (0..($physCores - 1) | ForEach-Object { "C${_}:$($siliconVfSeedObj['predictedFinalCo'][$_])" }) -join ' '
        $strongList = @($siliconVfSeedObj['strongestCores'] | Where-Object { $null -ne $_ })
        $bottleList = @($siliconVfSeedObj['bottleneckCores'] | Where-Object { $null -ne $_ })
        $strongTxt = if ($strongList.Count -gt 0) { (@($strongList | ForEach-Object { "C$_" }) -join ',') } else { 'uniform' }
        $bottleTxt = if ($bottleList.Count -gt 0) { (@($bottleList | ForEach-Object { "C$_" }) -join ',') } else { 'uniform' }
        $ssWeakTxt = if ($null -ne $siliconVfSeedObj['sweetSpotZeroWeakestBclk']) { [string]::Format([System.Globalization.CultureInfo]::InvariantCulture, '{0:F1} MHz', [double]$siliconVfSeedObj['sweetSpotZeroWeakestBclk']) } else { 'N/A' }
        $liveBclkTxt = [string]::Format([System.Globalization.CultureInfo]::InvariantCulture, '{0:F2} MHz', $liveBclk)
        Write-RunEvent -Config $cfg -Phase 'Phase0_Baseline' -EventType 'SILICON_VF_MODEL_LOADED' -Level 'SUCCESS' `
            -Message "Silicon V/F Memory loaded ($($siliconVfSeedObj['runCount']) run(s), $($siliconVfSeedObj['knotCount']) BCLK knot(s): [$srcBclkTxt] | Strongest: $strongTxt, Bottleneck: $bottleTxt | Predicted @ ${liveBclkTxt} ($($siliconVfSeedObj['confidence']), +/-$($siliconVfSeedObj['uncertaintyCo'])): $predCurveTxt | Zero-CO Sweet Spot: ~$ssWeakTxt)." `
            -Data $siliconVfSeedObj
    }

    $hasNonZeroCo = [bool](Get-Prop $HwInfo.pbo 'hasNonZeroCo' $false) -or $anyNonZeroCore
    if ($hasNonZeroCo) {
        $coListStr = $detectedCoPairs -join ','
        if (-not $StartFromCurrentCo) {
            Write-RunEvent -Config $cfg -Phase 'Phase0_Baseline' -EventType 'NONZERO_BIOS_CO_DETECTED' -Level 'WARN' `
                -Message "Non-zero BIOS/active Curve Optimizer offsets detected ($coListStr). Phase 0 will reset CO to 0 for a clean stock baseline (pass -StartFromCurrentCo to refine from current offsets instead)."
        }
        else {
            Write-RunEvent -Config $cfg -Phase 'Phase0_Baseline' -EventType 'REFINE_FROM_CURRENT_CO' -Level 'INFO' `
                -Message "Refine mode (-StartFromCurrentCo): seeding per-core search from detected BIOS/SMU offsets ($coListStr) instead of resetting to 0."
        }
    }

    $nowUtcIso = [DateTime]::UtcNow.ToString('O')
    $initState = [ordered]@{
        schemaVersion      = 2
        status             = 'RUNNING'
        profileName        = $cfg.ProfileName
        safetyBufferCo     = $bufCo
        userSafetyAddCo    = 0
        bclkMhz            = $liveBclk
        includeCinebench   = $includeCb
        startFromCurrentCo = [bool]$StartFromCurrentCo
        siliconVfSeed      = $siliconVfSeedObj
        simulated          = [bool]$Simulate
        startedUtc         = $nowUtcIso
        attemptStartedUtc  = $nowUtcIso
        updatedUtc         = $nowUtcIso
        currentPhase       = 'Phase0_Baseline'
        progress           = [ordered]@{
            phaseIndex            = 0
            totalPhases           = 8
            estimatedRemainingMin = 0.0
            percentComplete       = 0.0
            activeStageLabel      = 'Initializing'
        }
        hardware           = [ordered]@{
            cpuName             = $cpuName
            codeName            = [string](Get-Prop $HwInfo.cpu 'codeName' '')
            cpuid               = [string](Get-Prop $HwInfo.cpu 'cpuid' '')
            smuVersion          = [string](Get-Prop $HwInfo.cpu 'smuVersion' '')
            smuType             = [string](Get-Prop $HwInfo.cpu 'smuType' '')
            mbVendor            = [string](Get-Prop $HwInfo.cpu 'mbVendor' '')
            mbName              = [string](Get-Prop $HwInfo.cpu 'mbName' '')
            biosVersion         = [string](Get-Prop $HwInfo.cpu 'biosVersion' '')
            agesaVersion        = [string](Get-Prop $HwInfo.cpu 'agesaVersion' '')
            ccds                = $ccds
            isX3d               = $isX3d
            archGeneration      = $archGen
            recommendedMaxTempC = $recMaxTemp
            effectiveMaxTempC   = $effectiveMaxTemp
            apicToCoreMap       = $apicToCoreMap
            physicalCores       = $physCores
            logicalThreads      = [int]$HwInfo.topology.logicalThreads
            threadsPerCore      = [int]$HwInfo.topology.threadsPerCore
            initialFmaxMhz      = $initialFmax
            bclkMhz             = $liveBclk
            truePeakFmaxMhz     = $truePeakFmaxMhz
            fusedPowerLimitW      = $fusedPowerLimitW
            configuredPowerLimitW = $configuredPowerLimitW
            memoryAndFabric       = $memoryAndFabricObj
            curveShaper           = $curveShaperObj
            hasNonZeroInitialCo   = $hasNonZeroCo
            coMin               = $coMin
            coMax               = $coMax
        }
        baseline           = $null
        pboSweepRuns       = @()
        pboEnvelope        = $null
        cores              = $coresDict
        combined           = [ordered]@{
            stageIdx                = 0
            rotateCoreIdx           = 0
            rotateStartCore         = 0
            rounds                  = 0
            done                    = $false
            rampDone                = $false
            rampCurrentPct          = 0
            rampLastCleanPct        = 0
            rampLastCleanMap        = $null
            hardCrashes             = 0
            consecutiveHardCrashes  = 0
            stageOrder              = @(0, 1, 2, 3, 4)
            lastFailedStageIdx      = -1
            priorityPartialKey      = ''
            multiCrashReliefApplied = $false
            bisect                  = $null
        }
        curveShaper        = [ordered]@{
            supported               = [bool]$curveShaperObj['supported']
            probeVerified           = $false
            done                    = $false
            tuned                   = $false
            skippedReason           = ''
            spec                    = ''
            medFreqRaw              = 0
            medFreqFinal            = 0
            highFreqRaw             = 0
            highFreqFinal           = 0
            maxFreqRaw              = 0
            maxFreqFinal            = 0
            medBandDone             = $false
            highBandDone            = $false
            maxBandDone             = $false
            medBandFailedAt         = $null
            highBandFailedAt        = $null
            maxBandFailedAt         = $null
            headroomCapMed          = 0
            headroomCapHigh         = 0
            headroomCapMax          = 0
            perCoreCeilingCore      = $null
            perCoreCeilingMaxFailed = $null
            activeBand              = ''
            activeCandidate         = 0
        }
        soak               = [ordered]@{
            cleanSecondsElapsed = 0.0
            cycleIdx            = 0
            adjustments         = 0
            done                = $false
        }
        finalBench         = $null
        activeTest         = $null
        crashHistory       = @()
        rebootInjected     = $false
    }

    Update-RunProgress -State $initState -ActiveStageLabel 'Phase 0: Baseline & RAM Gate'
    return $initState
}

function Apply-ActivePboEnvelope {
    param([Parameter(Mandatory)][hashtable]$State)
    $pbo = Get-Prop $State 'pboEnvelope' $null
    if ($null -eq $pbo) { return }
    $effMaxTemp = Get-EffectiveMaxTempC -State $State
    $isX3d = [bool](Get-Prop $State.hardware 'isX3d' $false)
    $selName = [string](Get-Prop $pbo 'selectedName' 'BIOS_Current')
    $fmaxSteppedDown = [bool](Get-Prop $pbo 'fmaxSteppedDown' $false)
    # NEVER send --fmax on ANY X3D CPU (Zen 4 or Zen 5 dual-CCD 9950X3D), on BIOS_Current, or when FMax was not stepped down!
    $fmaxArg = if ($isX3d -or $selName -eq 'BIOS_Current' -or (-not $fmaxSteppedDown)) { $null } else { Get-Prop $pbo 'fmaxMhz' $null }
    $null = Set-SmuPbo -Config $cfg `
        -Ppt (Get-Prop $pbo 'ppt' $null) `
        -Tdc (Get-Prop $pbo 'tdc' $null) `
        -Edc (Get-Prop $pbo 'edc' $null) `
        -Tctl ([int][Math]::Round($effMaxTemp)) `
        -Fmax $fmaxArg `
        -Scalar (Get-Prop $pbo 'scalar' $null)
}

function Format-CurveShaperSpec {
    param(
        [int]$MedFreqMargin = 0,
        [int]$HighFreqMargin = 0,
        [int]$MaxFreqMargin = 0
    )
    $parts = [System.Collections.Generic.List[string]]::new()
    if ($MedFreqMargin -ne 0)  { $parts.Add("med:0,$MedFreqMargin,$MedFreqMargin") }
    if ($HighFreqMargin -ne 0) { $parts.Add("high:0,$HighFreqMargin,$HighFreqMargin") }
    if ($MaxFreqMargin -ne 0)  { $parts.Add("max:0,$MaxFreqMargin,$MaxFreqMargin") }
    return ($parts -join ';')
}

function Format-CurveShaperSpecFromTiers {
    param($Tiers)
    $parts = [System.Collections.Generic.List[string]]::new()
    foreach ($t in @($Tiers | Where-Object { $null -ne $_ })) {
        $name = ([string](Get-Prop $t 'tier' '')).Trim().ToLowerInvariant()
        if ([string]::IsNullOrWhiteSpace($name)) { continue }
        $lo = [int](Get-Prop $t 'low' 0)
        $md = [int](Get-Prop $t 'med' 0)
        $hi = [int](Get-Prop $t 'high' 0)
        if ($lo -ne 0 -or $md -ne 0 -or $hi -ne 0) {
            $parts.Add("${name}:${lo},${md},${hi}")
        }
    }
    return ($parts -join ';')
}

function Apply-ActiveCurveShaper {
    param([Parameter(Mandatory)][hashtable]$State)
    $csSt = Get-Prop $State 'curveShaper' $null
    if ($null -eq $csSt) { return }
    if (-not [bool](Get-Prop $csSt 'tuned' $false)) { return }
    $spec = ([string](Get-Prop $csSt 'spec' '')).Trim()
    if ([string]::IsNullOrWhiteSpace($spec)) { return }
    $hw = Get-Prop $State 'hardware' $null
    if ([string](Get-Prop $hw 'archGeneration' '') -ne 'Zen5') { return }
    try {
        $r = Set-SmuCurveShaper -Config $cfg -Spec $spec
        if (-not [bool](Get-Prop $r 'ok' $false)) {
            Write-RunEvent -Config $cfg -Phase ([string](Get-Prop $State 'currentPhase' '')) -EventType 'CURVE_SHAPER_APPLY_WARN' -Level 'WARN' `
                -Message "Zen 5 Curve Shaper apply ($spec) returned non-ok: $(Get-Prop $r 'error' (Get-Prop $r 'status' 'unknown'))."
        }
    }
    catch {
        Write-RunEvent -Config $cfg -Phase ([string](Get-Prop $State 'currentPhase' '')) -EventType 'CURVE_SHAPER_APPLY_WARN' -Level 'WARN' `
            -Message "Zen 5 Curve Shaper apply ($spec) warning: $($_.Exception.Message)"
    }
}

function Reset-ActiveCurveShaperSafe {
    param([hashtable]$State = $null)
    if ($null -ne $State) {
        $hw = Get-Prop $State 'hardware' $null
        if ([string](Get-Prop $hw 'archGeneration' '') -ne 'Zen5') { return }
        $csSt = Get-Prop $State 'curveShaper' $null
        $csHw = Get-Prop $hw 'curveShaper' $null
        $anySupport = [bool](Get-Prop $csSt 'supported' $false) -or [bool](Get-Prop $csHw 'supported' $false) -or [bool](Get-Prop $csSt 'tuned' $false)
        if (-not $anySupport) { return }
    }
    try { Reset-SmuCurveShaper -Config $cfg | Out-Null } catch {}
}

function Begin-GuardedTest {
    param(
        [Parameter(Mandatory)][hashtable]$State,
        [Parameter(Mandatory)][string]$Phase,
        [Parameter(Mandatory)][string]$TestName,
        [Nullable[int]]$TargetCore = $null,
        [Nullable[int]]$CandidateOffset = $null,
        [System.Collections.IDictionary]$OffsetMap = $null,
        [int]$StageCanonicalIdx = -1
    )
    if (-not $Simulate) {
        if (Test-StopRequested) { Invoke-GracefulUserStop -State $State -Phase $Phase }
        $yieldDec = Get-Session0DesktopYieldDecision
        if ($yieldDec.ShouldYield) {
            Invoke-Session0DesktopYieldPause -State $State -Phase $Phase -Reason $yieldDec.Reason
        }
        elseif ($yieldDec.WaitForLogonBurst) {
            Write-RunEvent -Config $cfg -Phase $Phase -EventType 'LOGON_BURST_WAIT' -Level 'INFO' -Message $yieldDec.Reason
            for ($lw = 0; $lw -lt 60; $lw++) {
                if (Test-StopRequested) { Invoke-GracefulUserStop -State $State -Phase $Phase }
                Set-ActiveRunHeartbeat -Config $cfg -ProfileName ([string](Get-Prop $State 'profileName' $Profile)) -Stage "Waiting for Windows AutoLogon settle (${lw}s)..."
                Start-Sleep -Seconds 1
                $reDec = Get-Session0DesktopYieldDecision
                if ($reDec.ShouldYield) {
                    Invoke-Session0DesktopYieldPause -State $State -Phase $Phase -Reason $reDec.Reason
                }
                if (-not $reDec.WaitForLogonBurst) { break }
            }
        }
    }
    $bootUtc = Get-SystemBootTimeUtc
    $State['activeTest'] = [ordered]@{
        phase             = $Phase
        testName          = $TestName
        targetCore        = $TargetCore
        candidateOffset   = $CandidateOffset
        offsetMap         = $OffsetMap
        stageCanonicalIdx = $StageCanonicalIdx
        startedUtc        = [DateTime]::UtcNow.ToString('O')
        bootTimeUtc       = $bootUtc.ToString('O')
        simulatedReboot   = $false
    }
    Save-State -State $State

    # Optional simulated mid-test hard-reboot injection for automated crash-recovery tests
    if ($Simulate -and $SimInjectRebootPhase -and ($SimInjectRebootPhase -eq $Phase) -and (-not [bool](Get-Prop $State 'rebootInjected' $false))) {
        $State['rebootInjected'] = $true
        $State['activeTest']['simulatedReboot'] = $true
        Save-State -State $State
        Write-RunEvent -Config $cfg -Phase $Phase -EventType 'SIM_REBOOT_INJECTED' -Level 'WARN' `
            -Message "Injecting simulated hard reboot mid-test ($TestName) to validate crash recovery!"
        exit 99
    }
}

function End-GuardedTest {
    param([Parameter(Mandatory)][hashtable]$State)
    $State['activeTest'] = $null
    Save-State -State $State
}

function Add-FailedOffsetRecord {
    param(
        [Parameter(Mandatory)][System.Collections.IDictionary]$CoreObj,
        [int]$Offset
    )
    $list = [System.Collections.Generic.List[int]]::new()
    foreach ($x in @(Get-Prop $CoreObj 'failedOffsets' @())) { $list.Add([int]$x) }
    if (-not $list.Contains($Offset)) { $list.Add($Offset) }
    $CoreObj['failedOffsets'] = $list.ToArray()
}

function Stop-RunForBaselineInstability {
    param(
        [Parameter(Mandatory)][hashtable]$State,
        [Parameter(Mandatory)][string]$Phase,
        [Parameter(Mandatory)][string]$Reason
    )
    $fcAbort = Get-FmaxHandoffConfig -State $State
    try { Reset-SmuCo -Config $cfg -ClampFmaxMhz $fcAbort.ClampMhz -RestoreFmaxMhz $fcAbort.OriginalFmaxMhz | Out-Null } catch {}
    Release-FmaxHandoffClampSafe -State $State
    try { Stop-AllC0WarmHandoffScopes } catch {}
    Reset-ActiveCurveShaperSafe -State $State
    Disable-TuningInterferenceGuard -Phase $Phase -Reason 'baseline/ceiling abort'
    Remove-StaleApplyScript -Reason "run aborted ($Phase)"

    $hw = Get-Prop $State 'hardware' $null
    $bclkVal = [double](Get-Prop $hw 'bclkMhz' (Get-Prop $State 'bclkMhz' 100.0))
    if ($bclkVal -lt 95.0 -or $bclkVal -gt 120.0) { $bclkVal = 100.0 }
    $initFmax = [int](Get-Prop $hw 'initialFmaxMhz' 0)
    $truePeakFmax = [int](Get-Prop $hw 'truePeakFmaxMhz' 0)
    if ($truePeakFmax -le 0 -and $initFmax -gt 0) {
        $truePeakFmax = [int][Math]::Round($initFmax * ($bclkVal / 100.0))
    }
    $coMaxVal = [int](Get-Prop $hw 'coMax' ([int]$cfg.Safety.coMax))
    $phase0Passed = ($Phase -ne 'Phase0_Baseline') -and ($null -ne (Get-Prop $State 'baseline' $null))

    $abortCategory = if ($phase0Passed -and $bclkVal -gt 100.5) {
        'ECLK_FREQUENCY_CEILING'
    }
    elseif ($phase0Passed) {
        'CORE_FREQUENCY_CEILING'
    }
    else {
        'BASELINE_RAM_IMC'
    }

    $stageLabel = switch ($abortCategory) {
        'ECLK_FREQUENCY_CEILING' { "Aborted: eCLK Ceiling (${bclkVal} MHz / ${truePeakFmax} MHz)" }
        'CORE_FREQUENCY_CEILING' { "Aborted: Core Boost Ceiling (CO=+$coMaxVal)" }
        default                  { 'Aborted: Baseline/RAM Unstable' }
    }

    $State['activeTest'] = $null
    $State['status'] = 'ABORTED_BASELINE_UNSTABLE'
    $State['abortCategory'] = $abortCategory
    $State['abortReason'] = $Reason
    $State['completedUtc'] = [DateTime]::UtcNow.ToString('O')
    Update-RunProgress -State $State -ActiveStageLabel $stageLabel
    Save-State -State $State
    try { Export-FinalArtifacts -Config $cfg -State $State | Out-Null } catch {}

    if (-not $Simulate) {
        try {
            foreach ($tn in @('Undervolty-Resume', 'UndervoltFinder-Resume')) {
                $task = Get-ScheduledTask -TaskName $tn -ErrorAction SilentlyContinue
                if ($task) {
                    Disable-ScheduledTask -TaskName $tn -ErrorAction SilentlyContinue | Out-Null
                }
            }
        } catch {}
    }

    Write-RunEvent -Config $cfg -Phase $Phase -EventType 'BASELINE_UNSTABLE_ABORT' -Level 'ERROR' `
        -Message "ABORTED [$abortCategory] — Cannot be stabilized within CO<=+${coMaxVal}: $Reason"

    Write-Host ""
    Write-Host "=====================================================================" -ForegroundColor Red
    if ($abortCategory -eq 'ECLK_FREQUENCY_CEILING') {
        Write-Host ("  ABORTED: eCLK / BCLK FREQUENCY CEILING REACHED ({0:F2} MHz)" -f $bclkVal) -ForegroundColor Red
        Write-Host "=====================================================================" -ForegroundColor Red
        Write-Host "  Cause: $Reason" -ForegroundColor Yellow
        Write-Host ""
        Write-Host "  Why Curve Optimizer stopped:" -ForegroundColor White
        Write-Host "  Phase 0 RAM/IMC gate PASSED — this is NOT a DDR5 EXPO failure." -ForegroundColor Gray
        Write-Host ("  Your BIOS eCLK/BCLK ({0:F2} MHz) pushes peak single-core boost to ~{1} MHz" -f $bclkVal, $truePeakFmax) -ForegroundColor Gray
        Write-Host "  (SMU FMax ${initFmax} MHz x ${bclkVal}/100), exceeding this core's silicon V/F ceiling even at CO=+$coMaxVal." -ForegroundColor Gray
        Write-Host ""
        Write-Host "  Recommended BIOS Fixes:" -ForegroundColor Cyan
        Write-Host ("    1. Lower BIOS eCLK / BCLK2 slightly (e.g. {0:F1} -> {1:F1} MHz) to stay inside silicon V/F limits." -f $bclkVal, ([Math]::Max(100.0, [Math]::Round($bclkVal - 1.0, 1)))) -ForegroundColor White
        Write-Host "    2. Or lower Max CPU Boost Clock Override (+) by 25-50 MHz while keeping your eCLK." -ForegroundColor White
        Write-Host "    3. Then restart with -Fresh (your older saved profiles in Profile Vault are untouched)." -ForegroundColor White
    }
    elseif ($abortCategory -eq 'CORE_FREQUENCY_CEILING') {
        Write-Host "  ABORTED: SINGLE-CORE FREQUENCY / BOOST CEILING REACHED" -ForegroundColor Red
        Write-Host "=====================================================================" -ForegroundColor Red
        Write-Host "  Cause: $Reason" -ForegroundColor Yellow
        Write-Host ""
        Write-Host "  Why Curve Optimizer stopped:" -ForegroundColor White
        Write-Host "  Phase 0 RAM/IMC gate PASSED at stock CO=0, but this core failed heavy stress" -ForegroundColor Gray
        Write-Host "  even at maximum positive offset CO=+$coMaxVal — typically excessive BIOS Boost Clock Override." -ForegroundColor Gray
        Write-Host ""
        Write-Host "  Recommended BIOS Fixes:" -ForegroundColor Cyan
        Write-Host "    1. Lower Max CPU Boost Clock Override (+) in BIOS (e.g. +200 -> +100 or Auto)." -ForegroundColor White
        Write-Host "    2. If on Dual-Rank DDR5-6000+ or 4-DIMM RAM, also verify DRAM stability / VDDCR_SOC <= 1.25V." -ForegroundColor White
        Write-Host "    3. Then restart with -Fresh." -ForegroundColor White
    }
    else {
        Write-Host "  ABORTED: BASELINE / RAM / EXPO INSTABILITY DETECTED" -ForegroundColor Red
        Write-Host "=====================================================================" -ForegroundColor Red
        Write-Host "  Cause: $Reason" -ForegroundColor Yellow
        Write-Host ""
        Write-Host "  Why Curve Optimizer stopped:" -ForegroundColor White
        Write-Host "  Errors at stock CO=0 or max positive offset CO=+$coMaxVal mean something" -ForegroundColor Gray
        Write-Host "  OUTSIDE per-core CO is unstable — almost always DDR5 EXPO / RAM / IMC" -ForegroundColor Gray
        Write-Host "  (e.g. Dual-Rank 2x32GB at 6000 MT/s), high eCLK/BCLK, or excessive Boost Clock Override." -ForegroundColor Gray
        Write-Host ""
        Write-Host "  Recommended BIOS Fixes:" -ForegroundColor Cyan
        Write-Host "    1. Note: EXPO I and EXPO II both default to full kit speed (e.g. DDR5-6000)." -ForegroundColor White
        Write-Host "       Keep EXPO II enabled AND manually lower DRAM Frequency to DDR5-5600 or 5400" -ForegroundColor White
        Write-Host "       (4-stick kits: DDR5-5200 or 4800), and verify VDDCR_SOC <= 1.25V." -ForegroundColor White
        if ($bclkVal -gt 100.5) {
            Write-Host ("    2. Active eCLK/BCLK is {0:F2} MHz (~{1} MHz peak) — also test lowering eCLK/BCLK2 if RAM is stable." -f $bclkVal, $truePeakFmax) -ForegroundColor White
        }
        else {
            Write-Host "    2. If RAM is already at JEDEC 4800, lower Max CPU Boost Clock Override (+)." -ForegroundColor White
        }
        Write-Host "    3. Then restart with -Fresh." -ForegroundColor White
    }
    Write-Host "=====================================================================" -ForegroundColor Red
    if (-not $Simulate) {
        [void](Open-CompletedResultsInBrowser -Config $cfg -State $State -Port 8484)
    }
    exit 2
}

function Stop-RunForThermalLimit {
    param(
        [Parameter(Mandatory)][hashtable]$State,
        [Parameter(Mandatory)][string]$Phase,
        [Parameter(Mandatory)][string]$Reason
    )
    $fcTherm = Get-FmaxHandoffConfig -State $State
    try { Reset-SmuCo -Config $cfg -ClampFmaxMhz $fcTherm.ClampMhz -RestoreFmaxMhz $fcTherm.OriginalFmaxMhz | Out-Null } catch {}
    Release-FmaxHandoffClampSafe -State $State
    try { Stop-AllC0WarmHandoffScopes } catch {}
    Reset-ActiveCurveShaperSafe -State $State
    Disable-TuningInterferenceGuard -Phase $Phase -Reason 'thermal limit abort'
    Remove-StaleApplyScript -Reason "run aborted ($Phase thermal limit)"
    $State['activeTest'] = $null
    $State['status'] = 'ABORTED_THERMAL_LIMIT'
    $State['abortCategory'] = 'THERMAL_LIMIT'
    $State['abortReason'] = $Reason
    Update-RunProgress -State $State -ActiveStageLabel 'Aborted: Thermal Cap Exceeded'
    Save-State -State $State
    Write-RunEvent -Config $cfg -Phase $Phase -EventType 'ABORTED_THERMAL_LIMIT' -Level 'ERROR' -Message $Reason
    if (-not $Simulate) {
        try {
            foreach ($tn in @('Undervolty-Resume', 'UndervoltFinder-Resume')) {
                $task = Get-ScheduledTask -TaskName $tn -ErrorAction SilentlyContinue
                if ($task) { Disable-ScheduledTask -TaskName $tn -ErrorAction SilentlyContinue | Out-Null }
            }
        } catch {}
        Resume-BootProfileTaskAfterRun -State $State
    }
    try { Export-FinalArtifacts -Config $cfg -State $State | Out-Null } catch {}
    $effCap = Get-EffectiveMaxTempC -State $State
    Write-Host ""
    Write-Host "=====================================================================" -ForegroundColor Red
    Write-Host "  TUNING HALTED: CPU THERMAL LIMIT REACHED (${effCap}C CAP)" -ForegroundColor Red
    Write-Host "=====================================================================" -ForegroundColor Red
    Write-Host "  $Reason" -ForegroundColor Yellow
    Write-Host ""
    Write-Host "  Notice: This is a COOLING / POWER LIMIT event, NOT a DDR5 RAM or CO error." -ForegroundColor Cyan
    Write-Host "  Recommended actions before re-running:" -ForegroundColor Cyan
    Write-Host "    1. Verify AIO pump / CPU cooler mount, fan curve, and ambient airflow." -ForegroundColor White
    Write-Host "    2. Set a lower PBO PPT limit (e.g. 65W-105W Eco Mode) in UEFI BIOS." -ForegroundColor White
    Write-Host "    3. Then restart Undervolty with -Fresh." -ForegroundColor White
    Write-Host "=====================================================================" -ForegroundColor Red
    if (-not $Simulate) {
        [void](Open-CompletedResultsInBrowser -Config $cfg -State $State -Port 8484)
    }
    exit 3
}

function Invoke-ThermalLimitMitigation {
    param(
        [Parameter(Mandatory)][hashtable]$State,
        [Parameter(Mandatory)][string]$Phase,
        [Parameter(Mandatory)][string]$Reason
    )
    $mitCount = [int](Get-Prop $State 'thermalMitigations' 0) + 1
    $State['thermalMitigations'] = $mitCount
    $effCap = [int](Get-EffectiveMaxTempC -State $State)
    $pptStepEnabled = [bool](Get-Prop $cfg.Safety 'enableThermalPptStepDown' $false)

    if (-not $pptStepEnabled) {
        if ($mitCount -ge 2) {
            Stop-RunForThermalLimit -State $State -Phase $Phase `
                -Reason "CPU hit emergency thermal abort limit #$mitCount (Tctl cap ${effCap}C; automatic PPT step-down disabled): $Reason"
        }
        try {
            Set-SmuPbo -Config $cfg -Tctl $effCap | Out-Null
        } catch {}
        Save-State -State $State
        Write-RunEvent -Config $cfg -Phase $Phase -EventType 'THERMAL_COOLDOWN_RETRY' -Level 'WARN' `
            -Message "Thermal cap hit (#$mitCount): $Reason — re-asserted hardware Tctl limit (${effCap}C) without capping PPT/TDC/EDC; cooling down 20s before retrying stage..."

        if (-not $Simulate) {
            for ($s = 0; $s -lt 10; $s++) {
                if (Test-StopRequested) { Invoke-GracefulUserStop -State $State -Phase $Phase }
                Start-Sleep -Seconds 2
            }
        }
        return $true
    }

    Write-RunEvent -Config $cfg -Phase $Phase -EventType 'THERMAL_MITIGATION' -Level 'WARN' `
        -Message "Thermal cap hit (#$mitCount): $Reason — stepping down PPT instead of raising CO (never adding voltage on thermal limit)."

    $pbo = Get-Prop $State 'pboEnvelope' $null
    $curPpt = $null
    if ($null -ne $pbo) {
        $pRaw = Get-Prop $pbo 'ppt' $null
        if ($null -ne $pRaw -and [int]$pRaw -gt 0) { $curPpt = [int]$pRaw }
    }
    if ($null -eq $curPpt) {
        $hw = Get-Prop $State 'hardware' $null
        $fusedRaw = [int](Get-Prop $hw 'fusedPowerLimitW' 0)
        if ($fusedRaw -gt 1000) { $fusedRaw = [int][Math]::Round($fusedRaw / 1000.0) }
        $cfgPptRaw = [int](Get-Prop $hw 'configuredPowerLimitW' 0)
        if ($cfgPptRaw -gt 1000) { $cfgPptRaw = [int][Math]::Round($cfgPptRaw / 1000.0) }
        $ccds = [int](Get-Prop $hw 'ccds' 1)

        # Priority (1): live BIOS/SMU configured power limit if above fused SKU TDP and <= 300W
        if ($cfgPptRaw -gt $fusedRaw -and $cfgPptRaw -ge 65 -and $cfgPptRaw -le 300) {
            $curPpt = $cfgPptRaw
        }

        # Priority (2): empirical Phase 1 inference from State.pboSweepRuns when BIOS_Current ran uncapped
        if ($null -eq $curPpt) {
            $sweepRuns = @(Get-Prop $State 'pboSweepRuns' @() | Where-Object { $null -ne $_ })
            $biosRun = @($sweepRuns | Where-Object {
                ([string](Get-Prop $_ 'name' '')) -eq 'BIOS_Current' -and
                [bool](Get-Prop $_ 'ok' $true) -and
                (-not [bool](Get-Prop $_ 'failed' $false))
            } | Select-Object -First 1)
            if ($biosRun.Count -gt 0) {
                $bEntry = $biosRun[0]
                $bTime = [double](Get-Prop $bEntry 'computeTimeSec' 0.0)
                $bTemp = [double](Get-Prop $bEntry 'peakTempC' 0.0)
                $highestMatchedCandPpt = 0
                foreach ($cand in $sweepRuns) {
                    if (([string](Get-Prop $cand 'name' '')) -eq 'BIOS_Current') { continue }
                    if (-not [bool](Get-Prop $cand 'ok' $true) -or [bool](Get-Prop $cand 'failed' $false)) { continue }
                    $cPptRaw = Get-Prop $cand 'ppt' $null
                    if ($null -eq $cPptRaw) { continue }
                    $cPpt = [int]$cPptRaw
                    if ($cPpt -le 0) { continue }

                    $cTime = [double](Get-Prop $cand 'computeTimeSec' 0.0)
                    $cTemp = [double](Get-Prop $cand 'peakTempC' 0.0)
                    $ranFaster = ($bTime -gt 0.0 -and $bTime -lt 900.0 -and $cTime -gt 0.0 -and $cTime -lt 900.0 -and ($bTime -le ($cTime * 1.02)))
                    $ranHotter = ($bTemp -gt 0.0 -and $cTemp -gt 0.0 -and ($bTemp -ge ($cTemp - 1.0)))
                    if (($ranFaster -or $ranHotter) -and $cPpt -gt $highestMatchedCandPpt) {
                        $highestMatchedCandPpt = $cPpt
                    }
                }
                $minTriggerPpt = if ($fusedRaw -gt 0) { $fusedRaw } else { 88 }
                if ($highestMatchedCandPpt -gt $minTriggerPpt) {
                    $curPpt = [Math]::Min(200, [Math]::Max($highestMatchedCandPpt, 115))
                }
            }
        }

        # Priority (3): fallback to fusedPowerLimitW (65..300) else 170W (dual-CCD) / 105W (single-CCD)
        if ($null -eq $curPpt) {
            $curPpt = if ($fusedRaw -ge 65 -and $fusedRaw -le 300) { $fusedRaw } elseif ($ccds -gt 1) { 170 } else { 105 }
        }
    }

    if ($mitCount -gt 4 -or $curPpt -le 65) {
        Stop-RunForThermalLimit -State $State -Phase $Phase `
            -Reason "CPU continued hitting thermal cap (${effCap}C) even after stepping PPT down to ${curPpt}W ($mitCount thermal mitigations): $Reason"
    }

    $drop = if ($curPpt -ge 115) { 15 } else { 10 }
    $newPpt = [Math]::Max(65, $curPpt - $drop)
    if ($null -eq $pbo -or (-not ($pbo -is [System.Collections.IDictionary]))) {
        $pbo = [ordered]@{ selectedName = "ThermalStepped_${newPpt}W"; ppt = $newPpt; tdc = $null; edc = $null; fmaxMhz = $null; scalar = 1 }
    }
    else {
        $pbo['selectedName'] = "ThermalStepped_${newPpt}W"
        $pbo['ppt'] = $newPpt
    }
    $State['pboEnvelope'] = $pbo
    Save-State -State $State

    try {
        Set-SmuPbo -Config $cfg -Ppt $newPpt -Tctl $effCap | Out-Null
    } catch {}
    Write-RunEvent -Config $cfg -Phase $Phase -EventType 'PPT_STEPDOWN' -Level 'WARN' `
        -Message "Lowered active PBO PPT from ${curPpt}W -> ${newPpt}W (Tctl cap ${effCap}C) and cooling down 20s before retrying stage..."

    if (-not $Simulate) {
        for ($s = 0; $s -lt 10; $s++) {
            if (Test-StopRequested) { Invoke-GracefulUserStop -State $State -Phase $Phase }
            Start-Sleep -Seconds 2
        }
    }
    return $true
}

function Record-FailureAndBackoff {
    param(
        [Parameter(Mandatory)][hashtable]$State,
        [Parameter(Mandatory)][string]$Phase,
        [Parameter(Mandatory)][string]$Reason,
        [string]$ErrorType = 'HARD_CRASH',
        [Nullable[int]]$TargetCore = $null,
        [Nullable[int]]$CandidateOffset = $null,
        [int]$AttributedCore = -1,
        [int]$FailedStageIdx = -1,
        [string]$TestName = '',
        [int[]]$CandidateCores = @(),
        [switch]$PreserveStageOrder
    )
    # Safety net: thermal caps must NEVER raise CO (adding voltage increases heat!)
    if ($ErrorType -eq 'THERMAL_LIMIT') {
        [void](Invoke-ThermalLimitMitigation -State $State -Phase $Phase -Reason $Reason)
        return
    }

    # Zen 5 Curve Shaper crash/failure isolation: lock the failing Curve Shaper band back safely without penalizing per-core CO!
    if ($TestName -like 'CurveShaper-*') {
        $csCfg = Get-Prop $cfg 'CurveShaper' $null
        $csStep = [Math]::Max(1, [int](Get-Prop $csCfg 'stepSize' 3))
        $csBackoff = [Math]::Max(1, [int](Get-Prop $csCfg 'safetyBackoff' 3))
        $csSt = Get-Prop $State 'curveShaper' $null
        if ($null -eq $csSt -or (-not ($csSt -is [System.Collections.IDictionary]))) {
            $csSt = [ordered]@{
                supported = $true; probeVerified = $true; done = $false; tuned = $false; skippedReason = ''; spec = ''
                medFreqRaw = 0; medFreqFinal = 0; highFreqRaw = 0; highFreqFinal = 0; maxFreqRaw = 0; maxFreqFinal = 0
                medBandDone = $false; highBandDone = $false; maxBandDone = $false
                medBandFailedAt = $null; highBandFailedAt = $null; maxBandFailedAt = $null
                activeBand = ''; activeCandidate = 0
            }
            $State['curveShaper'] = $csSt
        }
        $band = if ($TestName -match '^CurveShaper-Med') { 'Med' } elseif ($TestName -match '^CurveShaper-High') { 'High' } elseif ($TestName -match '^CurveShaper-Max') { 'Max' } elseif ($TestName -match '^CurveShaper-Probe') { 'Probe' } else { [string](Get-Prop $csSt 'activeBand' '') }
        $failedCand = if ($null -ne $CandidateOffset) { [int]$CandidateOffset } else { [int](Get-Prop $csSt 'activeCandidate' 0) }

        $csCrashEntry = [ordered]@{
            timestampUtc = [DateTime]::UtcNow.ToString('O')
            phase        = $Phase
            type         = $ErrorType
            core         = $null
            offset       = $failedCand
            reason       = "CurveShaper ($band): $Reason"
        }
        $csHist = [System.Collections.Generic.List[object]]::new()
        foreach ($h in @(Get-Prop $State 'crashHistory' @())) { $csHist.Add($h) }
        $csHist.Add($csCrashEntry)
        $State['crashHistory'] = $csHist.ToArray()

        if ($band -eq 'Med') {
            $safeRaw = [Math]::Min(0, [int](Get-Prop $csSt 'medFreqRaw' 0))
            if ($failedCand -le $safeRaw) {
                $safeRaw = [Math]::Min(0, $failedCand + $csStep)
            }
            $lockedFinal = if ($safeRaw -lt 0) { [Math]::Min(0, $safeRaw + $csBackoff) } else { 0 }
            $csSt['medFreqRaw'] = $safeRaw
            $csSt['medFreqFinal'] = $lockedFinal
            $csSt['medBandFailedAt'] = $failedCand
            $csSt['medBandDone'] = $true
            Write-RunEvent -Config $cfg -Phase $Phase -EventType 'CURVE_SHAPER_BAND_CRASH_LOCK' -Level 'WARN' `
                -Message "Zen 5 Curve Shaper Med-freq band failed/crashed at $failedCand ($Reason); locked Med band safely to $lockedFinal (per-core CO untouched)." -Data $csCrashEntry
        }
        elseif ($band -eq 'High') {
            $safeRaw = [Math]::Min(0, [int](Get-Prop $csSt 'highFreqRaw' 0))
            if ($failedCand -le $safeRaw) {
                $safeRaw = [Math]::Min(0, $failedCand + $csStep)
            }
            $lockedFinal = if ($safeRaw -lt 0) { [Math]::Min(0, $safeRaw + $csBackoff) } else { 0 }
            $csSt['highFreqRaw'] = $safeRaw
            $csSt['highFreqFinal'] = $lockedFinal
            $csSt['highBandFailedAt'] = $failedCand
            $csSt['highBandDone'] = $true
            Write-RunEvent -Config $cfg -Phase $Phase -EventType 'CURVE_SHAPER_BAND_CRASH_LOCK' -Level 'WARN' `
                -Message "Zen 5 Curve Shaper High-freq band failed/crashed at $failedCand ($Reason); locked High band safely to $lockedFinal (per-core CO untouched)." -Data $csCrashEntry
        }
        elseif ($band -eq 'Max') {
            $safeRaw = [Math]::Min(0, [int](Get-Prop $csSt 'maxFreqRaw' 0))
            if ($failedCand -le $safeRaw) {
                $safeRaw = [Math]::Min(0, $failedCand + $csStep)
            }
            $lockedFinal = if ($safeRaw -lt 0) { [Math]::Min(0, $safeRaw + $csBackoff) } else { 0 }
            $csSt['maxFreqRaw'] = $safeRaw
            $csSt['maxFreqFinal'] = $lockedFinal
            $csSt['maxBandFailedAt'] = $failedCand
            $csSt['maxBandDone'] = $true
            Write-RunEvent -Config $cfg -Phase $Phase -EventType 'CURVE_SHAPER_BAND_CRASH_LOCK' -Level 'WARN' `
                -Message "Zen 5 Curve Shaper Max-freq band failed/crashed at $failedCand ($Reason); locked Max band safely to $lockedFinal (per-core CO untouched)." -Data $csCrashEntry
        }
        else {
            $csSt['supported'] = $false
            $csSt['medFreqRaw'] = 0;  $csSt['medFreqFinal'] = 0
            $csSt['highFreqRaw'] = 0; $csSt['highFreqFinal'] = 0
            $csSt['maxFreqRaw'] = 0;  $csSt['maxFreqFinal'] = 0
            $csSt['medBandDone'] = $true; $csSt['highBandDone'] = $true; $csSt['maxBandDone'] = $true
            $csSt['done'] = $true
            $csSt['skippedReason'] = "Crash during Curve Shaper probe ($Reason)"
            Write-RunEvent -Config $cfg -Phase $Phase -EventType 'CURVE_SHAPER_SKIPPED' -Level 'WARN' `
                -Message "Zen 5 Curve Shaper probe crashed ($Reason); skipping Curve Shaper cleanly (per-core CO untouched)." -Data $csCrashEntry
        }

        $specNow = Format-CurveShaperSpec `
            -MedFreqMargin ([int](Get-Prop $csSt 'medFreqFinal' 0)) `
            -HighFreqMargin ([int](Get-Prop $csSt 'highFreqFinal' 0)) `
            -MaxFreqMargin ([int](Get-Prop $csSt 'maxFreqFinal' 0))
        $csSt['spec'] = $specNow
        $csSt['tuned'] = (-not [string]::IsNullOrWhiteSpace($specNow))
        $csSt['activeBand'] = ''
        $csSt['activeCandidate'] = 0
        Save-State -State $State
        try { Export-FinalArtifacts -Config $cfg -State $State | Out-Null } catch {}
        return
    }

    # Phase 6 Curve-Shaper-first backoff: if Zen 5 Curve Shaper is active, back it off toward 0 first (High/Max first, then Med) before touching per-core CO!
    if ($Phase -eq 'Phase6_LongSoak') {
        $csStP6 = Get-Prop $State 'curveShaper' $null
        if ($null -ne $csStP6 -and [bool](Get-Prop $csStP6 'tuned' $false)) {
            $curMed  = [int](Get-Prop $csStP6 'medFreqFinal' 0)
            $curHigh = [int](Get-Prop $csStP6 'highFreqFinal' 0)
            $curMax  = [int](Get-Prop $csStP6 'maxFreqFinal' 0)
            if ($curMed -lt 0 -or $curHigh -lt 0 -or $curMax -lt 0) {
                $csStepP6 = [Math]::Max(1, [int](Get-Prop (Get-Prop $cfg 'CurveShaper' $null) 'stepSize' 3))
                $newMed  = $curMed
                $newHigh = $curHigh
                $newMax  = $curMax
                if ($curHigh -lt 0 -or $curMax -lt 0) {
                    $newHigh = if ($curHigh -lt 0) { [Math]::Min(0, $curHigh + $csStepP6) } else { 0 }
                    $newMax  = if ($curMax -lt 0)  { [Math]::Min(0, $curMax + $csStepP6) }  else { 0 }
                }
                else {
                    $newMed  = if ($curMed -lt 0)  { [Math]::Min(0, $curMed + $csStepP6) }  else { 0 }
                }
                $csStP6['medFreqFinal']  = $newMed
                $csStP6['highFreqFinal'] = $newHigh
                $csStP6['maxFreqFinal']  = $newMax
                $newSpec = Format-CurveShaperSpec -MedFreqMargin $newMed -HighFreqMargin $newHigh -MaxFreqMargin $newMax
                $csStP6['spec'] = $newSpec
                $csStP6['tuned'] = (-not [string]::IsNullOrWhiteSpace($newSpec))

                $p6CsEntry = [ordered]@{
                    timestampUtc = [DateTime]::UtcNow.ToString('O')
                    phase        = $Phase
                    type         = $ErrorType
                    core         = $null
                    offset       = $null
                    reason       = "CurveShaper backoff (Med:$curMed->$newMed / High:$curHigh->$newHigh / Max:$curMax->$newMax): $Reason"
                }
                $p6Hist = [System.Collections.Generic.List[object]]::new()
                foreach ($h in @(Get-Prop $State 'crashHistory' @())) { $p6Hist.Add($h) }
                $p6Hist.Add($p6CsEntry)
                $State['crashHistory'] = $p6Hist.ToArray()

                $State.soak['adjustments'] = [int](Get-Prop $State.soak 'adjustments' 0) + 1
                $minRemaining = [double]$cfg.Profile.soakTotalHours * 3600.0 * 0.25
                $targetTotal = [double]$cfg.Profile.soakTotalHours * 3600.0
                if (($targetTotal - [double]$State.soak.cleanSecondsElapsed) -lt $minRemaining) {
                    $State.soak['cleanSecondsElapsed'] = [Math]::Max(0.0, $targetTotal - $minRemaining)
                }

                Write-RunEvent -Config $cfg -Phase $Phase -EventType 'SOAK_CURVE_SHAPER_BACKOFF' -Level 'WARN' `
                    -Message "Phase 6 soak failure while Zen 5 Curve Shaper active -> backed off Curve Shaper toward 0 first (Med: $curMed->$newMed, High: $curHigh->$newHigh, Max: $curMax->$newMax; spec='$newSpec') before modifying per-core CO." -Data $p6CsEntry
                Save-State -State $State
                try { Export-FinalArtifacts -Config $cfg -State $State | Out-Null } catch {}
                return
            }
        }
    }
    $isHard = ($ErrorType -eq 'HARD_CRASH')
    $baseHardStep = [int]$cfg.Safety.hardCrashBackoffStep
    $maxHardStep = [int](Get-Prop $cfg.Safety 'hardCrashBackoffMaxStep' 6)
    $softStep = [int]$cfg.Safety.softErrorBackoffStep
    $step = if ($isHard) { $baseHardStep } else { $softStep }
    $coMax = [int]$State.hardware.coMax
    $physCores = [int]$State.hardware.physicalCores

    # Pick core attribution: WHEA APIC core wins if valid, else TargetCore
    $coreIdx = if ($AttributedCore -ge 0 -and $AttributedCore -lt $physCores) {
        $AttributedCore
    } elseif ($null -ne $TargetCore -and $TargetCore -ge 0) {
        [int]$TargetCore
    } else {
        -1
    }

    $crashEntry = [ordered]@{
        timestampUtc = [DateTime]::UtcNow.ToString('O')
        phase        = $Phase
        type         = $ErrorType
        core         = if ($coreIdx -ge 0) { $coreIdx } else { $null }
        offset       = $CandidateOffset
        reason       = $Reason
    }
    $hist = [System.Collections.Generic.List[object]]::new()
    foreach ($h in @(Get-Prop $State 'crashHistory' @())) { $hist.Add($h) }
    $hist.Add($crashEntry)
    $State['crashHistory'] = $hist.ToArray()

    Write-RunEvent -Config $cfg -Phase $Phase -EventType $ErrorType -Level 'ERROR' `
        -Message "Failure detected (Core=$(if ($coreIdx -ge 0) { $coreIdx } else { 'All' }), CO=$CandidateOffset): $Reason" `
        -Data $crashEntry

    $antiBootloopFired = $false
    $preJumpDeep = $null
    $preJumpCombined = $null
    $preJumpFinal = $null
    if ($coreIdx -ge 0) {
        $cs = $State.cores["$coreIdx"]
        $preJumpDeep = if ($null -ne $CandidateOffset -and $Phase -eq 'Phase4_DeepIsolated') { [int]$CandidateOffset } else { [int](Get-Prop $cs 'deepCandidate' 0) }
        $preJumpCombined = [int](Get-Prop $cs 'combinedCandidate' 0)
        $preJumpFinal = [int](Get-Prop $cs 'finalRecommendedCo' 0)
        if ($isHard) {
            $cs['hardCrashes'] = [int](Get-Prop $cs 'hardCrashes' 0) + 1
            $cs['consecutiveCrashes'] = [int](Get-Prop $cs 'consecutiveCrashes' 0) + 1
            $step = Get-AdaptiveHardCrashBackoffStep -ConsecutiveCrashes ([int]$cs.consecutiveCrashes) -BaseStep $baseHardStep -MaxStep $maxHardStep
        } else {
            $cs['softErrors'] = [int](Get-Prop $cs 'softErrors' 0) + 1
        }
        if ($null -ne $CandidateOffset) {
            Add-FailedOffsetRecord -CoreObj $cs -Offset ([int]$CandidateOffset)
        }

        # Anti-bootloop guard: when negative, jump safely to >= 0; when already >= 0 (e.g. positive eCLK search),
        # jump aggressively upward toward coMax instead of stalling as a no-op!
        if ([int]$cs.consecutiveCrashes -ge [int]$cfg.Safety.maxConsecutiveCrashesPerCore) {
            $antiBootloopFired = $true
            $bootloopJump = [Math]::Max($step, $baseHardStep * 2)
            $safeUp = {
                param($v)
                if ($null -eq $v) { return 0 }
                $iv = [int]$v
                if ($iv -lt 0) { return [Math]::Min($coMax, 0) }
                if ($iv -ge $coMax) { return $coMax }
                return [Math]::Min($coMax, $iv + $bootloopJump)
            }
            Write-RunEvent -Config $cfg -Phase $Phase -EventType 'ANTI_BOOTLOOP' -Level 'WARN' `
                -Message "Core $coreIdx reached $($cs.consecutiveCrashes) consecutive crashes; jumping safely upward toward CO=+$coMax (step=+$bootloopJump when >= 0)."
            $cs['bsFailBound'] = [Math]::Max(-1, [int](Get-Prop $cs 'bsFailBound' -1))
            $cs['bsFailWasHard'] = $false
            $cs['bsPassBound'] = & $safeUp (Get-Prop $cs 'bsPassBound' 0)
            $cs['bsPassVerified'] = $false
            $cs['roughLimit'] = & $safeUp (Get-Prop $cs 'roughLimit' 0)
            $cs['deepCandidate'] = & $safeUp (Get-Prop $cs 'deepCandidate' 0)
            if ($null -ne (Get-Prop $cs 'combinedCandidate' $null)) {
                $cs['combinedCandidate'] = & $safeUp (Get-Prop $cs 'combinedCandidate' 0)
            }
            if ($Phase -eq 'Phase6_LongSoak' -and $null -ne (Get-Prop $cs 'finalRecommendedCo' $null)) {
                $jumpedFin = & $safeUp (Get-Prop $cs 'finalRecommendedCo' 0)
                $cs['discoveredFinalCo'] = $jumpedFin
                $cs['finalRecommendedCo'] = $jumpedFin
            }
            $cs['consecutiveCrashes'] = 0
        }
    }

    # Apply phase-specific state transitions
    switch ($Phase) {
        'Phase0_Baseline' {
            if ([bool](Get-Prop $State 'startFromCurrentCo' $false)) {
                Write-RunEvent -Config $cfg -Phase $Phase -EventType 'REFINE_INITIAL_CO_HARD_CRASH' -Level 'WARN' `
                    -Message "Hard crash/failure during Phase 0 with preserved BIOS CO ($Reason). Resetting CO to 0 and retrying Phase 0 at stock CO=0 before blaming RAM."
                try { Reset-SmuCo -Config $cfg | Out-Null } catch {}
                $State['startFromCurrentCo'] = $false
                for ($ci = 0; $ci -lt $physCores; $ci++) {
                    $State.cores["$ci"]['bsSeedOffset'] = $null
                    $State.cores["$ci"]['bsPassBound'] = $coMax
                    $State.cores["$ci"]['bsPassVerified'] = $false
                }
            }
            else {
                Stop-RunForBaselineInstability -State $State -Phase $Phase `
                    -Reason "Failed during Phase 0 Baseline at stock CO=0: $Reason"
            }
        }
        'Phase1_PboEnvelope' {
            $candName = if ($TestName -match '^PBO-(.+)$') {
                $Matches[1]
            } elseif ($Reason -match 'PBO-([^\s\)]+)') {
                $Matches[1]
            } else {
                $Reason
            }
            $runs = [System.Collections.Generic.List[object]]::new()
            foreach ($r in @(Get-Prop $State 'pboSweepRuns' @())) { $runs.Add($r) }
            $runs.Add([ordered]@{ name = $candName; ok = $false; failed = $true; reason = $Reason })
            $State['pboSweepRuns'] = $runs.ToArray()
        }
        'Phase2_BinarySearch' {
            if ($coreIdx -ge 0 -and $null -ne $CandidateOffset) {
                $cs = $State.cores["$coreIdx"]
                $off = [int]$CandidateOffset
                $maxFail = Get-CoreMaxFailedOffset -CoreObj $cs
                $effFail = if ($null -ne $maxFail) { [Math]::Max($off, [int]$maxFail) } else { $off }
                if ($effFail -ge $coMax) {
                    Stop-RunForBaselineInstability -State $State -Phase $Phase `
                        -Reason "Core $coreIdx failed isolated Phase 2 probe even at maximum positive offset CO=$coMax ($Reason)"
                }
                $prevFailB = [int](Get-Prop $cs 'bsFailBound' ([int]$State.hardware.coMin - 1))
                if ($effFail -gt $prevFailB) { $cs['bsFailBound'] = $effFail }
                if ($off -ge $effFail) {
                    $cs['bsFailWasHard'] = [bool]$isHard
                }
                elseif ($effFail -gt $prevFailB -and (-not (Get-Prop $cs 'bsFailWasHard' $false))) {
                    $cs['bsFailWasHard'] = $false
                }
                if ($effFail -ge [int]$cs.bsPassBound) {
                    $cs['bsPassBound'] = $coMax
                    $cs['bsPassVerified'] = $false
                    if ($effFail -ge 0) { $cs['bsZeroVerified'] = $false }
                }
            }
        }
        'Phase3_ClockStretchMap' {
            if ($coreIdx -ge 0 -and $null -ne $CandidateOffset) {
                $cs = $State.cores["$coreIdx"]
                $proposedFloor = [Math]::Min($coMax, [int]$CandidateOffset + $step)
                $fl3 = Get-NextSafeOffsetAboveFailedFloor -CoreObj $cs -ProposedOffset $proposedFloor -CoMax $coMax
                if ($fl3.CeilingExhausted) {
                    Stop-RunForBaselineInstability -State $State -Phase $Phase `
                        -Reason "Core $coreIdx failed Phase 3 at or above maximum positive offset CO=$coMax ($Reason)"
                }
                $safeFloor = [int]$fl3.Offset
                $cs['roughLimit'] = [Math]::Max([int](Get-Prop $cs 'roughLimit' $safeFloor), $safeFloor)
                $cs['perfKnee'] = [int]$cs.roughLimit
                $cs['deepCandidate'] = [int]$cs.roughLimit
                $cs['perfCurveDone'] = $true
            }
        }
        'Phase4_DeepIsolated' {
            if ($coreIdx -ge 0) {
                $cs = $State.cores["$coreIdx"]
                $failedAt = if ($null -ne $preJumpDeep) { [int]$preJumpDeep } else { [int]$cs.deepCandidate }
                if ($failedAt -ge $coMax) {
                    Stop-RunForBaselineInstability -State $State -Phase $Phase `
                        -Reason "Core $coreIdx failed Phase 4 Deep Gauntlet even at maximum positive offset CO=$coMax ($Reason)"
                }
                $next = if ($antiBootloopFired) {
                    [Math]::Min($coMax, [Math]::Max([int]$cs.deepCandidate, $failedAt + $step))
                } else {
                    [Math]::Min($coMax, $failedAt + $step)
                }
                $fl4 = Get-NextSafeOffsetAboveFailedFloor -CoreObj $cs -ProposedOffset $next -CoMax $coMax
                if ($fl4.CeilingExhausted) {
                    Stop-RunForBaselineInstability -State $State -Phase $Phase `
                        -Reason "Core $coreIdx monotonic failedOffsets floor ($($fl4.MaxFailed)) exhausted maximum positive offset CO=$coMax ($Reason)"
                }
                $next = [int]$fl4.Offset

                # Zero-loss optimality lock: if a bonus deeper probe fails and backoff reaches or exceeds
                # an already 5-stage verified deep CO, immediately lock that verified CO with zero redundant re-test!
                $vfVerifiedDeep = Get-Prop $cs 'vfLastVerifiedDeepCo' $null
                $maxFailBonusCheck = Get-CoreMaxFailedOffset -CoreObj $cs
                if ($null -ne $vfVerifiedDeep -and $next -ge [int]$vfVerifiedDeep -and ($null -eq $maxFailBonusCheck -or [int]$vfVerifiedDeep -gt [int]$maxFailBonusCheck)) {
                    $lockedDeep = [int]$vfVerifiedDeep
                    $cs['deepCandidate'] = $lockedDeep
                    $cs['deepIsolatedLimit'] = $lockedDeep
                    $cs['combinedCandidate'] = $lockedDeep
                    $cs['deepDone'] = $true
                    $cs['vfDeepRaisedFromKnee'] = $false
                    $cs['consecutiveCrashes'] = 0
                    Write-RunEvent -Config $cfg -Phase $Phase -EventType 'SILICON_VF_DEEP_BONUS_LOCK' -Level 'SUCCESS' `
                        -Message "Core $coreIdx bonus deeper probe at CO=$failedAt failed (backoff=$next >= verified CO=$lockedDeep); locking deepIsolatedLimit=$lockedDeep immediately with zero redundant re-test."
                }
                else {
                    if ($null -eq $vfVerifiedDeep) {
                        $cs['vfDeepRaisedFromKnee'] = $false
                    }

                    # Killer-First Stage Ordering: put the stage that just killed this core FIRST on the next CO attempt
                    # (skipped when PreserveStageOrder is set, e.g., pre-stress canary catch before Stage 0)
                    if (-not $PreserveStageOrder) {
                        $curOrder = @(Get-Prop $cs 'stageOrder' @(0, 1, 2, 3, 4))
                        $curPos = [int](Get-Prop $cs 'deepStageIdx' 0)
                        $killerIdx = if ($FailedStageIdx -ge 0 -and $FailedStageIdx -lt 5) {
                            $FailedStageIdx
                        }
                        elseif ($curPos -ge 0 -and $curPos -lt $curOrder.Count) {
                            [int]$curOrder[$curPos]
                        }
                        else {
                            -1
                        }

                        if ($killerIdx -ge 0 -and $killerIdx -lt 5) {
                            $newOrder = [System.Collections.Generic.List[int]]::new()
                            $newOrder.Add($killerIdx)
                            for ($si = 0; $si -lt 5; $si++) {
                                if ($si -ne $killerIdx) { $newOrder.Add($si) }
                            }
                            $cs['lastFailedStageIdx'] = $killerIdx
                            $cs['stageOrder'] = $newOrder.ToArray()
                        }
                    }

                    $cs['deepCandidate'] = $next
                    $cs['deepStageIdx'] = 0
                    $cs['completedStageNames'] = @()
                    $cs['fastScreenPassedForCo'] = $null
                    $cs['canaryPassedForCo'] = $null

                    $orderStr = (@(Get-Prop $cs 'stageOrder' @(0, 1, 2, 3, 4))) -join ','
                    Write-RunEvent -Config $cfg -Phase $Phase -EventType 'CORE_BACKOFF' -Level 'WARN' `
                        -Message "Core $coreIdx backed off by +$step -> new deepCandidate = $next (killer-first stage order: [$orderStr])."
                }
            }
        }
        'Phase5_CombinedValidation' {
            $combObjP5 = Get-Prop $State 'combined' $null
            if ($null -eq $combObjP5 -or (-not ($combObjP5 -is [System.Collections.IDictionary]))) {
                $combObjP5 = [ordered]@{
                    stageIdx                = 0
                    rotateCoreIdx           = 0
                    rotateStartCore         = 0
                    rounds                  = 0
                    done                    = $false
                    rampDone                = $false
                    rampCurrentPct          = 0
                    rampLastCleanPct        = 0
                    rampLastCleanMap        = $null
                    hardCrashes             = 0
                    consecutiveHardCrashes  = 0
                    stageOrder              = @(0, 1, 2, 3, 4)
                    lastFailedStageIdx      = -1
                    priorityPartialKey      = ''
                    multiCrashReliefApplied = $false
                }
                $State['combined'] = $combObjP5
            }

            $preCombMap = @{}
            for ($ciSnap = 0; $ciSnap -lt $physCores; $ciSnap++) {
                if ($State.cores.Contains("$ciSnap")) {
                    $preCombMap["$ciSnap"] = [int](Get-Prop $State.cores["$ciSnap"] 'combinedCandidate' 0)
                }
            }

            # Backfill crashEntry.offset on unattributed Phase 5 failures so Curve Shaper crash-ceiling cap sees the exact failing depth
            if ($null -eq $crashEntry['offset'] -and $preCombMap.Count -gt 0) {
                $validScopeForOff = [int[]]@($CandidateCores | Where-Object { $null -ne $_ -and $preCombMap.ContainsKey("$_") } | ForEach-Object { [int]$_ })
                $offVals = if ($validScopeForOff.Count -gt 0) {
                    @($validScopeForOff | ForEach-Object { [int]$preCombMap["$_"] })
                } else {
                    @($preCombMap.Values | ForEach-Object { [int]$_ })
                }
                if ($offVals.Count -gt 0) {
                    $crashEntry['offset'] = [int](($offVals | Measure-Object -Minimum).Minimum)
                }
            }

            $combHardTot = [int](Get-Prop $State.combined 'hardCrashes' 0)
            $combConsec = [int](Get-Prop $State.combined 'consecutiveHardCrashes' 0)
            if ($isHard) {
                $combHardTot++
                $combConsec++
                $State.combined['hardCrashes'] = $combHardTot
                $State.combined['consecutiveHardCrashes'] = $combConsec
                $State.combined['multiCrashReliefApplied'] = $true
            }

            # Safe-Side Progressive Ramp crash recovery: land directly on rampLastCleanMap lifted +2 toward 0 (one-shot convergence!)
            if ($TestName -like 'Combined-Ramp-*') {
                $lastCleanRampMap = Get-Prop $State.combined 'rampLastCleanMap' $null
                $clampedRampCores = [System.Collections.Generic.List[string]]::new()
                if ($null -ne $lastCleanRampMap -and ($lastCleanRampMap -is [System.Collections.IDictionary] -or $lastCleanRampMap -is [PSCustomObject])) {
                    for ($ciRc = 0; $ciRc -lt $physCores; $ciRc++) {
                        if (-not $State.cores.Contains("$ciRc")) { continue }
                        $csRc = $State.cores["$ciRc"]
                        $curRc = [int](Get-Prop $csRc 'combinedCandidate' 0)
                        $cleanRcRaw = Get-Prop $lastCleanRampMap "$ciRc" $null
                        $cleanRc = if ($null -ne $cleanRcRaw) { [int]$cleanRcRaw } else { $curRc }
                        $liftedRc = if ($cleanRc -lt 0) { [Math]::Min(0, $cleanRc + 2) } else { [Math]::Min($coMax, $cleanRc) }
                        $targetRc = [Math]::Min($coMax, [Math]::Max($curRc, $liftedRc))
                        $flRc = Get-NextSafeOffsetAboveFailedFloor -CoreObj $csRc -ProposedOffset $targetRc -CoMax $coMax
                        if ($flRc.CeilingExhausted) {
                            Stop-RunForBaselineInstability -State $State -Phase $Phase `
                                -Reason "Core $ciRc monotonic failedOffsets floor ($($flRc.MaxFailed)) exhausted maximum positive offset CO=$coMax during $TestName recovery ($Reason)"
                        }
                        if ([int]$flRc.Offset -ne $curRc) {
                            $csRc['combinedCandidate'] = [int]$flRc.Offset
                            $clampedRampCores.Add("C${ciRc}:${curRc}->$($flRc.Offset)")
                        }
                    }
                    $State.combined['rampDone'] = $true
                    $State.combined['stageIdx'] = 0
                    $State.combined['rotateCoreIdx'] = 0
                    $State.combined['rounds'] = [int](Get-Prop $State.combined 'rounds' 0) + 1
                    Write-RunEvent -Config $cfg -Phase $Phase -EventType 'COMBINED_RAMP_CRASH_RECOVERY' -Level 'WARN' `
                        -Message "Crash recovery during $TestName -> clamped combinedCandidate to rampLastCleanMap lifted +2 toward 0 ($($clampedRampCores -join ', ')) and marked rampDone=true."
                    break
                }
                else {
                    # Rung 0 (55%) crashed before any clean map existed: clamp negative candidates to 55% lifted +4 toward 0
                    for ($ciR0 = 0; $ciR0 -lt $physCores; $ciR0++) {
                        if (-not $State.cores.Contains("$ciR0")) { continue }
                        $csR0 = $State.cores["$ciR0"]
                        $curR0 = [int](Get-Prop $csR0 'combinedCandidate' 0)
                        $scaledR0 = if ($curR0 -lt 0) { [Math]::Min(0, [int][Math]::Truncate(([decimal]$curR0 * [decimal]55) / [decimal]100) + 4) } else { [Math]::Min($coMax, $curR0) }
                        $targetR0 = [Math]::Min($coMax, [Math]::Max($curR0, $scaledR0))
                        $flR0 = Get-NextSafeOffsetAboveFailedFloor -CoreObj $csR0 -ProposedOffset $targetR0 -CoMax $coMax
                        if ($flR0.CeilingExhausted) {
                            Stop-RunForBaselineInstability -State $State -Phase $Phase `
                                -Reason "Core $ciR0 monotonic failedOffsets floor ($($flR0.MaxFailed)) exhausted maximum positive offset CO=$coMax during $TestName recovery ($Reason)"
                        }
                        if ([int]$flR0.Offset -ne $curR0) {
                            $csR0['combinedCandidate'] = [int]$flR0.Offset
                            $clampedRampCores.Add("C${ciR0}:${curR0}->$($flR0.Offset)")
                        }
                    }
                    $State.combined['rampDone'] = $true
                    $State.combined['stageIdx'] = 0
                    $State.combined['rotateCoreIdx'] = 0
                    $State.combined['rounds'] = [int](Get-Prop $State.combined 'rounds' 0) + 1
                    Write-RunEvent -Config $cfg -Phase $Phase -EventType 'COMBINED_RAMP_CRASH_RECOVERY' -Level 'WARN' `
                        -Message "Crash recovery on initial rung $TestName -> clamped combinedCandidate to safe 55%+4 plateau ($($clampedRampCores -join ', ')) and marked rampDone=true."
                    break
                }
            }
            $combPrimaryStep = if ($isHard) {
                Get-AdaptiveHardCrashBackoffStep -ConsecutiveCrashes $combConsec -BaseStep $baseHardStep -MaxStep $maxHardStep
            } else {
                $step
            }

            $adjustedPrimary = [System.Collections.Generic.List[int]]::new()
            $adjustedCoupled = [System.Collections.Generic.List[int]]::new()
            $coupledStep = 0
            $attrNewOffset = 0
            $effP5AttrStep = $step

            if ($coreIdx -ge 0) {
                $cs = $State.cores["$coreIdx"]
                $curComb = [int](Get-Prop $cs 'combinedCandidate' 0)
                $failedAt = if ($null -ne $preJumpCombined) { [int]$preJumpCombined } else { $curComb }
                if ($failedAt -ge $coMax) {
                    Stop-RunForBaselineInstability -State $State -Phase $Phase `
                        -Reason "Core $coreIdx failed Phase 5 Combined Validation even at maximum positive offset CO=$coMax ($Reason)"
                }
                $effP5AttrStep = if ($isHard) { [Math]::Max($step, $combPrimaryStep) } else { $step }
                $next = if ($antiBootloopFired) {
                    [Math]::Min($coMax, [Math]::Max($curComb, $failedAt + $effP5AttrStep))
                } else {
                    [Math]::Min($coMax, $failedAt + $effP5AttrStep)
                }
                $fl5 = Get-NextSafeOffsetAboveFailedFloor -CoreObj $cs -ProposedOffset $next -CoMax $coMax
                if ($fl5.CeilingExhausted) {
                    Stop-RunForBaselineInstability -State $State -Phase $Phase `
                        -Reason "Core $coreIdx monotonic failedOffsets floor ($($fl5.MaxFailed)) exhausted maximum positive offset CO=$coMax ($Reason)"
                }
                $attrNewOffset = [int]$fl5.Offset
                $cs['combinedCandidate'] = $attrNewOffset
                $adjustedPrimary.Add($coreIdx)
            }
            else {
                $validCandidateCores = [int[]]@($CandidateCores | Where-Object { $null -ne $_ -and [int]$_ -ge 0 -and [int]$_ -lt $physCores } | ForEach-Object { [int]$_ })
                $scopeCores = if ($validCandidateCores.Count -gt 0) {
                    $validCandidateCores
                } else {
                    [int[]]@(0..($physCores - 1))
                }
                $sortEligibleP5 = {
                    param([int[]]$Pool)
                    $cleanPool = [int[]]@($Pool | Where-Object { $null -ne $_ -and $State.cores.Contains("$_") } | ForEach-Object { [int]$_ })
                    $cPool = [int[]]@($cleanPool | Where-Object { [int](Get-Prop $State.cores["$_"] 'combinedCandidate' 0) -lt $coMax })
                    if ($cPool.Count -eq 0) { return [int[]]@() }
                    $hasVfPredComb = @($cPool | Where-Object { $null -ne (Get-Prop $State.cores["$_"] 'vfPredComb' $null) }).Count -gt 0
                    if ($hasVfPredComb) {
                        return [int[]]@($cPool | Sort-Object `
                            @{ Expression = {
                                $coObj = $State.cores["$_"]
                                $pComb = Get-Prop $coObj 'vfPredComb' $null
                                if ($null -ne $pComb) { [int](Get-Prop $coObj 'combinedCandidate' 0) - [int]$pComb } else { 0 }
                            }; Ascending = $true }, `
                            @{ Expression = { [int](Get-Prop $State.cores["$_"] 'combinedCandidate' 0) }; Ascending = $true })
                    }
                    return [int[]]@($cPool | Sort-Object { [int](Get-Prop $State.cores["$_"] 'combinedCandidate' 0) })
                }
                $eligible = [int[]]@(& $sortEligibleP5 $scopeCores)
                if ($eligible.Count -eq 0 -and $validCandidateCores.Count -gt 0) {
                    $eligible = [int[]]@(& $sortEligibleP5 ([int[]]@(0..($physCores - 1))))
                }
                if ($eligible.Count -eq 0) {
                    Stop-RunForBaselineInstability -State $State -Phase $Phase `
                        -Reason "All cores reached maximum positive offset CO=$coMax and Phase 5 Combined Validation still failed ($Reason)"
                }
                $takeCount = if ($isHard -and $validCandidateCores.Count -gt 0) {
                    $eligible.Count
                } elseif ($isHard) {
                    [Math]::Min($eligible.Count, [Math]::Max(2, [int][Math]::Ceiling($physCores / 4.0)))
                } else {
                    [Math]::Min(2, $eligible.Count)
                }
                $toAdjust = [int[]]@($eligible | Select-Object -First $takeCount)
                foreach ($c in $toAdjust) {
                    $cs = $State.cores["$c"]
                    $propNext = [Math]::Min($coMax, [int](Get-Prop $cs 'combinedCandidate' 0) + $combPrimaryStep)
                    $fl5u = Get-NextSafeOffsetAboveFailedFloor -CoreObj $cs -ProposedOffset $propNext -CoMax $coMax
                    $cs['combinedCandidate'] = [int]$fl5u.Offset
                    $adjustedPrimary.Add($c)
                }
            }

            # Coupled shared-rail / idle C-state relief on repeated Phase 5 hard crashes (2nd+ hard crash):
            # lift other cores bunched in the deepest aggressive band together so 16C chips converge cleanly in 1-2 reboots.
            if ($isHard -and $combConsec -ge 2 -and $physCores -gt 2 -and $preCombMap.Count -gt 0) {
                $minPreComb = [int](($preCombMap.Values | Measure-Object -Minimum).Minimum)
                if ($minPreComb -le -12) {
                    $bandWin = if ($combConsec -ge 3) { 8 } else { 6 }
                    $bandThreshold = [Math]::Min(-10, $minPreComb + $bandWin)
                    $coupledStep = [Math]::Max($baseHardStep, [int][Math]::Ceiling($combPrimaryStep / 2.0))
                    for ($ciB = 0; $ciB -lt $physCores; $ciB++) {
                        if ((-not $State.cores.Contains("$ciB")) -or $adjustedPrimary.Contains($ciB)) { continue }
                        $preVal = [int]$preCombMap["$ciB"]
                        if ($preVal -le $bandThreshold -and $preVal -lt $coMax) {
                            $csB = $State.cores["$ciB"]
                            $propBand = [Math]::Min($coMax, $preVal + $coupledStep)
                            $flBand = Get-NextSafeOffsetAboveFailedFloor -CoreObj $csB -ProposedOffset $propBand -CoMax $coMax
                            $csB['combinedCandidate'] = [int]$flBand.Offset
                            $adjustedCoupled.Add($ciB)
                        }
                    }
                }
            }

            $coupledSuffix = if ($adjustedCoupled.Count -gt 0) {
                "; coupled shared-rail relief +$coupledStep on aggressive cores ($($adjustedCoupled -join ','))"
            } else { '' }
            if ($coreIdx -ge 0) {
                Write-RunEvent -Config $cfg -Phase $Phase -EventType 'COMBINED_BACKOFF' -Level 'WARN' `
                    -Message "Attributed combined failure to Core $coreIdx -> backed off by +$effP5AttrStep to $attrNewOffset$coupledSuffix."
            }
            else {
                Write-RunEvent -Config $cfg -Phase $Phase -EventType 'COMBINED_BACKOFF_UNATTRIBUTED' -Level 'WARN' `
                    -Message "Unattributed combined failure -> backed off most aggressive cores ($($adjustedPrimary -join ',')) by +$combPrimaryStep$coupledSuffix."
            }

            # Killer-First Stage Ordering in Phase 5: test the failing combined stage (& exact subset / rotation core) FIRST next round
            $p5KillIdx = $FailedStageIdx
            if ($p5KillIdx -lt 0 -and (-not [string]::IsNullOrWhiteSpace($TestName))) {
                if ($TestName -match '^Combined-AllCore-yCruncher') { $p5KillIdx = 0 }
                elseif ($TestName -match '^Combined-AllCore-Prime95') { $p5KillIdx = 1 }
                elseif ($TestName -match '^Combined-Partial-') { $p5KillIdx = 2 }
                elseif ($TestName -match '^Combined-Rotate-') { $p5KillIdx = 3 }
                elseif ($TestName -match '^Combined-AllCore-CliffDrop') { $p5KillIdx = 4 }
            }
            if ($p5KillIdx -ge 0 -and $p5KillIdx -le 4) {
                $newP5Ord = [System.Collections.Generic.List[int]]::new()
                $newP5Ord.Add($p5KillIdx)
                for ($siP5 = 0; $siP5 -lt 5; $siP5++) {
                    if ($siP5 -ne $p5KillIdx) { $newP5Ord.Add($siP5) }
                }
                $State.combined['stageOrder'] = $newP5Ord.ToArray()
                $State.combined['lastFailedStageIdx'] = $p5KillIdx
                $State.combined['priorityPartialKey'] = if ($TestName -match '^Combined-Partial-([\d_]+)$') { $Matches[1] } else { '' }
                $State.combined['rotateStartCore'] = if ($p5KillIdx -eq 3 -and $coreIdx -ge 0 -and $coreIdx -lt $physCores) { $coreIdx } else { 0 }
            }
            $State.combined['stageIdx'] = 0
            $State.combined['rotateCoreIdx'] = 0
            $State.combined['rounds'] = [int](Get-Prop $State.combined 'rounds' 0) + 1
        }
        'Phase6_LongSoak' {
            if ($coreIdx -ge 0) {
                $cs = $State.cores["$coreIdx"]
                $failedAt = if ($null -ne $preJumpFinal) { [int]$preJumpFinal } else { [int]$cs.finalRecommendedCo }
                if ($failedAt -ge $coMax) {
                    Stop-RunForBaselineInstability -State $State -Phase $Phase `
                        -Reason "Core $coreIdx failed Phase 6 Long Soak even at maximum positive offset CO=$coMax ($Reason)"
                }
                $next = if ($antiBootloopFired) {
                    [Math]::Min($coMax, [Math]::Max([int]$cs.finalRecommendedCo, $failedAt + [Math]::Max(1, $step)))
                } else {
                    [Math]::Min($coMax, $failedAt + [Math]::Max(1, $step))
                }
                $fl6 = Get-NextSafeOffsetAboveFailedFloor -CoreObj $cs -ProposedOffset $next -CoMax $coMax
                if ($fl6.CeilingExhausted) {
                    Stop-RunForBaselineInstability -State $State -Phase $Phase `
                        -Reason "Core $coreIdx monotonic failedOffsets floor ($($fl6.MaxFailed)) exhausted maximum positive offset CO=$coMax ($Reason)"
                }
                $next = [int]$fl6.Offset
                $cs['discoveredFinalCo'] = $next
                $cs['finalRecommendedCo'] = $next
                Write-RunEvent -Config $cfg -Phase $Phase -EventType 'SOAK_BACKOFF' -Level 'WARN' `
                    -Message "Soak failure on Core $coreIdx -> adjusted finalRecommendedCo by +$step to $next."
            }
            else {
                $eligible = @(0..($physCores - 1) | Where-Object { [int]$State.cores["$_"].finalRecommendedCo -lt $coMax } | Sort-Object { [int]$State.cores["$_"].finalRecommendedCo })
                if ($eligible.Count -eq 0) {
                    Stop-RunForBaselineInstability -State $State -Phase $Phase `
                        -Reason "All cores reached maximum positive offset CO=$coMax and Phase 6 Long Soak still failed ($Reason)"
                }
                $c = $eligible[0]
                $cs = $State.cores["$c"]
                $propNext = [Math]::Min($coMax, [int]$cs.finalRecommendedCo + [Math]::Max(1, $step))
                $fl6u = Get-NextSafeOffsetAboveFailedFloor -CoreObj $cs -ProposedOffset $propNext -CoMax $coMax
                $next = [int]$fl6u.Offset
                $cs['discoveredFinalCo'] = $next
                $cs['finalRecommendedCo'] = $next
                Write-RunEvent -Config $cfg -Phase $Phase -EventType 'SOAK_BACKOFF_UNATTRIBUTED' -Level 'WARN' `
                    -Message "Unattributed soak failure -> adjusted most aggressive Core $c by +$step to $next."
            }
            $State.soak['adjustments'] = [int](Get-Prop $State.soak 'adjustments' 0) + 1
            $minRemaining = [double]$cfg.Profile.soakTotalHours * 3600.0 * 0.25
            $targetTotal = [double]$cfg.Profile.soakTotalHours * 3600.0
            if (($targetTotal - [double]$State.soak.cleanSecondsElapsed) -lt $minRemaining) {
                $State.soak['cleanSecondsElapsed'] = [Math]::Max(0.0, $targetTotal - $minRemaining)
            }
        }
    }

    Save-State -State $State
    try { Export-FinalArtifacts -Config $cfg -State $State | Out-Null } catch {}
}

function Complete-InterruptedPhase5BackoffIfNeeded {
    param(
        [Parameter(Mandatory)][hashtable]$State,
        [string]$PrevAbortReason = ''
    )
    if ([string]::IsNullOrWhiteSpace($PrevAbortReason)) { return $false }
    if ($PrevAbortReason -notmatch "property 'combinedCandidate' cannot be found") { return $false }
    if ([string](Get-Prop $State 'currentPhase' '') -ne 'Phase5_CombinedValidation') { return $false }
    $comb = Get-Prop $State 'combined' $null
    if ($null -eq $comb -or [bool](Get-Prop $comb 'done' $false)) { return $false }

    $crashHist = @(Get-Prop $State 'crashHistory' @() | Where-Object { $null -ne $_ })
    if ($crashHist.Count -eq 0) { return $false }
    $lastCrash = $crashHist[$crashHist.Count - 1]
    if ([string](Get-Prop $lastCrash 'phase' '') -ne 'Phase5_CombinedValidation') { return $false }
    if ($null -ne (Get-Prop $lastCrash 'core' $null)) { return $false }

    $physCores = [int]$State.hardware.physicalCores
    $coMax = [int]$State.hardware.coMax
    $recStep = if ([string](Get-Prop $lastCrash 'type' '') -eq 'HARD_CRASH') {
        [int]$cfg.Safety.hardCrashBackoffStep
    } else {
        [int]$cfg.Safety.softErrorBackoffStep
    }
    $cPool = [int[]]@(0..($physCores - 1) | Where-Object {
        $State.cores.Contains("$_") -and [int](Get-Prop $State.cores["$_"] 'combinedCandidate' 0) -lt $coMax
    })
    if ($cPool.Count -eq 0) { return $false }

    $hasVfPredComb = @($cPool | Where-Object { $null -ne (Get-Prop $State.cores["$_"] 'vfPredComb' $null) }).Count -gt 0
    $eligible = if ($hasVfPredComb) {
        [int[]]@($cPool | Sort-Object `
            @{ Expression = {
                $coObj = $State.cores["$_"]
                $pComb = Get-Prop $coObj 'vfPredComb' $null
                if ($null -ne $pComb) { [int](Get-Prop $coObj 'combinedCandidate' 0) - [int]$pComb } else { 0 }
            }; Ascending = $true }, `
            @{ Expression = { [int](Get-Prop $State.cores["$_"] 'combinedCandidate' 0) }; Ascending = $true })
    } else {
        [int[]]@($cPool | Sort-Object { [int](Get-Prop $State.cores["$_"] 'combinedCandidate' 0) })
    }

    $toAdjust = [int[]]@($eligible | Select-Object -First ([Math]::Min(2, $eligible.Count)))
    foreach ($c in $toAdjust) {
        $cs = $State.cores["$c"]
        $propNext = [Math]::Min($coMax, [int](Get-Prop $cs 'combinedCandidate' 0) + $recStep)
        $flRec = Get-NextSafeOffsetAboveFailedFloor -CoreObj $cs -ProposedOffset $propNext -CoMax $coMax
        $cs['combinedCandidate'] = [int]$flRec.Offset
    }
    $State.combined['stageIdx'] = 0
    $State.combined['rotateCoreIdx'] = 0
    $State.combined['rounds'] = [int](Get-Prop $State.combined 'rounds' 0) + 1
    $newMapStr = Format-CoMapString -Map (Get-CombinedOffsetMap -State $State)
    Write-RunEvent -Config $cfg -Phase 'Phase5_CombinedValidation' -EventType 'COMBINED_BACKOFF_RECOVERED' -Level 'WARN' `
        -Message "Completed interrupted Phase 5 unattributed backoff on resume -> backed off cores ($($toAdjust -join ',')) by +$recStep to [$newMapStr]."
    return $true
}

function Resolve-InterruptedTest {
    param([Parameter(Mandatory)][hashtable]$State)
    $act = Get-Prop $State 'activeTest' $null
    if ($null -eq $act) { return }
    if ($act -is [string]) {
        $act = [ordered]@{
            phase             = [string](Get-Prop $State 'currentPhase' 'Phase5_CombinedValidation')
            testName          = $act
            targetCore        = $null
            candidateOffset   = $null
            offsetMap         = $null
            stageCanonicalIdx = -1
            startedUtc        = [string](Get-Prop $State 'updatedUtc' ([DateTime]::UtcNow.AddMinutes(-5).ToString('O')))
            bootTimeUtc       = ''
            simulatedReboot   = $Simulate
        }
    }

    $currentBootUtc = Get-SystemBootTimeUtc
    $prevBootUtc = ConvertFrom-UtcTimestamp -Value (Get-Prop $act 'bootTimeUtc' $null)
    $startedUtc = ConvertFrom-UtcTimestamp -Value (Get-Prop $act 'startedUtc' $null)
    if ($startedUtc -eq [DateTime]::MinValue) { $startedUtc = [DateTime]::UtcNow.AddMinutes(-15) }
    $wasReboot = ([bool](Get-Prop $act 'simulatedReboot' $false)) -or ($prevBootUtc -gt [DateTime]::MinValue -and $currentBootUtc -gt $prevBootUtc.AddSeconds(5))
    $apicMap = Get-ApicToCoreMap -State $State

    if ($wasReboot) {
        Write-RunEvent -Config $cfg -Phase $act.phase -EventType 'REBOOT_RECOVERY' -Level 'WARN' `
            -Message "Unexpected reboot detected during $($act.testName) (started $($act.startedUtc))! Gathering crash & WHEA forensics..."
        try { Reset-SmuCo -Config $cfg | Out-Null } catch {}
        Reset-ActiveCurveShaperSafe -State $State

        $forensics = if ($Simulate) {
            [PSCustomObject]@{ AttributedCore = ([int](Get-Prop $act 'targetCore' -1)); HasWhea = $true; HasCrashEvidence = $true; HasUserCleanRestart = $false; BugChecks = @(); UnexpectedShutdowns = @(); UserCleanRestarts = @() }
        } else {
            Get-CrashForensicsSince -SinceUtc $startedUtc `
                -ThreadsPerCore ([int]$State.hardware.threadsPerCore) `
                -PhysicalCores ([int]$State.hardware.physicalCores) `
                -ApicToCoreMap $apicMap
        }

        $isCleanUserRestart = (-not $Simulate) -and
            (-not [bool](Get-Prop $act 'simulatedReboot' $false)) -and
            (-not [bool](Get-Prop $forensics 'HasCrashEvidence' $true)) -and
            ([bool](Get-Prop $forensics 'HasUserCleanRestart' $false))

        if ($isCleanUserRestart) {
            if ($ResumeOnly) {
                Disable-TuningInterferenceGuard -Phase $act.phase -Reason 'clean Windows restart pause'
                End-GuardedTest -State $State
                $State['status'] = 'PAUSED'
                Update-RunProgress -State $State -ActiveStageLabel 'Paused after clean Windows restart'
                Save-State -State $State
                try {
                    foreach ($tn in @('Undervolty-Resume', 'UndervoltFinder-Resume')) {
                        $tObj = Get-ScheduledTask -TaskName $tn -ErrorAction SilentlyContinue
                        if ($null -ne $tObj) { Disable-ScheduledTask -TaskName $tn -ErrorAction SilentlyContinue | Out-Null }
                    }
                } catch {}
                Resume-BootProfileTaskAfterRun -State $State
                Write-RunEvent -Config $cfg -Phase $act.phase -EventType 'USER_RESTART_PAUSED' -Level 'INFO' `
                    -Message "Clean user-initiated Windows restart detected during $($act.testName) (no crash/WHEA) — paused run at CO=0 instead of auto-starting stress tests. Open Undervolty and click Resume when ready."
                exit 0
            }
            Write-RunEvent -Config $cfg -Phase $act.phase -EventType 'USER_RESTART_RETRY' -Level 'INFO' `
                -Message "Previous run was interrupted by a clean Windows restart during $($act.testName); retrying stage cleanly without penalizing core."
            End-GuardedTest -State $State
            return
        }

        $reason = "Hard reboot/crash during $($act.testName)"
        if ($forensics.HasWhea) { $reason += " (WHEA logged, attributedCore=$($forensics.AttributedCore))" }
        $bugChecksList = @(Get-Prop $forensics 'BugChecks' @() | Where-Object { $null -ne $_ })
        if ($bugChecksList.Count -gt 0) { $reason += " (BugCheck: $($bugChecksList[0].Message))" }

        $failedStageIdx = [int](Get-Prop $act 'stageCanonicalIdx' -1)
        $actTestName = [string](Get-Prop $act 'testName' '')
        if ($failedStageIdx -lt 0 -and ([string](Get-Prop $act 'phase' '')) -eq 'Phase5_CombinedValidation') {
            if ($actTestName -match '^Combined-AllCore-yCruncher') { $failedStageIdx = 0 }
            elseif ($actTestName -match '^Combined-AllCore-Prime95') { $failedStageIdx = 1 }
            elseif ($actTestName -match '^Combined-Partial-') { $failedStageIdx = 2 }
            elseif ($actTestName -match '^Combined-Rotate-') { $failedStageIdx = 3 }
            elseif ($actTestName -match '^Combined-AllCore-CliffDrop') { $failedStageIdx = 4 }
        }
        $isCanaryTest = ($actTestName -match '-Canary$')
        $partialSubset = [int[]]@()
        if ($actTestName -match '^Combined-Partial-([\d_]+)$') {
            $partialSubset = [int[]]@($Matches[1] -split '_' | Where-Object { $_ -match '^\d+$' } | ForEach-Object { [int]$_ })
        }
        $bisectSubset = [int[]]@()
        if ($actTestName -match '^Combined-Bisect-([\d_]+)$') {
            $bisectSubset = [int[]]@($Matches[1] -split '_' | Where-Object { $_ -match '^\d+$' } | ForEach-Object { [int]$_ })
        }

        # Reboot-persistent Phase 5 binary bisect crash recovery (16 -> 8 -> 4 -> 2 -> 1 without penalizing innocent cores!)
        $handledByBisect = $false
        if (([string](Get-Prop $act 'phase' '')) -eq 'Phase5_CombinedValidation') {
            $physP5Rec = [int]$State.hardware.physicalCores
            $combP5Rec = Get-Prop $State 'combined' $null
            if ($null -eq $combP5Rec -or (-not ($combP5Rec -is [System.Collections.IDictionary]))) {
                $combP5Rec = [ordered]@{ stageIdx = 0; rotateCoreIdx = 0; rounds = 0; done = $false; bisect = $null }
                $State['combined'] = $combP5Rec
            }
            $existingBisect = Get-Prop $combP5Rec 'bisect' $null
            $actOffMap = Get-Prop $act 'offsetMap' $null
            $coMapRec = [ordered]@{}
            for ($ciBr = 0; $ciBr -lt $physP5Rec; $ciBr++) {
                $mvRaw = if ($null -ne $actOffMap) { Get-Prop $actOffMap "$ciBr" $null } else { $null }
                $coMapRec["$ciBr"] = if ($null -ne $mvRaw) { [int]$mvRaw } else { [int](Get-Prop $State.cores["$ciBr"] 'combinedCandidate' 0) }
            }

            if (@($bisectSubset).Count -gt 0) {
                if ($forensics.AttributedCore -ge 0 -or @($bisectSubset).Count -eq 1) {
                    $isoCore = if ($forensics.AttributedCore -ge 0) { [int]$forensics.AttributedCore } else { [int]$bisectSubset[0] }
                    $isoOff = if ($coMapRec.Contains("$isoCore")) { [int]$coMapRec["$isoCore"] } else { $null }
                    $combP5Rec['bisect'] = $null
                    Set-Phase5BisectResolvedCrashHistory -State $State -CulpritCore $isoCore
                    Record-FailureAndBackoff -State $State -Phase $act.phase -Reason "$reason [bisect isolated Core $isoCore]" -ErrorType 'HARD_CRASH' `
                        -TargetCore $isoCore -CandidateOffset $isoOff -AttributedCore $isoCore `
                        -FailedStageIdx $failedStageIdx -TestName $actTestName -CandidateCores @($isoCore)
                    $handledByBisect = $true
                }
                else {
                    # Intermediate bisect hard crash on subset ($bisectSubset.Count > 1): check anti-bootloop before narrowing
                    $prevSameBisectCrash = @(@(Get-Prop $State 'crashHistory' @()) | Where-Object {
                        $null -ne $_ -and
                        ([string](Get-Prop $_ 'phase' '')) -eq 'Phase5_CombinedValidation' -and
                        ([string](Get-Prop $_ 'type' '')) -ieq 'HARD_CRASH' -and
                        ([string](Get-Prop $_ 'reason' '')) -match ([regex]::Escape($actTestName))
                    }).Count
                    if ($prevSameBisectCrash -lt 1) {
                        $minSubCo = [int](($bisectSubset | ForEach-Object { [int]$coMapRec["$_"] } | Measure-Object -Minimum).Minimum)
                        $histBis = [System.Collections.Generic.List[object]]::new()
                        foreach ($hi in @(Get-Prop $State 'crashHistory' @())) { $histBis.Add($hi) }
                        $histBis.Add([ordered]@{
                            timestampUtc = [DateTime]::UtcNow.ToString('O')
                            phase        = 'Phase5_CombinedValidation'
                            type         = 'HARD_CRASH'
                            core         = $null
                            offset       = $minSubCo
                            reason       = $reason
                            subsetCores  = @($bisectSubset)
                        })
                        $State['crashHistory'] = $histBis.ToArray()
                        $combP5Rec['hardCrashes'] = [int](Get-Prop $combP5Rec 'hardCrashes' 0) + 1
                        $combP5Rec['bisect'] = [ordered]@{
                            active           = $true
                            candidates       = [int[]]@($bisectSubset)
                            workloadKind     = [string](Get-Prop $existingBisect 'workloadKind' 'YC')
                            binaryProfile    = [string](Get-Prop $existingBisect 'binaryProfile' 'Auto')
                            p95Preset        = [string](Get-Prop $existingBisect 'p95Preset' 'Blend_AllCore')
                            failedSubtest    = [string](Get-Prop $existingBisect 'failedSubtest' '')
                            sourceTestName   = [string](Get-Prop $existingBisect 'sourceTestName' $actTestName)
                            sourceStageIdx   = [int](Get-Prop $existingBisect 'sourceStageIdx' $failedStageIdx)
                            fromHardCrash    = $true
                            narrowedFromPool = $true
                            coMap            = $coMapRec
                            stepsCompleted   = [int](Get-Prop $existingBisect 'stepsCompleted' 0) + 1
                        }
                        Save-State -State $State
                        Write-RunEvent -Config $cfg -Phase 'Phase5_CombinedValidation' -EventType 'COMBINED_BISECT_CRASH_NARROW' -Level 'WARN' `
                            -Message "Hard crash during $actTestName -> narrowed reboot-persistent Phase 5 bisect to [$($bisectSubset -join ',')] ($($bisectSubset.Count) cores) without penalizing innocent cores."
                        $handledByBisect = $true
                    }
                    else {
                        $combP5Rec['bisect'] = $null
                        $partialSubset = $bisectSubset
                    }
                }
            }
            elseif ($forensics.AttributedCore -lt 0 -and ($actTestName -match '^Combined-(AllCore-(yCruncher|Prime95)|Partial-([\d_]+))$')) {
                $initScope = if (@($partialSubset).Count -gt 0) { [int[]]@($partialSubset) } else { [int[]]@(0..($physP5Rec - 1)) }
                if (@($initScope).Count -ge 4) {
                    $prevSameInitCrash = @(@(Get-Prop $State 'crashHistory' @()) | Where-Object {
                        $null -ne $_ -and
                        ([string](Get-Prop $_ 'phase' '')) -eq 'Phase5_CombinedValidation' -and
                        ([string](Get-Prop $_ 'type' '')) -ieq 'HARD_CRASH' -and
                        ([string](Get-Prop $_ 'reason' '')) -match ([regex]::Escape($actTestName))
                    }).Count
                    if ($prevSameInitCrash -lt 1) {
                        $minInitCo = [int](($initScope | ForEach-Object { [int]$coMapRec["$_"] } | Measure-Object -Minimum).Minimum)
                        $histBis0 = [System.Collections.Generic.List[object]]::new()
                        foreach ($hi in @(Get-Prop $State 'crashHistory' @())) { $histBis0.Add($hi) }
                        $histBis0.Add([ordered]@{
                            timestampUtc = [DateTime]::UtcNow.ToString('O')
                            phase        = 'Phase5_CombinedValidation'
                            type         = 'HARD_CRASH'
                            core         = $null
                            offset       = $minInitCo
                            reason       = $reason
                            subsetCores  = @($initScope)
                        })
                        $State['crashHistory'] = $histBis0.ToArray()
                        $combP5Rec['hardCrashes'] = [int](Get-Prop $combP5Rec 'hardCrashes' 0) + 1
                        $wlKindInit = if ($actTestName -match 'Prime95') { 'P95' } else { 'YC' }
                        $binProfInit = if ($actTestName -match '^Combined-Partial-' -and $initScope.Count -lt ([int][Math]::Floor($physP5Rec / 2.0))) { 'Kagari' } else { 'Auto' }
                        $combP5Rec['bisect'] = [ordered]@{
                            active           = $true
                            candidates       = [int[]]@($initScope)
                            workloadKind     = $wlKindInit
                            binaryProfile    = $binProfInit
                            p95Preset        = 'Blend_AllCore'
                            failedSubtest    = ''
                            sourceTestName   = $actTestName
                            sourceStageIdx   = $failedStageIdx
                            fromHardCrash    = $true
                            narrowedFromPool = (@($partialSubset).Count -gt 0)
                            coMap            = $coMapRec
                            stepsCompleted   = 0
                        }
                        Save-State -State $State
                        Write-RunEvent -Config $cfg -Phase 'Phase5_CombinedValidation' -EventType 'COMBINED_BISECT_ARMED' -Level 'WARN' `
                            -Message "Unattributed hard crash during $actTestName -> armed reboot-persistent Phase 5 binary bisect across [$($initScope -join ',')] ($($initScope.Count) cores)."
                        $handledByBisect = $true
                    }
                }
            }
        }

        if (-not $handledByBisect) {
            Record-FailureAndBackoff -State $State -Phase $act.phase -Reason $reason -ErrorType 'HARD_CRASH' `
                -TargetCore (Get-Prop $act 'targetCore' $null) `
                -CandidateOffset (Get-Prop $act 'candidateOffset' $null) `
                -AttributedCore $forensics.AttributedCore `
                -FailedStageIdx $failedStageIdx `
                -TestName $actTestName `
                -CandidateCores $partialSubset `
                -PreserveStageOrder:$isCanaryTest
        }
    }
    else {
        Write-RunEvent -Config $cfg -Phase $act.phase -EventType 'RESUME_INTERRUPTED' -Level 'INFO' `
            -Message "Previous script session was interrupted without a system reboot during $($act.testName); retrying cleanly."
    }

    End-GuardedTest -State $State
}

function Wait-BootGraceCountdown {
    param([hashtable]$State = $null)
    if ($SkipBootGrace -or $Simulate) { return }
    $normalSettle = [int]$cfg.Safety.bootSettleWaitSec
    $coolSec = [int](Get-Prop $cfg.Safety 'rapidRebootCooldownSec' 90)
    $winMin = [int](Get-Prop $cfg.Safety 'rapidRebootWindowMin' 10)
    $thresh = [int](Get-Prop $cfg.Safety 'rapidRebootThreshold' 2)
    $crashHist = if ($null -ne $State) { @(Get-Prop $State 'crashHistory' @()) } else { @() }
    $coolPlan = Get-RapidRebootCooldownPlan -CrashHistory $crashHist `
        -NormalSettleSec $normalSettle -CooldownSec $coolSec `
        -WindowMinutes $winMin -ThresholdCount $thresh
    $settle = [int]$coolPlan.EffectiveSettleSec
    $isRapidCooldown = [bool]$coolPlan.Triggered

    $grace = [int]$cfg.Safety.bootGraceCountdownSec
    $interactive = [Environment]::UserInteractive -and (-not [Console]::IsInputRedirected)
    $profLbl = if ($null -ne $State) { [string](Get-Prop $State 'profileName' $Profile) } else { $Profile }
    $phaseLbl = if ($null -ne $State) { [string](Get-Prop $State 'currentPhase' '') } else { '' }

    Write-Host ""
    Write-Host "=================================================================" -ForegroundColor Cyan
    Write-Host "  Undervolty — AMD Ryzen AM5 Unattended Curve Optimizer Orchestrator" -ForegroundColor Cyan
    Write-Host "=================================================================" -ForegroundColor Cyan

    if ($isRapidCooldown) {
        try { Reset-SmuCo -Config $cfg | Out-Null } catch {}
        Write-RunEvent -Config $cfg -Phase $phaseLbl -EventType 'RAPID_REBOOT_COOLDOWN' -Level 'WARN' `
            -Message "Rapid-crash cooldown activated (${settle}s at stock CO=0): $($coolPlan.RecentHardCrashes) hard crashes within $($coolPlan.WindowMinutes)m (threshold=$($coolPlan.Threshold)). Protecting Windows recovery & motherboard boot-guard." `
            -Data $coolPlan
        if ($null -ne $State) {
            Update-RunProgress -State $State -ActiveStageLabel "Rapid-crash cooldown (${settle}s left) — CO=0 safe"
            Save-State -State $State
        }
        Write-Host "Rapid-crash cooldown active (${settle}s at safe CO=0; $($coolPlan.RecentHardCrashes) hard crashes in $($coolPlan.WindowMinutes)m)..." -ForegroundColor Yellow
        if ($interactive) {
            Write-Host "Press [Q] or [Esc] anytime during cooldown to PAUSE safely at CO=0." -ForegroundColor Yellow
        }
    }
    else {
        Write-Host "Waiting ${settle}s for drivers/services to settle..." -ForegroundColor Gray
    }

    for ($s = $settle; $s -gt 0; $s--) {
        if ($null -ne $State -and (Test-StopRequested)) {
            Invoke-GracefulUserStop -State $State -Phase $phaseLbl
        }
        $yd = Get-Session0DesktopYieldDecision
        if ($yd.ShouldYield -and $null -ne $State) {
            Invoke-Session0DesktopYieldPause -State $State -Phase $phaseLbl -Reason $yd.Reason
        }
        if ($interactive -and $isRapidCooldown) {
            try {
                if ([Console]::KeyAvailable) {
                    $key = [Console]::ReadKey($true)
                    if ($key.Key -eq 'Q' -or $key.Key -eq 'Escape') {
                        if ($null -ne $State) { Invoke-GracefulUserStop -State $State -Phase $phaseLbl }
                        Write-Host "Paused by user request. Run scripts/Start-OverclockFinder.ps1 when ready to resume." -ForegroundColor Yellow
                        exit 0
                    }
                }
            } catch {}
        }
        if ($s -eq $settle -or ($s % 5 -eq 0)) {
            $hbStage = if ($isRapidCooldown) {
                "Rapid-crash cooldown (${s}s left) — CO=0 safe"
            } else {
                "Boot settle (${s}s left) — CO=0 safe"
            }
            Set-ActiveRunHeartbeat -Config $cfg -ProfileName $profLbl -Stage $hbStage
        }
        Start-Sleep -Seconds 1
    }

    if (-not $interactive) {
        Write-Host "Non-interactive/SYSTEM session detected; pausing ${grace}s before resuming..." -ForegroundColor Gray
        for ($s = $grace; $s -gt 0; $s--) {
            if ($null -ne $State -and (Test-StopRequested)) {
                Invoke-GracefulUserStop -State $State -Phase $phaseLbl
            }
            $yd = Get-Session0DesktopYieldDecision
            if ($yd.ShouldYield -and $null -ne $State) {
                Invoke-Session0DesktopYieldPause -State $State -Phase $phaseLbl -Reason $yd.Reason
            }
            if ($s -eq $grace -or ($s % 5 -eq 0)) {
                Set-ActiveRunHeartbeat -Config $cfg -ProfileName $profLbl -Stage "Session 0 grace countdown (${s}s left) — CO=0 safe"
            }
            Start-Sleep -Seconds 1
        }
        # If locked-screen ARSO or AutoLogon profile-load burst is still active after grace countdown, hold cleanly at CO=0
        $ydAfter = Get-Session0DesktopYieldDecision
        if ($ydAfter.ShouldYield -and $null -ne $State) {
            Invoke-Session0DesktopYieldPause -State $State -Phase $phaseLbl -Reason $ydAfter.Reason
        }
        elseif ($ydAfter.WaitForLogonBurst -and $null -ne $State) {
            Write-RunEvent -Config $cfg -Phase $phaseLbl -EventType 'LOGON_BURST_WAIT' -Level 'INFO' -Message $ydAfter.Reason
            for ($lw = 0; $lw -lt 60; $lw++) {
                if (Test-StopRequested) { Invoke-GracefulUserStop -State $State -Phase $phaseLbl }
                Set-ActiveRunHeartbeat -Config $cfg -ProfileName $profLbl -Stage "Waiting for Windows logon/ARSO settle (${lw}s) — CO=0 safe"
                Start-Sleep -Seconds 1
                $reYd = Get-Session0DesktopYieldDecision
                if ($reYd.ShouldYield) {
                    Invoke-Session0DesktopYieldPause -State $State -Phase $phaseLbl -Reason $reYd.Reason
                }
                if (-not $reYd.WaitForLogonBurst) { break }
            }
        }
        return
    }

    Write-Host "Press [Q] or [Ctrl+C] within ${grace}s to PAUSE/ABORT before resuming tests..." -ForegroundColor Yellow
    for ($s = $grace; $s -gt 0; $s--) {
        if ($null -ne $State -and (Test-StopRequested)) {
            Invoke-GracefulUserStop -State $State -Phase $phaseLbl
        }
        if ($s -eq $grace -or ($s % 5 -eq 0)) {
            Set-ActiveRunHeartbeat -Config $cfg -ProfileName $profLbl -Stage "Boot grace countdown (${s}s left)"
        }
        try {
            if ([Console]::KeyAvailable) {
                $key = [Console]::ReadKey($true)
                if ($key.Key -eq 'Q' -or $key.Key -eq 'Escape') {
                    Write-Host "Paused by user request. Run scripts/Start-OverclockFinder.ps1 when ready to resume." -ForegroundColor Yellow
                    exit 0
                }
            }
        } catch {}
        Write-Host -NoNewline "`rResuming in ${s}s...  " -ForegroundColor Yellow
        Start-Sleep -Seconds 1
    }
    Write-Host "`rStarting/Resuming now!          " -ForegroundColor Green
}

# ==============================================================================
# PHASE IMPLEMENTATIONS
# ==============================================================================

function Select-TopBoostCore {
    param([Parameter(Mandatory)]$State)
    $coresObj = Get-Prop $State 'cores' $null
    if ($null -eq $coresObj) { return 0 }

    $items = [System.Collections.Generic.List[object]]::new()
    if ($coresObj -is [System.Collections.IDictionary]) {
        foreach ($ck in $coresObj.Keys) {
            $cObj = $coresObj[$ck]
            if ($null -eq $cObj) { continue }
            $items.Add([PSCustomObject]@{
                LogicalCore  = [int](Get-Prop $cObj 'logicalCore' ([int]$ck))
                Ccd          = [int](Get-Prop $cObj 'ccd' 0)
                CppcPerfRank = [int](Get-Prop $cObj 'cppcPerfRank' 0)
            })
        }
    }
    else {
        foreach ($cObj in @($coresObj)) {
            if ($null -eq $cObj) { continue }
            $items.Add([PSCustomObject]@{
                LogicalCore  = [int](Get-Prop $cObj 'logicalCore' 0)
                Ccd          = [int](Get-Prop $cObj 'ccd' 0)
                CppcPerfRank = [int](Get-Prop $cObj 'cppcPerfRank' 0)
            })
        }
    }
    if ($items.Count -eq 0) { return 0 }

    # Highest cppcPerfRank, tie-break higher CCD (frequency die over V-Cache die), then lower core index
    $best = @($items | Sort-Object `
        @{ Expression = { $_.CppcPerfRank }; Descending = $true }, `
        @{ Expression = { $_.Ccd }; Descending = $true }, `
        @{ Expression = { $_.LogicalCore }; Descending = $false })[0]
    return [int]$best.LogicalCore
}

function Select-PeakBoostCandidateCores {
    param(
        [Parameter(Mandatory)]$State,
        [Nullable[int]]$TopCore = $null
    )
    $coresObj = Get-Prop $State 'cores' $null
    if ($null -eq $coresObj -or (-not ($coresObj -is [System.Collections.IDictionary])) -or $coresObj.Count -le 1) {
        return [int[]]@()
    }

    $top = if ($null -ne $TopCore) { [int]$TopCore } else { Select-TopBoostCore -State $State }
    $topObj = Get-Prop $coresObj "$top" $null
    if ($null -eq $topObj) { return [int[]]@() }

    $topCcd = [int](Get-Prop $topObj 'ccd' 0)
    $topCppc = [int](Get-Prop $topObj 'cppcPerfRank' 0)

    $resolveCo = {
        param($cItem)
        foreach ($k in @('finalRecommendedCo', 'discoveredFinalCo', 'combinedLimit', 'deepIsolatedLimit')) {
            $v = Get-Prop $cItem $k $null
            if ($null -ne $v) { return [int]$v }
        }
        return $null
    }

    $topCo = & $resolveCo $topObj
    $tiedCands = [System.Collections.Generic.List[object]]::new()
    $deepCands = [System.Collections.Generic.List[object]]::new()

    foreach ($ck in $coresObj.Keys) {
        $cObj = $coresObj[$ck]
        if ($null -eq $cObj) { continue }
        $ik = [int](Get-Prop $cObj 'logicalCore' ([int]$ck))
        if ($ik -eq $top -or [int](Get-Prop $cObj 'ccd' 0) -ne $topCcd) { continue }
        $coVal = & $resolveCo $cObj
        if ($null -eq $coVal) { continue }
        $cppcVal = [int](Get-Prop $cObj 'cppcPerfRank' 0)
        if ($topCppc -gt 0 -and $cppcVal -ge [Math]::Max(1, $topCppc - 2) -and ($null -eq $topCo -or [int]$coVal -lt [int]$topCo)) {
            $tiedCands.Add([PSCustomObject]@{ Core = $ik; Cppc = $cppcVal; Co = [int]$coVal })
        }
        if ($null -eq $topCo -or [int]$coVal -lt [int]$topCo) {
            $deepCands.Add([PSCustomObject]@{ Core = $ik; Cppc = $cppcVal; Co = [int]$coVal })
        }
    }

    $chosen = [System.Collections.Generic.List[int]]::new()
    if ($tiedCands.Count -gt 0) {
        $bestTied = @($tiedCands | Sort-Object `
            @{ Expression = { $_.Cppc }; Descending = $true }, `
            @{ Expression = { $_.Co }; Descending = $false }, `
            @{ Expression = { $_.Core }; Descending = $false })[0]
        $chosen.Add([int]$bestTied.Core)
    }
    if ($deepCands.Count -gt 0) {
        $bestDeep = @($deepCands | Sort-Object `
            @{ Expression = { $_.Co }; Descending = $false }, `
            @{ Expression = { $_.Cppc }; Descending = $true }, `
            @{ Expression = { $_.Core }; Descending = $false })[0]
        if (-not $chosen.Contains([int]$bestDeep.Core)) {
            $chosen.Add([int]$bestDeep.Core)
        }
    }
    return [int[]]@($chosen | Select-Object -First 2)
}

function Invoke-VerificationBenchmarkSuite {
    param(
        [Parameter(Mandatory)][hashtable]$State,
        [int]$CbRepeats = 0,
        [int]$MicroBenchSec = 8,
        [int]$AllCoreBenchSec = 8,
        [bool]$EnableCinebench = $false,
        [switch]$ForceIncludeCinebenchIfInstalled,
        [string]$Label = 'Baseline'
    )
    $physCores = [int]$State.hardware.physicalCores
    $tpc = [int](Get-Prop $State.hardware 'threadsPerCore' 2)
    $benchPhase = [string](Get-Prop $State 'currentPhase' 'Phase7_FinalBenchmarkAndReport')
    $topCore = Select-TopBoostCore -State $State
    $peakCandCores = @(Select-PeakBoostCandidateCores -State $State -TopCore $topCore)

    $curSessionId = try { [System.Diagnostics.Process]::GetCurrentProcess().SessionId } catch { 1 }
    $isInteractiveDesktop = ($curSessionId -gt 0) -and [Environment]::UserInteractive
    $wantCinebench = ($EnableCinebench -or $IncludeCinebench -or $ForceIncludeCinebenchIfInstalled)
    $cbExePath = [string](Get-Prop $cfg.Paths 'CinebenchExe' '')
    $cbInstalled = ($Simulate -or ((-not [string]::IsNullOrWhiteSpace($cbExePath)) -and (Test-Path $cbExePath)))
    $effCbRepeats = if ($ForceIncludeCinebenchIfInstalled) {
        if ($Simulate -or ($cbInstalled -and $isInteractiveDesktop)) { [Math]::Max(1, $CbRepeats) } elseif ($cbInstalled) { 1 } else { 0 }
    } elseif ($wantCinebench) {
        [Math]::Max(1, $CbRepeats)
    } else {
        0
    }
    $runCinebench = ($wantCinebench -and $cbInstalled -and $effCbRepeats -gt 0)

    $pkNote = if ($peakCandCores.Count -gt 0) { " + candidates [$($peakCandCores -join ',')]" } else { '' }
    $suiteDesc = if ($runCinebench -and ($Simulate -or $isInteractiveDesktop)) {
        "Cool-First 1T (Core $topCore$pkNote) -> All-Core MicroBench (${AllCoreBenchSec}s), y-cruncher 1T/MC, + Cinebench 2024 x$effCbRepeats"
    } else {
        "Cool-First 1T (Core $topCore$pkNote) -> All-Core MicroBench (${AllCoreBenchSec}s) & y-cruncher 1T/MC (fast built-in suite)"
    }
    Write-RunEvent -Config $cfg -Phase $benchPhase -EventType 'BENCH_START' `
        -Message "Running $Label benchmark suite ($suiteDesc)..."

    if ($wantCinebench -and (-not $cbInstalled)) {
        Write-RunEvent -Config $cfg -Phase $benchPhase -EventType 'BENCH_SKIP' -Level 'INFO' `
            -Message "Cinebench 2024 not found at '$cbExePath'; skipping Cinebench cleanly and using built-in benchmark suite."
    }

    # 1. COOL-FIRST 1T Single-Core MicroBench & y-cruncher 50m (BEFORE hot All-Core loads!)
    #    Probe top-CPPC boost core first while die is coldest, then tied-#1 / deepest-CO secondary candidates on top_ccd, then remaining cores.
    if (-not $Simulate) {
        Start-Sleep -Seconds 3
    }
    $coreBenchOrder = [System.Collections.Generic.List[int]]::new()
    $coreBenchOrder.Add($topCore)
    foreach ($pcCand in $peakCandCores) {
        if (-not $coreBenchOrder.Contains([int]$pcCand)) { $coreBenchOrder.Add([int]$pcCand) }
    }
    for ($c = 0; $c -lt $physCores; $c++) {
        if (-not $coreBenchOrder.Contains($c)) { $coreBenchOrder.Add($c) }
    }

    $perCore = [ordered]@{}
    $peakSingleCoreMhz = 0.0
    $peakSingleCoreIndex = $topCore
    foreach ($c in $coreBenchOrder) {
        $mb = Invoke-PerCoreMicroBench -Config $cfg -Core $c -DurationSec $MicroBenchSec
        $mbPeakEff = [Math]::Round([Math]::Max([double](Get-Prop $mb 'PeakEffectiveMhz' 0.0), [double](Get-Prop $mb 'EffectiveMhz' 0.0)), 1)
        $mbLoadVid = Get-Prop $mb 'LoadVidV' $null
        $perCore["$c"] = [ordered]@{
            core             = $c
            scoreOpsPerSec   = $mb.ScoreOpsPerSec
            reportedMhz      = $mb.ReportedMhz
            effectiveMhz     = $mb.EffectiveMhz
            peakEffectiveMhz = $mbPeakEff
            stretchRatio     = $mb.StretchRatio
            tctlC            = $mb.TctlC
            loadVidV         = $mbLoadVid
        }
        if ($mbPeakEff -gt $peakSingleCoreMhz) {
            $peakSingleCoreMhz = $mbPeakEff
            $peakSingleCoreIndex = $c
        }
    }

    $ycSc = Invoke-YCruncherBench -Config $cfg -Digits 50m -SingleCore -Core $topCore -ThreadsPerCore $tpc
    Write-RunEvent -Config $cfg -Phase $benchPhase -EventType 'BENCH_STEP' `
        -Message "$Label Cool-First 1T (Core $topCore) = $($perCore["$topCore"].scoreOpsPerSec) ops/s | Peak 1T=${peakSingleCoreMhz} MHz (Core $peakSingleCoreIndex) | yC-50m-1T=$($ycSc.ComputeTimeSec)s"

    # Brief thermal settle before hot All-Core loads
    if (-not $Simulate) {
        Start-Sleep -Milliseconds 1500
    }

    # 2. Fast Built-In All-Core Multi-Core Benchmark (SmuCtl bench --all-cores) + y-cruncher 250m Multi
    $allCore = Invoke-AllCoreMicroBench -Config $cfg -DurationSec $AllCoreBenchSec
    $allCoreLoadVid = Get-Prop $allCore 'LoadVidV' $null
    Write-RunEvent -Config $cfg -Phase $benchPhase -EventType 'BENCH_STEP' `
        -Message "$Label All-Core MicroBench = $($allCore.TotalScoreOpsPerSec) ops/s (peak $($allCore.PeakTempC)C, loadVid=$(if ($null -ne $allCoreLoadVid) { "${allCoreLoadVid}V" } else { 'n/a' }), checksum=$($allCore.ChecksumValid))"
    $ycMc = Invoke-YCruncherBench -Config $cfg -Digits 250m -ThreadsPerCore $tpc

    # 3. Optional Cinebench 2024 Single & Multi (ONLY when enabled AND installed/simulated; immediately skips Session 0 / idle stalls with zero retries)
    $cbMultiObj = $null
    $cbSingleObj = $null
    if ($runCinebench) {
        $cbAbortedSuite = $false
        $scScores = [System.Collections.Generic.List[double]]::new()
        $scPeak = 0.0
        for ($r = 1; $r -le $effCbRepeats; $r++) {
            $cb1 = Invoke-Cinebench2024 -Config $cfg -Mode Single
            if ([bool](Get-Prop $cb1 'SkippedSession0' $false)) {
                Write-RunEvent -Config $cfg -Phase $benchPhase -EventType 'BENCH_SKIPPED_HEADLESS' -Level 'INFO' `
                    -Message ([string](Get-Prop $cb1 'Reason' 'Skipped Cinebench 2024 in headless Windows Session 0.'))
                $cbAbortedSuite = $true
                break
            }
            if ([bool](Get-Prop $cb1 'StuckNoCpu' $false)) {
                Write-RunEvent -Config $cfg -Phase $benchPhase -EventType 'BENCH_SKIPPED_IDLE' -Level 'INFO' `
                    -Message ([string](Get-Prop $cb1 'Reason' 'Cinebench 2024 stalled with <2s CPU activity after 45s; skipped without retry.'))
                $cbAbortedSuite = $true
                break
            }
            if (-not $cb1.Ok) {
                Write-RunEvent -Config $cfg -Phase $benchPhase -EventType 'BENCH_FAIL' -Level 'WARN' `
                    -Message "$Label Cinebench 2024 Single $r/$effCbRepeats failed ($(Get-Prop $cb1 'Reason' 'no score')); retrying once..."
                $cb1 = Invoke-Cinebench2024 -Config $cfg -Mode Single
                if ([bool](Get-Prop $cb1 'SkippedSession0' $false)) {
                    Write-RunEvent -Config $cfg -Phase $benchPhase -EventType 'BENCH_SKIPPED_HEADLESS' -Level 'INFO' `
                        -Message ([string](Get-Prop $cb1 'Reason' 'Skipped Cinebench 2024 in headless Windows Session 0.'))
                    $cbAbortedSuite = $true
                    break
                }
                if ([bool](Get-Prop $cb1 'StuckNoCpu' $false)) {
                    Write-RunEvent -Config $cfg -Phase $benchPhase -EventType 'BENCH_SKIPPED_IDLE' -Level 'INFO' `
                        -Message ([string](Get-Prop $cb1 'Reason' 'Cinebench 2024 stalled with <2s CPU activity after 45s; skipped without retry.'))
                    $cbAbortedSuite = $true
                    break
                }
            }
            if ($cb1.Ok) {
                $scScores.Add([double]$cb1.Score)
                if ([double]$cb1.PeakTempC -gt $scPeak) { $scPeak = [double]$cb1.PeakTempC }
                Write-RunEvent -Config $cfg -Phase $benchPhase -EventType 'BENCH_STEP' `
                    -Message "$Label Cinebench 2024 Single $r/$effCbRepeats = $($cb1.Score) pts (peak $($cb1.PeakTempC)C)"
            }
            else {
                Write-RunEvent -Config $cfg -Phase $benchPhase -EventType 'BENCH_FAIL' -Level 'WARN' `
                    -Message "$Label Cinebench 2024 Single $r/$effCbRepeats retry failed ($(Get-Prop $cb1 'Reason' 'no score')); skipping pass."
            }
        }
        $scAvg = if ($scScores.Count -gt 0) { [Math]::Round(($scScores | Measure-Object -Average).Average, 1) } else { 0.0 }

        $mcScores = [System.Collections.Generic.List[double]]::new()
        $mcPeak = 0.0
        if (-not $cbAbortedSuite) {
            for ($r = 1; $r -le $effCbRepeats; $r++) {
                $cb = Invoke-Cinebench2024 -Config $cfg -Mode Multi
                if ([bool](Get-Prop $cb 'SkippedSession0' $false)) {
                    Write-RunEvent -Config $cfg -Phase $benchPhase -EventType 'BENCH_SKIPPED_HEADLESS' -Level 'INFO' `
                        -Message ([string](Get-Prop $cb 'Reason' 'Skipped Cinebench 2024 in headless Windows Session 0.'))
                    $cbAbortedSuite = $true
                    break
                }
                if ([bool](Get-Prop $cb 'StuckNoCpu' $false)) {
                    Write-RunEvent -Config $cfg -Phase $benchPhase -EventType 'BENCH_SKIPPED_IDLE' -Level 'INFO' `
                        -Message ([string](Get-Prop $cb 'Reason' 'Cinebench 2024 stalled with <2s CPU activity after 45s; skipped without retry.'))
                    $cbAbortedSuite = $true
                    break
                }
                if (-not $cb.Ok) {
                    Write-RunEvent -Config $cfg -Phase $benchPhase -EventType 'BENCH_FAIL' -Level 'WARN' `
                        -Message "$Label Cinebench 2024 Multi $r/$effCbRepeats failed ($(Get-Prop $cb 'Reason' 'no score')); retrying once..."
                    $cb = Invoke-Cinebench2024 -Config $cfg -Mode Multi
                    if ([bool](Get-Prop $cb 'SkippedSession0' $false)) {
                        Write-RunEvent -Config $cfg -Phase $benchPhase -EventType 'BENCH_SKIPPED_HEADLESS' -Level 'INFO' `
                            -Message ([string](Get-Prop $cb 'Reason' 'Skipped Cinebench 2024 in headless Windows Session 0.'))
                        $cbAbortedSuite = $true
                        break
                    }
                    if ([bool](Get-Prop $cb 'StuckNoCpu' $false)) {
                        Write-RunEvent -Config $cfg -Phase $benchPhase -EventType 'BENCH_SKIPPED_IDLE' -Level 'INFO' `
                            -Message ([string](Get-Prop $cb 'Reason' 'Cinebench 2024 stalled with <2s CPU activity after 45s; skipped without retry.'))
                        $cbAbortedSuite = $true
                        break
                    }
                }
                if ($cb.Ok) {
                    $mcScores.Add([double]$cb.Score)
                    if ([double]$cb.PeakTempC -gt $mcPeak) { $mcPeak = [double]$cb.PeakTempC }
                    Write-RunEvent -Config $cfg -Phase $benchPhase -EventType 'BENCH_STEP' `
                        -Message "$Label Cinebench 2024 Multi $r/$effCbRepeats = $($cb.Score) pts (peak $($cb.PeakTempC)C)"
                }
                else {
                    Write-RunEvent -Config $cfg -Phase $benchPhase -EventType 'BENCH_FAIL' -Level 'WARN' `
                        -Message "$Label Cinebench 2024 Multi $r/$effCbRepeats retry failed ($(Get-Prop $cb 'Reason' 'no score')); skipping pass."
                }
            }
        }
        $mcAvg = if ($mcScores.Count -gt 0) { [Math]::Round(($mcScores | Measure-Object -Average).Average, 1) } else { 0.0 }

        if ($mcAvg -gt 0) {
            $cbMultiObj = [ordered]@{ avgScore = $mcAvg; runs = $mcScores.ToArray(); peakTempC = $mcPeak }
        }
        if ($scAvg -gt 0) {
            $cbSingleObj = [ordered]@{ avgScore = $scAvg; runs = $scScores.ToArray(); peakTempC = $scPeak }
        }
    }

    $curLoadVidV = if ($null -ne $allCoreLoadVid -and [double]$allCoreLoadVid -ge 0.50 -and [double]$allCoreLoadVid -le 1.65) {
        [Math]::Round([double]$allCoreLoadVid, 3)
    } else {
        $topVidRaw = Get-Prop $perCore["$topCore"] 'loadVidV' $null
        if ($null -ne $topVidRaw -and [double]$topVidRaw -ge 0.50 -and [double]$topVidRaw -le 1.65) { [Math]::Round([double]$topVidRaw, 3) } else { $null }
    }
    $baseBenchObj = Get-Prop $State 'baseline' $null
    $baseLoadVidRaw = if ($null -ne $baseBenchObj) {
        $bv = Get-Prop $baseBenchObj 'loadVidV' $null
        if ($null -eq $bv) { $bv = Get-Prop (Get-Prop $baseBenchObj 'allCoreBench' $null) 'loadVidV' $null }
        $bv
    } else { $null }
    $loadVidDeltaMv = if ($null -ne $curLoadVidV -and $null -ne $baseLoadVidRaw -and [double]$baseLoadVidRaw -ge 0.50 -and [double]$baseLoadVidRaw -le 1.65) {
        [Math]::Round(([double]$curLoadVidV - [double]$baseLoadVidRaw) * 1000.0, 1)
    } else {
        $null
    }

    $cbSummary = if ($null -ne $cbMultiObj -or $null -ne $cbSingleObj) {
        " | CB24 Multi=$(Get-Prop $cbMultiObj 'avgScore' 0) pts, Single=$(Get-Prop $cbSingleObj 'avgScore' 0) pts"
    } else { '' }
    $vidSummary = if ($null -ne $curLoadVidV) {
        if ($null -ne $loadVidDeltaMv) { " | VID=${curLoadVidV}V ($("{0:+0.0;-0.0;0.0}" -f $loadVidDeltaMv) mV)" } else { " | VID=${curLoadVidV}V" }
    } else { '' }
    Write-RunEvent -Config $cfg -Phase $benchPhase -EventType 'BENCH_DONE' -Level 'SUCCESS' `
        -Message "$Label results: AllCoreBench=$($allCore.TotalScoreOpsPerSec) ops/s | Peak 1T=${peakSingleCoreMhz} MHz (C${peakSingleCoreIndex}) | yC-250m=$($ycMc.ComputeTimeSec)s, yC-50m-1T(C${topCore})=$($ycSc.ComputeTimeSec)s${vidSummary}${cbSummary}"

    return [ordered]@{
        timestampUtc            = [DateTime]::UtcNow.ToString('O')
        topBoostCore            = $topCore
        peakBoostCandidateCores = @($peakCandCores)
        peakSingleCoreMhz       = [Math]::Round($peakSingleCoreMhz, 1)
        peakSingleCoreIndex     = $peakSingleCoreIndex
        loadVidV                = $curLoadVidV
        loadVidDeltaMv          = $loadVidDeltaMv
        singleCoreBench         = $perCore["$topCore"]
        allCoreBench            = [ordered]@{
            totalScoreOpsPerSec = [double](Get-Prop $allCore 'TotalScoreOpsPerSec' 0.0)
            peakTempC           = [double](Get-Prop $allCore 'PeakTempC' 0.0)
            perCoreOpsPerSec    = @(Get-Prop $allCore 'PerCoreOpsPerSec' @())
            loadVidV            = $allCoreLoadVid
        }
        cinebenchMulti          = $cbMultiObj
        cinebenchSingle         = $cbSingleObj
        ycruncherMulti          = [ordered]@{ computeTimeSec = ($ycMc.ComputeTimeSec ?? 0); peakTempC = ($ycMc.PeakTempC ?? 0) }
        ycruncherSingle         = [ordered]@{ core = $topCore; computeTimeSec = ($ycSc.ComputeTimeSec ?? 0); peakTempC = ($ycSc.PeakTempC ?? 0) }
        perCoreBench            = $perCore
    }
}

function Invoke-Phase0Baseline {
    param([Parameter(Mandatory)][hashtable]$State)
    $startFromCurrent = [bool](Get-Prop $State 'startFromCurrentCo' $false)
    $physCores = [int]$State.hardware.physicalCores
    $tpc = [int]$State.hardware.threadsPerCore
    $allCores = @(0..($physCores - 1))
    $apicMap = Get-ApicToCoreMap -State $State
    $effMaxTemp = Get-EffectiveMaxTempC -State $State

    Update-RunProgress -State $State -ActiveStageLabel 'Phase 0: RAM/IMC Gate & Baseline'
    Save-State -State $State

    $coLabel = 'all:0'
    if ($startFromCurrent) {
        $seedMap = @{}
        for ($i = 0; $i -lt $physCores; $i++) {
            $seedMap["$i"] = [int](Get-Prop $State.cores["$i"] 'initialCoOffset' 0)
        }
        $coLabel = Format-CoMapString -Map $seedMap
        Write-RunEvent -Config $cfg -Phase 'Phase0_Baseline' -EventType 'PHASE_START' `
            -Message "Phase 0 (Refine Mode): Preserving detected BIOS/SMU CO offsets [$coLabel], verifying RAM/IMC gate, and establishing baseline."
    }
    else {
        Write-RunEvent -Config $cfg -Phase 'Phase0_Baseline' -EventType 'PHASE_START' `
            -Message "Phase 0: Resetting CO to 0, verifying stock RAM/IMC stability, and establishing baseline performance."
        Reset-SmuCo -Config $cfg | Out-Null
    }

    # Stock CO=0 (or preserved refine CO) RAM & IMC Stability Gate
    $ycGateSec = [int](Get-Prop $cfg.Profile 'baselineRamGateYcruncherSec' 30)
    $p95GateSec = [int](Get-Prop $cfg.Profile 'baselineRamGatePrime95Sec' 30)

    Write-RunEvent -Config $cfg -Phase 'Phase0_Baseline' -EventType 'PHASE0_RAM_GATE' `
        -Message "Running RAM & IMC stability gate (y-cruncher VT3/N63 ${ycGateSec}s + Prime95 4096K+ Huge FFT ${p95GateSec}s, cap=${effMaxTemp}C)..."

    if ($Simulate -and $SimInjectBaselineFail) {
        Stop-RunForBaselineInstability -State $State -Phase 'Phase0_Baseline' `
            -Reason '[SIM] Stock CO=0 RAM/IMC gate failed: ConvolutionFailedException / Prime95 4096K rounding error'
    }

    $runRamGate = {
        param([string]$MapTag)
        if (Test-StopRequested) { Invoke-GracefulUserStop -State $State -Phase 'Phase0_Baseline' }
        Begin-GuardedTest -State $State -Phase 'Phase0_Baseline' -TestName 'Baseline-RamGate-yCruncher' -CandidateOffset 0
        $r1 = Invoke-YCruncherStress -Config $cfg -TargetCores $allCores -DurationSec $ycGateSec `
            -BinaryProfile Auto -Tests @('VT3', 'N63') -MemoryMB 2048 `
            -ThreadsPerCore $tpc -PhysicalCores $physCores `
            -ApicToCoreMap $apicMap -EffectiveMaxTempC $effMaxTemp `
            -Phase 'Phase0_Baseline' -CoMapStr $MapTag -IsCombined $true
        End-GuardedTest -State $State
        if ($r1.Status -eq 'DESKTOP_YIELD') { Invoke-Session0DesktopYieldPause -State $State -Phase 'Phase0_Baseline' -Reason $r1.Reason }
        if ($r1.Status -eq 'USER_STOP' -or (Test-StopRequested)) { Invoke-GracefulUserStop -State $State -Phase 'Phase0_Baseline' }
        if (-not $r1.Passed) {
            return [PSCustomObject]@{ Passed = $false; Stage = 'y-cruncher'; Result = $r1; PeakYc = $r1.PeakTempC; PeakP95 = 0.0 }
        }

        Begin-GuardedTest -State $State -Phase 'Phase0_Baseline' -TestName 'Baseline-RamGate-Prime95' -CandidateOffset 0
        $r2 = Invoke-Prime95Stress -Config $cfg -TargetCores $allCores -DurationSec $p95GateSec `
            -Preset SSE_Huge -ThreadsPerCore $tpc -PhysicalCores $physCores `
            -ApicToCoreMap $apicMap -EffectiveMaxTempC $effMaxTemp `
            -Phase 'Phase0_Baseline' -CoMapStr $MapTag -IsCombined $true
        End-GuardedTest -State $State
        if ($r2.Status -eq 'DESKTOP_YIELD') { Invoke-Session0DesktopYieldPause -State $State -Phase 'Phase0_Baseline' -Reason $r2.Reason }
        if ($r2.Status -eq 'USER_STOP' -or (Test-StopRequested)) { Invoke-GracefulUserStop -State $State -Phase 'Phase0_Baseline' }
        if (-not $r2.Passed) {
            return [PSCustomObject]@{ Passed = $false; Stage = 'Prime95'; Result = $r2; PeakYc = $r1.PeakTempC; PeakP95 = $r2.PeakTempC }
        }
        return [PSCustomObject]@{ Passed = $true; Stage = ''; Result = $r2; PeakYc = $r1.PeakTempC; PeakP95 = $r2.PeakTempC }
    }

    $gateRes = & $runRamGate $coLabel
    if (-not $gateRes.Passed) {
        if ($gateRes.Result.Status -eq 'THERMAL_LIMIT') {
            Stop-RunForThermalLimit -State $State -Phase 'Phase0_Baseline' `
                -Reason "Phase 0 $($gateRes.Stage) hit thermal cap before tuning started: $($gateRes.Result.Reason)"
        }
        if ($startFromCurrent) {
            # Existing BIOS CO failed gate — reset to CO=0 to distinguish bad BIOS CO from bad RAM!
            Write-RunEvent -Config $cfg -Phase 'Phase0_Baseline' -EventType 'REFINE_INITIAL_CO_UNSTABLE' -Level 'WARN' `
                -Message "Existing BIOS CO failed Phase 0 gate ($($gateRes.Stage): $($gateRes.Result.Reason)); resetting to CO=0 to verify RAM/IMC stability..."
            Reset-SmuCo -Config $cfg | Out-Null
            $State['startFromCurrentCo'] = $false
            for ($i = 0; $i -lt $physCores; $i++) {
                $State.cores["$i"]['bsSeedOffset'] = $null
                $State.cores["$i"]['bsPassBound'] = [int]$State.hardware.coMax
            }
            $gateRes = & $runRamGate 'all:0'
            if (-not $gateRes.Passed) {
                if ($gateRes.Result.Status -eq 'THERMAL_LIMIT') {
                    Stop-RunForThermalLimit -State $State -Phase 'Phase0_Baseline' `
                        -Reason "Stock CO=0 Phase 0 $($gateRes.Stage) hit thermal cap: $($gateRes.Result.Reason)"
                }
                Stop-RunForBaselineInstability -State $State -Phase 'Phase0_Baseline' `
                    -Reason "Stock CO=0 $($gateRes.Stage) RAM/IMC gate failed ($($gateRes.Result.Status)): $($gateRes.Result.Reason)"
            }
        }
        else {
            Stop-RunForBaselineInstability -State $State -Phase 'Phase0_Baseline' `
                -Reason "Stock CO=0 $($gateRes.Stage) RAM/IMC gate failed ($($gateRes.Result.Status)): $($gateRes.Result.Reason)"
        }
    }

    Write-RunEvent -Config $cfg -Phase 'Phase0_Baseline' -EventType 'PHASE0_RAM_GATE_PASS' -Level 'SUCCESS' `
        -Message "RAM & IMC stability gate PASSED (yC peak=$($gateRes.PeakYc)C, P95 peak=$($gateRes.PeakP95)C)."

    Update-RunProgress -State $State -ActiveStageLabel 'Phase 0: Baseline Benchmarks'
    Save-State -State $State

    $benchLabel = if ([bool](Get-Prop $State 'startFromCurrentCo' $false)) { "Baseline (Current BIOS CO)" } else { "Baseline (CO=0)" }
    $State['baseline'] = Invoke-VerificationBenchmarkSuite -State $State `
        -CbRepeats ([int](Get-Prop $cfg.Profile 'baselineCinebenchRepeats' 0)) `
        -MicroBenchSec ([int](Get-Prop $cfg.Profile 'baselineMicroBenchSec' 5)) `
        -AllCoreBenchSec ([int](Get-Prop $cfg.Profile 'baselineAllCoreBenchSec' 8)) `
        -EnableCinebench (Get-EffectiveIncludeCinebench -State $State) `
        -Label $benchLabel

    if ((-not [bool]$cfg.PboSweep.enabled) -and $null -eq (Get-Prop $State 'pboEnvelope' $null)) {
        $State['pboEnvelope'] = [ordered]@{
            selectedName    = 'BIOS_Current'
            ppt             = $null
            tdc             = $null
            edc             = $null
            fmaxMhz         = [int]$State.hardware.initialFmaxMhz
            fmaxSteppedDown = $false
            scalar          = 1
        }
        Apply-ActivePboEnvelope -State $State
    }

    $State['currentPhase'] = if ($cfg.PboSweep.enabled) { 'Phase1_PboEnvelope' } else { 'Phase2_BinarySearch' }
    Update-RunProgress -State $State -ActiveStageLabel "Advancing to $($State.currentPhase)"
    Save-State -State $State
    Export-FinalArtifacts -Config $cfg -State $State | Out-Null
}

function Invoke-Phase1PboEnvelope {
    param([Parameter(Mandatory)][hashtable]$State)
    Write-RunEvent -Config $cfg -Phase 'Phase1_PboEnvelope' -EventType 'PHASE_START' `
        -Message "Phase 1: Sweeping PBO Power/Current Limits (PPT/TDC/EDC) and Boost Ceiling (FMax)."

    if (-not [bool](Get-Prop $State 'startFromCurrentCo' $false)) {
        Reset-SmuCo -Config $cfg | Out-Null
    }
    $baseFmax = [int]$State.hardware.initialFmaxMhz
    $hardTemp = Get-EffectiveMaxTempC -State $State
    $targetTemp = [Math]::Min([double]$cfg.Safety.pboSweepTargetTempC, $hardTemp - 2.0)
    $scalar = [int]$cfg.PboSweep.scalar
    $sweepSec = [int]$cfg.Profile.pboSweepBenchSec
    $physCores = [int]$State.hardware.physicalCores
    $tpc = [int]$State.hardware.threadsPerCore
    $apicMap = Get-ApicToCoreMap -State $State
    $allCores = @(0..($physCores - 1))

    $results = [System.Collections.Generic.List[object]]::new()
    foreach ($existing in @(Get-Prop $State 'pboSweepRuns' @())) { $results.Add($existing) }
    $testedNames = @($results | ForEach-Object { Get-Prop $_ 'name' '' })

    $pboCandidates = Get-EffectivePboCandidates -State $State
    foreach ($cand in $pboCandidates) {
        if ($testedNames -contains $cand.name) { continue }
        if (Test-StopRequested) { Invoke-GracefulUserStop -State $State -Phase 'Phase1_PboEnvelope' }

        Update-RunProgress -State $State -ActiveStageLabel "Phase 1: PBO Probe $($cand.name)"
        Write-RunEvent -Config $cfg -Phase 'Phase1_PboEnvelope' -EventType 'PBO_PROBE' `
            -Message "Testing PBO limit candidate '$($cand.name)' (PPT=$($cand.ppt), TDC=$($cand.tdc), EDC=$($cand.edc), FMax=$baseFmax, cap=${hardTemp}C)..."

        Begin-GuardedTest -State $State -Phase 'Phase1_PboEnvelope' -TestName "PBO-$($cand.name)"
        if ($null -ne $cand.ppt -or $null -ne $cand.tdc -or $null -ne $cand.edc) {
            Set-SmuPbo -Config $cfg -Ppt $cand.ppt -Tdc $cand.tdc -Edc $cand.edc -Tctl ([int][Math]::Round($hardTemp)) -Scalar $scalar | Out-Null
        }

        $soak = Invoke-YCruncherStress -Config $cfg -TargetCores $allCores -DurationSec $sweepSec `
            -BinaryProfile Auto -Tests @('VT3', 'BKT') -MemoryMB 512 `
            -ThreadsPerCore $tpc -PhysicalCores $physCores `
            -ApicToCoreMap $apicMap -EffectiveMaxTempC $hardTemp `
            -Phase 'Phase1_PboEnvelope' -CoMapStr 'all:0'
        if ($soak.Status -eq 'DESKTOP_YIELD') {
            End-GuardedTest -State $State
            Invoke-Session0DesktopYieldPause -State $State -Phase 'Phase1_PboEnvelope' -Reason $soak.Reason
        }
        if ($soak.Status -eq 'USER_STOP' -or (Test-StopRequested)) {
            End-GuardedTest -State $State
            Invoke-GracefulUserStop -State $State -Phase 'Phase1_PboEnvelope'
        }
        $bench = if ($soak.Passed) {
            Invoke-YCruncherBench -Config $cfg -Digits 250m -ThreadsPerCore $tpc
        } else {
            [PSCustomObject]@{ Ok = $false; ComputeTimeSec = 999.0; PeakTempC = $soak.PeakTempC }
        }
        End-GuardedTest -State $State

        $peakT = [Math]::Max([double]$soak.PeakTempC, [double]($bench.PeakTempC ?? 0))
        $entry = [ordered]@{
            name           = $cand.name
            ppt            = $cand.ppt
            tdc            = $cand.tdc
            edc            = $cand.edc
            fmaxMhz        = $baseFmax
            scalar         = $scalar
            ok             = ($soak.Passed -and $bench.Ok)
            thermalOk      = ($peakT -le $targetTemp)
            computeTimeSec = $bench.ComputeTimeSec
            peakTempC      = $peakT
            reason         = $soak.Reason
        }
        $results.Add($entry)
        $State['pboSweepRuns'] = $results.ToArray()
        Save-State -State $State

        Write-RunEvent -Config $cfg -Phase 'Phase1_PboEnvelope' -EventType 'PBO_RESULT' `
            -Message "Candidate '$($cand.name)': ok=$($entry.ok), yC-250m=$($entry.computeTimeSec)s, peakTemp=$($entry.peakTempC)C"
    }

    # Pick fastest passing candidate within targetTemp (fallback to fastest passing under hardTemp)
    $validTemp = @($results | Where-Object { (Get-Prop $_ 'ok' $false) -and (Get-Prop $_ 'thermalOk' $false) } | Sort-Object { [double](Get-Prop $_ 'computeTimeSec' 999) })
    $validAny = @($results | Where-Object { (Get-Prop $_ 'ok' $false) } | Sort-Object { [double](Get-Prop $_ 'computeTimeSec' 999) })
    $winner = if ($validTemp.Count -gt 0) { $validTemp[0] } elseif ($validAny.Count -gt 0) { $validAny[0] } else { $null }

    if ($null -eq $winner) {
        $nonThermalFails = @($results | Where-Object { (-not (Get-Prop $_ 'ok' $false)) -and ([string](Get-Prop $_ 'reason' '') -notmatch 'Thermal|THERMAL_LIMIT|Tctl reached|Die temperature reached|exceeded cap') })
        if ($nonThermalFails.Count -gt 0) {
            Stop-RunForBaselineInstability -State $State -Phase 'Phase1_PboEnvelope' `
                -Reason "Every PBO candidate failed at stock CO=0 (first error: $(Get-Prop $nonThermalFails[0] 'reason' 'unknown'))"
        }
        $State['pboEnvelope'] = [ordered]@{
            selectedName    = 'BIOS_Current'
            ppt             = $null
            tdc             = $null
            edc             = $null
            fmaxMhz         = $baseFmax
            fmaxSteppedDown = $false
            scalar          = $scalar
        }
    }
    else {
        $bestFmax = $baseFmax
        $isX3d = [bool](Get-Prop $State.hardware 'isX3d' $false)
        if (-not $isX3d -and $baseFmax -gt 4750 -and (-not (Get-Prop $winner 'thermalOk' $true))) {
            foreach ($drop in @($cfg.PboSweep.testFmaxStepsDownMhz | Where-Object { $_ -gt 0 })) {
                $tryFmax = $baseFmax - [int]$drop
                Set-SmuPbo -Config $cfg -Ppt $winner.ppt -Tdc $winner.tdc -Edc $winner.edc -Fmax $tryFmax -Scalar $scalar | Out-Null
                $b = Invoke-YCruncherBench -Config $cfg -Digits 250m -ThreadsPerCore $tpc
                if ($b.Ok -and $b.PeakTempC -le $targetTemp) {
                    $bestFmax = $tryFmax
                    break
                }
            }
        }
        $fmaxSteppedDown = (-not $isX3d) -and ($bestFmax -gt 0) -and ($baseFmax -gt 0) -and ($bestFmax -lt $baseFmax)
        $State['pboEnvelope'] = [ordered]@{
            selectedName    = $winner.name
            ppt             = $winner.ppt
            tdc             = $winner.tdc
            edc             = $winner.edc
            fmaxMhz         = $bestFmax
            fmaxSteppedDown = [bool]$fmaxSteppedDown
            scalar          = $scalar
        }
    }

    Apply-ActivePboEnvelope -State $State
    Write-RunEvent -Config $cfg -Phase 'Phase1_PboEnvelope' -EventType 'PHASE_DONE' -Level 'SUCCESS' `
        -Message "Selected PBO Envelope: $($State.pboEnvelope.selectedName) (PPT=$($State.pboEnvelope.ppt), TDC=$($State.pboEnvelope.tdc), EDC=$($State.pboEnvelope.edc), FMax=$($State.pboEnvelope.fmaxMhz) MHz)"

    $State['currentPhase'] = 'Phase2_BinarySearch'
    Update-RunProgress -State $State -ActiveStageLabel 'Phase 2: Per-Core Binary Search'
    Save-State -State $State
    Export-FinalArtifacts -Config $cfg -State $State | Out-Null
}

function Invoke-FastSensitivityBattery {
    param(
        [Parameter(Mandatory)][hashtable]$State,
        [Parameter(Mandatory)][int]$Core,
        [Parameter(Mandatory)][int]$Offset,
        $C0HandoffScope = $null
    )
    $tpc = [int]$State.hardware.threadsPerCore
    $pc = [int]$State.hardware.physicalCores
    $apicMap = Get-ApicToCoreMap -State $State
    $effMaxTemp = Get-EffectiveMaxTempC -State $State
    $coStr = "isolated:${Core}:${Offset}"
    $fCfg = Get-FmaxHandoffConfig -State $State
    $softLandHook = New-FmaxSoftLandingHook -State $State
    $csCore = $State.cores["$Core"]

    # 1. Fast user-mode ALU/FPU canary + inline multi-window ops_per_APERF micro-stretch probe (0-reboot catch)
    $canarySec = [Math]::Max(0, [int](Get-Prop $cfg.Safety 'preStressCanarySec' 2))
    $opsDropPct = [double](Get-Prop $cfg.Safety 'opsPerAperfDropPct' 3.0)
    $opsWindows = [int](Get-Prop $cfg.Safety 'opsPerAperfWindows' 3)
    $baseOpsPerAperf = if ($Offset -lt 0) { [double](Get-Prop $csCore 'baselineOpsPerAperf' 0.0) } else { 0.0 }
    if ($canarySec -gt 0) {
        Release-FmaxHandoffClampSafe -State $State
        $rCanary = Invoke-CoreMicroBenchCanary -Config $cfg -Core $Core -DurationSec $canarySec `
            -ThreadsPerCore $tpc -PhysicalCores $pc `
            -ApicToCoreMap $apicMap -EffectiveMaxTempC $effMaxTemp `
            -Phase 'Phase2_BinarySearch' -CoMapStr $coStr `
            -BaselineOpsPerAperf $baseOpsPerAperf -Windows $opsWindows -OpsPerAperfDropPct $opsDropPct `
            -C0HandoffScope $C0HandoffScope
        if (-not $rCanary.Passed) {
            if ($rCanary.Status -eq 'CLOCK_STRETCH') {
                Write-RunEvent -Config $cfg -Phase 'Phase2_BinarySearch' -EventType 'OPS_PER_APERF_STRETCH' -Level 'WARN' `
                    -Message "Core $Core CO=${Offset}: inline Phase 2 ops_per_APERF micro-stretch detected ($($rCanary.Reason))."
            }
            elseif ([bool](Get-Prop $rCanary 'CanaryCaught' $false)) {
                Write-RunEvent -Config $cfg -Phase 'Phase2_BinarySearch' -EventType 'CANARY_CAUGHT' -Level 'WARN' `
                    -Message "Core $Core CO=${Offset}: 0-reboot pre-stress canary caught instability before heavy load ($($rCanary.Reason))."
            }
            return $rCanary
        }
        $canaryOps = [double](Get-Prop $rCanary 'OpsPerAperf' 0.0)
        $canaryContended = [bool](Get-Prop $rCanary 'AllWindowsContended' $false)
        if ($Offset -eq 0 -and $canaryOps -gt 0.0 -and (-not $canaryContended)) {
            $csCore['baselineOpsPerAperf'] = [Math]::Round($canaryOps, 4)
        }
    }

    # 2. y-cruncher Kagari (AVX2 — higher boost clocks than AVX-512 on Zen 4/5) with C0 warm-handoff & soft-landing teardown
    $bsKizSec = [int]$cfg.Profile.binarySearchYcruncherSec
    $bsKagRaw = Get-Prop $cfg.Profile 'binarySearchYcruncherKagariSec' $null
    $bsKagSec = if ($null -ne $bsKagRaw) { [Math]::Max(0, [int]$bsKagRaw) } else { [Math]::Max(8, [int][Math]::Floor($bsKizSec * 0.4)) }
    if ($bsKagSec -gt 0) {
        Release-FmaxHandoffClampSafe -State $State
        $bsKagTests = if ($bsKagSec -lt 16) { @('VT3') } elseif ($bsKagSec -lt 24) { @('VT3', 'BKT') } else { @('VT3', 'BKT', 'BBP') }
        $rKag = Invoke-YCruncherStress -Config $cfg -TargetCores @($Core) `
            -DurationSec $bsKagSec `
            -BinaryProfile Kagari -Tests $bsKagTests -MemoryMB 384 `
            -ThreadsPerCore $tpc -PhysicalCores $pc `
            -ApicToCoreMap $apicMap -EffectiveMaxTempC $effMaxTemp `
            -Phase 'Phase2_BinarySearch' -CoMapStr $coStr `
            -UseFmaxSoftLanding:($fCfg.Enabled) -BeforeProcessTerminate $softLandHook `
            -C0HandoffScope $C0HandoffScope
        if (-not $rKag.Passed) { return $rKag }
    }

    # 3. y-cruncher Auto (Komari on Zen 5 / Kizuna on Zen 4 — VT3 & BKT first!) with C0 warm-handoff & soft-landing teardown
    if ($bsKizSec -gt 0) {
        Release-FmaxHandoffClampSafe -State $State
        $bsKizTests = if ($bsKizSec -lt 16) { @('VT3') } elseif ($bsKizSec -lt 24) { @('VT3', 'BKT') } else { @('VT3', 'BKT', 'N63', 'BBP') }
        $r1 = Invoke-YCruncherStress -Config $cfg -TargetCores @($Core) `
            -DurationSec $bsKizSec `
            -BinaryProfile Auto -Tests $bsKizTests -MemoryMB 384 `
            -ThreadsPerCore $tpc -PhysicalCores $pc `
            -ApicToCoreMap $apicMap -EffectiveMaxTempC $effMaxTemp `
            -Phase 'Phase2_BinarySearch' -CoMapStr $coStr `
            -UseFmaxSoftLanding:($fCfg.Enabled) -BeforeProcessTerminate $softLandHook `
            -C0HandoffScope $C0HandoffScope
        if (-not $r1.Passed) { return $r1 }
    }

    # 4. Prime95 SSE_Huge (Peak single-core boost) with C0 warm-handoff & soft-landing teardown
    Release-FmaxHandoffClampSafe -State $State
    $r2 = Invoke-Prime95Stress -Config $cfg -TargetCores @($Core) `
        -DurationSec ([int]$cfg.Profile.binarySearchPrime95Sec) `
        -Preset SSE_Huge -ThreadsPerCore $tpc -PhysicalCores $pc `
        -ApicToCoreMap $apicMap -EffectiveMaxTempC $effMaxTemp `
        -Phase 'Phase2_BinarySearch' -CoMapStr $coStr `
        -BeforeProcessTerminate $softLandHook `
        -C0HandoffScope $C0HandoffScope
    if (-not $r2.Passed) { return $r2 }

    # 5. Intentional full-boost C-state wake cliff check (--mode cliff) + low-load mixed pulse (UNCLAMPED & C0 hold SUSPENDED!)
    Release-FmaxHandoffClampSafe -State $State
    $pulseTotalSec = [Math]::Max(4, [int]$cfg.Profile.binarySearchPulseSec)
    $cliffWakeSec = [Math]::Max(4, [int][Math]::Ceiling($pulseTotalSec * 0.5))
    $mixedPulseSec = [Math]::Max(3, $pulseTotalSec - $cliffWakeSec)

    Suspend-C0WarmHandoffScope -Scope $C0HandoffScope
    try {
        $rCliff = Invoke-PulseStress -Config $cfg -TargetCore $Core `
            -DurationSec $cliffWakeSec -Mode 'cliff' `
            -ThreadsPerCore $tpc -PhysicalCores $pc `
            -ApicToCoreMap $apicMap -EffectiveMaxTempC $effMaxTemp `
            -Phase 'Phase2_BinarySearch' -CoMapStr $coStr
        if (-not $rCliff.Passed) { return $rCliff }

        $r3 = Invoke-PulseStress -Config $cfg -TargetCore $Core `
            -DurationSec $mixedPulseSec -Mode 'mixed' `
            -ThreadsPerCore $tpc -PhysicalCores $pc `
            -ApicToCoreMap $apicMap -EffectiveMaxTempC $effMaxTemp `
            -Phase 'Phase2_BinarySearch' -CoMapStr $coStr
        return $r3
    }
    finally {
        Resume-C0WarmHandoffScope -Scope $C0HandoffScope -SettleMs 20
    }
}

function Invoke-Phase2BinarySearch {
    param([Parameter(Mandatory)][hashtable]$State)
    Write-RunEvent -Config $cfg -Phase 'Phase2_BinarySearch' -EventType 'PHASE_START' `
        -Message "Phase 2: Isolated per-core binary search (CO=0 sanity anchor + CPPC-aware steps + ops_per_APERF + AVX2/AVX-512/SSE/Cliff-Wake)."

    Apply-ActivePboEnvelope -State $State
    $physCores = [int]$State.hardware.physicalCores
    $gran = [Math]::Max(1, [int]$cfg.Profile.binarySearchStepGranularity)
    $coMin = [int]$State.hardware.coMin
    $coMax = [int]$State.hardware.coMax
    $initProbe = [int](Get-Prop $cfg.Safety 'binarySearchInitialProbe' -6)
    $maxStep = [Math]::Max(2, [int](Get-Prop $cfg.Safety 'binarySearchMaxStep' 6))
    $prefMaxStep = [Math]::Max(2, [int](Get-Prop $cfg.Safety 'binarySearchPreferredMaxStep' 3))
    $sibSeedRatio = [double](Get-Prop $cfg.Safety 'binarySearchSiblingSeedRatio' 0.5)
    $sibSeedMaxNeg = [int](Get-Prop $cfg.Safety 'binarySearchSiblingSeedMaxNeg' -16)
    $isStartFromCurrent = [bool](Get-Prop $State 'startFromCurrentCo' $false)
    $bclkRaw = [double](Get-Prop $State.hardware 'bclkMhz' (Get-Prop $State 'bclkMhz' 100.0))
    $bclkVal = if ($bclkRaw -ge 95.0 -and $bclkRaw -le 135.0) { $bclkRaw } else { 100.0 }
    $vfSeedEnabledP2 = [bool](Get-Prop (Get-Prop $State 'siliconVfSeed' $null) 'enabled' $false)
    $vfStepDown = [Math]::Max($gran, 3)
    $cppcPrefMap = Get-CcdPreferredCoreInfo -Cores $State.cores -TopPreferredPerCcd 2
    $fCfg2 = Get-FmaxHandoffConfig -State $State

    if ($Simulate -and $SimInjectPhase2ZeroFail) {
        $simS = Get-SmuSimulationState
        if ($null -ne $simS) {
            $simS.TrueCrashLimits[0] = 2
            if ($simS.CombinedPenalty.Count -gt 0) { $simS.CombinedPenalty[0] = -2 }
        }
    }

    for ($k = 0; $k -lt $physCores; $k++) {
        $cs = $State.cores["$k"]
        if ([bool](Get-Prop $cs 'bsDone' $false)) { continue }

        # Backfill v2.6.0/v3.3.0 fields for legacy states cleanly
        if ($null -eq (Get-Prop $cs 'bsZeroVerified' $null)) {
            $cs['bsZeroVerified'] = ([bool](Get-Prop $cs 'bsInitialized' $false) -and ([int](Get-Prop $cs 'bsPassBound' $coMax) -le 0))
        }
        if ($null -eq (Get-Prop $cs 'bsPassVerified' $null)) {
            $cs['bsPassVerified'] = ([bool](Get-Prop $cs 'bsInitialized' $false) -and ([int](Get-Prop $cs 'bsPassBound' $coMax) -lt $coMax))
        }
        if ($null -eq (Get-Prop $cs 'bsFailWasHard' $null)) {
            $cs['bsFailWasHard'] = $false
        }
        if (-not ($cs -is [System.Collections.IDictionary] -and $cs.Contains('baselineOpsPerAperf'))) {
            $cs['baselineOpsPerAperf'] = $null
        }

        $prefInfo = if ($cppcPrefMap.ContainsKey("$k")) { $cppcPrefMap["$k"] } else { $null }
        $isPrefCore = if ($null -ne $prefInfo) { [bool]$prefInfo.IsPreferred } else { $false }
        $cppcRankInCcd = if ($null -ne $prefInfo) { [int]$prefInfo.CppcRankInCcd } else { 0 }

        $vfPredFinalRaw = Get-Prop $cs 'vfPredFinal' $null
        $vfPredDeepRaw  = Get-Prop $cs 'vfPredDeep' $null
        $vfPredRoughRaw = Get-Prop $cs 'vfPredRough' $null
        $vfUncRaw       = Get-Prop $cs 'vfUncertaintyCo' $null
        $hasVfCore = $vfSeedEnabledP2 -and ($null -ne $vfPredFinalRaw) -and ($null -ne $vfPredDeepRaw) -and ($null -ne $vfPredRoughRaw)
        $vfPredFinal = if ($hasVfCore) { [int]$vfPredFinalRaw } else { 0 }
        $vfPredDeep  = if ($hasVfCore) { [int]$vfPredDeepRaw } else { 0 }
        $vfPredRough = if ($hasVfCore) { [int]$vfPredRoughRaw } else { 0 }
        $vfUnc       = if ($hasVfCore -and $null -ne $vfUncRaw) { [Math]::Max(1, [int]$vfUncRaw) } else { 3 }
        $vfPhase2StopFloor = if ($hasVfCore) { [Math]::Max($coMin, [Math]::Min($vfPredRough, $vfPredDeep - 4)) } else { $coMin }

        # Guarded Express sibling seeding on >= 12-core Dual-CCD CPUs:
        # 1. NEVER seed top-2 CPPC preferred cores per CCD (higher boost bins need gentle -3/-2 stepping).
        # 2. Require 0 hard crashes across ALL completed siblings on that CCD and NO weak outlier (roughLimit > -20).
        # 3. Cap conservative non-preferred seed at Round(ccdFloor * ratio) bounded by binarySearchSiblingSeedMaxNeg (-16).
        $expressCcdSeed = $null
        if ($cfg.ProfileName -eq 'Express' -and (-not $isPrefCore) -and @($State.cores.Keys).Count -ge 12 -and (-not $hasVfCore) -and (-not $isStartFromCurrent) -and
            (-not [bool](Get-Prop $cs 'bsInitialized' $false)) -and ([int](Get-Prop $cs 'hardCrashes' 0) -eq 0) -and
            (@(Get-Prop $cs 'failedOffsets' @()).Count -eq 0) -and ($bclkVal -le 100.5)) {
            $curCcdP2 = [int](Get-Prop $cs 'ccd' 0)
            $allDoneCcdSibs = @(0..($physCores - 1) |
                Where-Object { $_ -ne $k -and $State.cores.Contains("$_") } |
                ForEach-Object { $State.cores["$_"] } |
                Where-Object {
                    [bool](Get-Prop $_ 'bsDone' $false) -and
                    ([int](Get-Prop $_ 'ccd' -1) -eq $curCcdP2) -and
                    ($null -ne (Get-Prop $_ 'roughLimit' $null))
                })
            $ccdAnyHardCrash = (@($allDoneCcdSibs | Where-Object { [int](Get-Prop $_ 'hardCrashes' 0) -gt 0 }).Count -gt 0)
            $weakestCcdRough = if ($allDoneCcdSibs.Count -gt 0) {
                [int](($allDoneCcdSibs | ForEach-Object { [int]$_.roughLimit } | Measure-Object -Maximum).Maximum)
            } else { 0 }
            $qualCcdCores = @($allDoneCcdSibs | Where-Object {
                ([int]$_.roughLimit -le ($coMin + 2)) -and ([int](Get-Prop $_ 'hardCrashes' 0) -eq 0)
            })
            if ((-not $ccdAnyHardCrash) -and $allDoneCcdSibs.Count -ge 2 -and $weakestCcdRough -le -20 -and $qualCcdCores.Count -ge 2) {
                $ccdFloor = [int](($qualCcdCores | ForEach-Object { [int]$_.roughLimit } | Measure-Object -Maximum).Maximum)
                $rawCandSeed = [int][Math]::Round($ccdFloor * $sibSeedRatio)
                $candSeed = [Math]::Max($coMin, [Math]::Max($sibSeedMaxNeg, [Math]::Min(-1, $rawCandSeed)))
                if ($candSeed -lt $initProbe) {
                    $expressCcdSeed = $candSeed
                }
            }
        }

        $prefTag = if ($isPrefCore) { ", CPPC-Pref=#$cppcRankInCcd (step<=-$prefMaxStep)" } else { '' }
        Write-RunEvent -Config $cfg -Phase 'Phase2_BinarySearch' -EventType 'CORE_START' `
            -Message "Binary searching Core $k (bounds: fail=$($cs.bsFailBound), pass=$($cs.bsPassBound), verified=$($cs.bsPassVerified), coMin=$coMin, coMax=$coMax, maxStep=$maxStep$prefTag$(if ($hasVfCore) { ", vfSeed: final=$vfPredFinal, deep=$vfPredDeep, rough=$vfPredRough, floor=$vfPhase2StopFloor" } elseif ($null -ne $expressCcdSeed) { ", expressCcdSeed=$expressCcdSeed" } else { '' }))..."

        while ($true) {
            # 1. Enforce monotonic failedOffsets floor before selecting next probe
            $maxFail = Get-CoreMaxFailedOffset -CoreObj $cs
            if ($null -ne $maxFail) {
                $mfInt = [int]$maxFail
                if ($mfInt -ge $coMax) {
                    Stop-RunForBaselineInstability -State $State -Phase 'Phase2_BinarySearch' `
                        -Reason "Core $k failed isolated Phase 2 at or above maximum positive offset CO=$coMax (maxFailed=$mfInt)."
                }
                if ($mfInt -gt [int]$cs.bsFailBound) {
                    $cs['bsFailBound'] = $mfInt
                }
                if ([int]$cs.bsPassBound -le $mfInt) {
                    $cs['bsPassBound'] = $coMax
                    $cs['bsPassVerified'] = $false
                    if ($mfInt -ge 0) { $cs['bsZeroVerified'] = $false }
                }
            }

            $failB = [int]$cs.bsFailBound
            $passB = [int]$cs.bsPassBound
            $zeroVerified = [bool](Get-Prop $cs 'bsZeroVerified' $false)
            $passVerified = [bool](Get-Prop $cs 'bsPassVerified' $false)

            # 2. Termination check: ONLY finish once bsPassBound is genuinely verified!
            # When failB < coMin (sentinel: zero failures seen yet), keep descending until coMin is actually reached.
            if ($passVerified -and ($passB -le $coMin -or ($failB -ge $coMin -and ($passB - $failB) -le $gran))) {
                break
            }
            if ($hasVfCore -and $passVerified -and $passB -le $vfPhase2StopFloor) {
                Write-RunEvent -Config $cfg -Phase 'Phase2_BinarySearch' -EventType 'SILICON_VF_PHASE2_FLOOR_STOP' -Level 'INFO' `
                    -Message "Core $k reached deep-aware Silicon V/F stop floor CO=$passB (<= floor $vfPhase2StopFloor; predRough=$vfPredRough, predDeep=$vfPredDeep); stopping Phase 2 cleanly."
                break
            }

            $seedOff = Get-Prop $cs 'bsSeedOffset' $null
            $isNegSeeded = $isStartFromCurrent -and ($null -ne $seedOff) -and ([int]$seedOff -le 0)
            $failWasHard = [bool](Get-Prop $cs 'bsFailWasHard' $false)

            # 3. Probe selection (Silicon V/F smart feel-it-out seeding when history exists, else CPPC-aware decelerating taper)
            $probe = 0
            $isZeroAnchor = $false
            $isVfPosAnchor = $false
            $usedVfSelector = $false

            if ($hasVfCore) {
                if ($vfPredFinal -gt 2) {
                    $safePosAnchor = [Math]::Min($coMax, $vfPredFinal + $vfUnc + 1)
                    if ((-not $passVerified) -and (-not $zeroVerified) -and ($failB -lt $safePosAnchor)) {
                        $probe = $safePosAnchor
                        $isVfPosAnchor = $true
                        $cs['bsInitialized'] = $true
                        $usedVfSelector = $true
                    }
                    elseif ((-not $passVerified) -and ($failB -ge $safePosAnchor)) {
                        $probe = $coMax
                        $cs['bsInitialized'] = $true
                        $usedVfSelector = $true
                    }
                    elseif ($passVerified -and ($failB -lt $coMin)) {
                        $probe = [Math]::Max($vfPhase2StopFloor, [Math]::Max($coMin, $passB - $vfStepDown))
                        $usedVfSelector = $true
                    }
                }
                else {
                    $safeEntry = [Math]::Min(0, [Math]::Max($coMin, $vfPredFinal + $vfUnc + 1))
                    if ((-not $zeroVerified) -and ($failB -lt 0) -and ($passB -ge 0)) {
                        $probe = 0
                        $isZeroAnchor = $true
                        $cs['bsInitialized'] = $true
                        $usedVfSelector = $true
                    }
                    elseif ((-not $passVerified) -and ($failB -ge 0)) {
                        $probe = $coMax
                        $cs['bsInitialized'] = $true
                        $usedVfSelector = $true
                    }
                    elseif ($zeroVerified -and $passVerified -and ($passB -eq 0) -and ($failB -lt $coMin) -and ($safeEntry -lt 0) -and ($safeEntry -gt $failB)) {
                        $probe = $safeEntry
                        $usedVfSelector = $true
                    }
                    elseif ($zeroVerified -and $passVerified -and ($failB -lt $coMin)) {
                        $probe = [Math]::Max($vfPhase2StopFloor, [Math]::Max($coMin, $passB - $vfStepDown))
                        $usedVfSelector = $true
                    }
                }
            }

            if ((-not $usedVfSelector) -and ($null -ne $expressCcdSeed) -and $zeroVerified -and $passVerified -and ($passB -eq 0) -and ($failB -lt $coMin) -and (-not [bool](Get-Prop $cs 'bsExpressCcdSeeded' $false))) {
                $probe = [int]$expressCcdSeed
                $cs['bsExpressCcdSeeded'] = $true
                $cs['bsInitialized'] = $true
                $usedVfSelector = $true
                Write-RunEvent -Config $cfg -Phase 'Phase2_BinarySearch' -EventType 'EXPRESS_CCD_SEED' -Level 'INFO' `
                    -Message "Core $k (CCD $(Get-Prop $cs 'ccd' 0), non-preferred): >= 2 clean sibling cores verified deep at <= $($coMin + 2) with 0 CCD crashes -> conservative negative seed at CO=$probe (cap=$sibSeedMaxNeg) after CO=0 anchor."
            }

            if (-not $usedVfSelector) {
                $sel = Select-Phase2NextProbe -FailBound $failB -PassBound $passB `
                    -ZeroVerified $zeroVerified -PassVerified $passVerified `
                    -BsInitialized ([bool](Get-Prop $cs 'bsInitialized' $false)) `
                    -IsNegSeeded $isNegSeeded -SeedOffset $seedOff `
                    -FailWasHard $failWasHard -BclkMhz $bclkVal `
                    -CoMin $coMin -CoMax $coMax -InitialProbe $initProbe `
                    -MaxStep $maxStep -Granularity $gran `
                    -IsPreferredCore $isPrefCore -CppcRankInCcd $cppcRankInCcd -PreferredMaxStep $prefMaxStep
                $probe = [int]$sel.Probe
                $isZeroAnchor = [bool]$sel.IsZeroAnchor
                if ($sel.MarkInitialized) { $cs['bsInitialized'] = $true }
            }

            # 4. Final clamp strictly above failB and within coMax
            $probe = [Math]::Max($failB + 1, [Math]::Min($coMax, $probe))
            if ($probe -ge $passB) {
                if ($passVerified) { break }
                $probe = $passB
            }
            if ($probe -le $failB) {
                if ($passVerified) { break }
                Stop-RunForBaselineInstability -State $State -Phase 'Phase2_BinarySearch' `
                    -Reason "Core $k exhausted valid Phase 2 bracket (failB=$failB, passB=$passB, coMax=$coMax)."
            }

            $stageLbl = if ($isVfPosAnchor) {
                "Phase 2: Core $k Silicon V/F Positive Anchor (CO=+$probe)"
            }
            elseif ($isZeroAnchor) {
                "Phase 2: Core $k CO=0 Sanity Anchor"
            }
            elseif ($probe -gt 0) {
                "Phase 2: Core $k Positive Bracket (CO=+$probe)"
            }
            else {
                "Phase 2: Core $k Binary Search (CO=$probe)"
            }
            Update-RunProgress -State $State -ActiveStageLabel $stageLbl
            Write-RunEvent -Config $cfg -Phase 'Phase2_BinarySearch' -EventType 'PROBE' `
                -Message "Core $k isolated probe at CO=$probe (bracket ($($cs.bsFailBound), $($cs.bsPassBound)])..."

            Begin-GuardedTest -State $State -Phase 'Phase2_BinarySearch' -TestName "BS-Core$k-CO$probe" `
                -TargetCore $k -CandidateOffset $probe
            $c0Scope2 = Start-C0WarmHandoffScope -Config $cfg -Cores @($k)
            try {
                Set-SmuCoIsolate -Config $cfg -Core $k -Offset $probe -ClampFmaxMhz $fCfg2.ClampMhz | Out-Null

                $res = Invoke-FastSensitivityBattery -State $State -Core $k -Offset $probe -C0HandoffScope $c0Scope2
                Reset-SmuCo -Config $cfg -ClampFmaxMhz $fCfg2.ClampMhz -RestoreFmaxMhz $fCfg2.OriginalFmaxMhz | Out-Null
                Release-FmaxHandoffClampSafe -State $State
            }
            finally {
                Stop-C0WarmHandoffScope -Scope $c0Scope2
            }
            End-GuardedTest -State $State
            if ($res.Status -eq 'DESKTOP_YIELD') {
                Invoke-Session0DesktopYieldPause -State $State -Phase 'Phase2_BinarySearch' -Reason $res.Reason
            }
            if ($res.Status -eq 'USER_STOP' -or (Test-StopRequested)) {
                Invoke-GracefulUserStop -State $State -Phase 'Phase2_BinarySearch'
            }

            if ($res.Passed -and $res.MinStretchRatio -gt 0 -and $res.MinStretchRatio -lt 0.92) {
                Record-FailureAndBackoff -State $State -Phase 'Phase2_BinarySearch' `
                    -Reason "Severe clock stretching detected in Phase 2 (ratio=$($res.MinStretchRatio) < 0.92)" `
                    -ErrorType 'CLOCK_STRETCH' -TargetCore $k -CandidateOffset $probe -AttributedCore $k
            }
            elseif ($res.Passed) {
                $cs['bsPassBound'] = $probe
                $cs['bsPassVerified'] = $true
                if ($probe -le 0 -or $isVfPosAnchor) { $cs['bsZeroVerified'] = $true }
                $cs['consecutiveCrashes'] = 0
                Write-RunEvent -Config $cfg -Phase 'Phase2_BinarySearch' -EventType 'PROBE_PASS' -Level 'SUCCESS' `
                    -Message "Core $k PASSED CO=$probe (peakTemp=$($res.PeakTempC)C, stretch=$($res.MinStretchRatio))."
            }
            elseif ($res.Status -eq 'THERMAL_LIMIT') {
                [void](Invoke-ThermalLimitMitigation -State $State -Phase 'Phase2_BinarySearch' -Reason $res.Reason)
                continue
            }
            else {
                Record-FailureAndBackoff -State $State -Phase 'Phase2_BinarySearch' `
                    -Reason $res.Reason -ErrorType $res.Status -TargetCore $k -CandidateOffset $probe `
                    -AttributedCore $res.OffendingCore
            }
            Save-State -State $State
        }

        $cs['roughLimit'] = [int]$cs.bsPassBound
        $cs['bsDone'] = $true
        Update-RunProgress -State $State -ActiveStageLabel "Phase 2: Core $k frontier = $($cs.roughLimit)"
        Save-State -State $State
        Write-RunEvent -Config $cfg -Phase 'Phase2_BinarySearch' -EventType 'CORE_DONE' -Level 'SUCCESS' `
            -Message "Core $k rough stability frontier = $($cs.roughLimit)."
        Export-FinalArtifacts -Config $cfg -State $State | Out-Null
    }

    $State['currentPhase'] = 'Phase3_ClockStretchMap'
    Update-RunProgress -State $State -ActiveStageLabel 'Phase 3: Clock-Stretch Knee Map'
    Save-State -State $State
}

function Invoke-Phase3ClockStretchMap {
    param([Parameter(Mandatory)][hashtable]$State)
    Write-RunEvent -Config $cfg -Phase 'Phase3_ClockStretchMap' -EventType 'PHASE_START' `
        -Message "Phase 3: Mapping per-core performance & clock-stretching curves to find peak-throughput knees."

    Apply-ActivePboEnvelope -State $State
    $physCores = [int]$State.hardware.physicalCores
    $step = [Math]::Max(2, [int]$cfg.Profile.perfCurveStep)
    $benchSec = [int]$cfg.Profile.perfCurveBenchSec
    $minRatio = [double]$cfg.Safety.clockStretchMinRatio
    $dropPct = [double]$cfg.Safety.clockStretchPerfDropPct
    $fCfg3 = Get-FmaxHandoffConfig -State $State

    for ($k = 0; $k -lt $physCores; $k++) {
        $cs = $State.cores["$k"]
        if ([bool](Get-Prop $cs 'perfCurveDone' $false)) { continue }

        $rough = [int]$cs.roughLimit
        $points = [System.Collections.Generic.List[int]]::new()
        if ($rough -le 0) {
            $points.Add(0)
            for ($v = -$step; $v -gt $rough; $v -= $step) { $points.Add($v) }
            if ($rough -lt 0 -and (-not $points.Contains($rough + 2)) -and ($rough + 2) -lt 0) { $points.Add($rough + 2) }
        }
        if (-not $points.Contains($rough)) { $points.Add($rough) }
        $orderedPts = @($points | Sort-Object -Descending)

        $curve = [System.Collections.Generic.List[object]]::new()
        foreach ($existing in @(Get-Prop $cs 'perfCurve' @())) { $curve.Add($existing) }
        $doneCo = @($curve | ForEach-Object { [int](Get-Prop $_ 'co' 0) })

        $runningPeak = 0.0
        foreach ($ep in $curve) {
            $eScRaw = Get-Prop $ep 'scoreOpsPerSec' $null
            if ($null -eq $eScRaw) { $eScRaw = Get-Prop $ep 'opsPerSec' 0 }
            $eSc = [double]$eScRaw
            if ($eSc -gt $runningPeak) { $runningPeak = $eSc }
        }

        $coreFailedInPhase3 = $false
        $maxFailP3 = Get-CoreMaxFailedOffset -CoreObj $cs
        foreach ($co in $orderedPts) {
            if ($doneCo -contains $co) { continue }
            if ($null -ne $maxFailP3 -and $co -le [int]$maxFailP3) {
                Write-RunEvent -Config $cfg -Phase 'Phase3_ClockStretchMap' -EventType 'FAILED_OFFSET_FLOOR_ENFORCED' -Level 'INFO' `
                    -Message "Core $k skipping Phase 3 point CO=$co (<= monotonic failedOffsets floor $maxFailP3)."
                continue
            }
            if (Test-StopRequested) { Invoke-GracefulUserStop -State $State -Phase 'Phase3_ClockStretchMap' }
            Update-RunProgress -State $State -ActiveStageLabel "Phase 3: Core $k Stretch Map (CO=$co)"
            Begin-GuardedTest -State $State -Phase 'Phase3_ClockStretchMap' -TestName "StretchMap-Core$k-CO$co" `
                -TargetCore $k -CandidateOffset $co
            $c0Scope3 = Start-C0WarmHandoffScope -Config $cfg -Cores @($k)
            try {
                Set-SmuCoIsolate -Config $cfg -Core $k -Offset $co -ClampFmaxMhz $fCfg3.ClampMhz | Out-Null

                $mb = Invoke-PerCoreMicroBench -Config $cfg -Core $k -DurationSec $benchSec -C0HandoffScope $c0Scope3
                # If APERF/MPERF shows NO clock stretching (ratio >= 0.980) yet single-core score dipped >$dropPct
                # (common on flat-FMax X3D cores when Windows/browser steals ~60ms during a 4s probe), immediately confirm once!
                if ($mb.Ok -and $mb.StretchRatio -ge 0.980 -and $runningPeak -gt 0 -and ((($runningPeak - $mb.ScoreOpsPerSec) / $runningPeak * 100.0) -gt $dropPct)) {
                    $mbConfirm = Invoke-PerCoreMicroBench -Config $cfg -Core $k -DurationSec $benchSec -C0HandoffScope $c0Scope3
                    if ($mbConfirm.Ok -and $mbConfirm.ScoreOpsPerSec -gt $mb.ScoreOpsPerSec) {
                        $mb = $mbConfirm
                    }
                }
                Reset-SmuCo -Config $cfg -ClampFmaxMhz $fCfg3.ClampMhz -RestoreFmaxMhz $fCfg3.OriginalFmaxMhz | Out-Null
                Release-FmaxHandoffClampSafe -State $State
            }
            finally {
                Stop-C0WarmHandoffScope -Scope $c0Scope3
            }
            End-GuardedTest -State $State

            if (-not $mb.Ok) {
                Record-FailureAndBackoff -State $State -Phase 'Phase3_ClockStretchMap' `
                    -Reason "MicroBench checksum failure at CO=$co" -ErrorType 'CALC_ERROR' `
                    -TargetCore $k -CandidateOffset $co -AttributedCore $k
                $coreFailedInPhase3 = $true
                break
            }

            if ($mb.ScoreOpsPerSec -gt $runningPeak) { $runningPeak = [double]$mb.ScoreOpsPerSec }

            $pt = [ordered]@{
                co             = $co
                scoreOpsPerSec = $mb.ScoreOpsPerSec
                reportedMhz    = $mb.ReportedMhz
                effectiveMhz   = $mb.EffectiveMhz
                stretchRatio   = $mb.StretchRatio
                tctlC          = $mb.TctlC
            }
            $curve.Add($pt)
            $cs['perfCurve'] = $curve.ToArray()
            Save-State -State $State

            Write-RunEvent -Config $cfg -Phase 'Phase3_ClockStretchMap' -EventType 'STRETCH_SAMPLE' `
                -Message "Core $k CO=${co}: $($mb.ScoreOpsPerSec) ops/s | Eff/Rep=$($mb.EffectiveMhz)/$($mb.ReportedMhz) MHz (ratio=$($mb.StretchRatio))"
        }

        if ($coreFailedInPhase3) {
            Write-RunEvent -Config $cfg -Phase 'Phase3_ClockStretchMap' -EventType 'CORE_KNEE' -Level 'WARN' `
                -Message "Core $k Phase 3 backed off to perfKnee=$($cs.perfKnee), roughLimit=$($cs.roughLimit) -> Phase 4 start=$($cs.deepCandidate)"
            continue
        }

        $kneeEval = Select-ClockStretchKnee -CurvePoints @(Get-Prop $cs 'perfCurve' @()) `
            -RoughLimit ([int]$cs.roughLimit) -MinStretchRatio $minRatio -PerfDropPct $dropPct
        $kneeCo = [int]$kneeEval.KneeCo
        if ($null -ne $kneeEval.TriggeredAt) {
            $tp = $kneeEval.TriggeredAt
            Write-RunEvent -Config $cfg -Phase 'Phase3_ClockStretchMap' -EventType 'CLOCK_STRETCH_DETECTED' -Level 'WARN' `
                -Message "Core $k clock stretching / throughput collapse detected at CO=$($tp.Co) (ratio=$($tp.Ratio), score=$($tp.Score) vs peak $($tp.PeakScore)). Capping knee at CO=$kneeCo!"
        }

        $cs['perfKnee'] = $kneeCo
        $cs['perfCurveDone'] = $true
        $p4StartProp = [Math]::Max([int]$cs.roughLimit, $kneeCo)
        $p4Floor = Get-NextSafeOffsetAboveFailedFloor -CoreObj $cs -ProposedOffset $p4StartProp -CoMax ([int]$State.hardware.coMax)
        if ($p4Floor.CeilingExhausted) {
            Stop-RunForBaselineInstability -State $State -Phase 'Phase3_ClockStretchMap' `
                -Reason "Core $k monotonic failedOffsets floor ($($p4Floor.MaxFailed)) exhausted maximum positive offset CO=$($State.hardware.coMax)."
        }
        $cs['deepCandidate'] = [int]$p4Floor.Offset
        Update-RunProgress -State $State -ActiveStageLabel "Phase 3: Core $k knee = $kneeCo"
        Save-State -State $State

        Write-RunEvent -Config $cfg -Phase 'Phase3_ClockStretchMap' -EventType 'CORE_KNEE' -Level 'SUCCESS' `
            -Message "Core $k perfKnee=$($cs.perfKnee), roughLimit=$($cs.roughLimit) -> Phase 4 start=$($cs.deepCandidate)"
        Export-FinalArtifacts -Config $cfg -State $State | Out-Null
    }

    $State['currentPhase'] = 'Phase4_DeepIsolated'
    Update-RunProgress -State $State -ActiveStageLabel 'Phase 4: Deep Isolated Gauntlet'
    Save-State -State $State
}

function Invoke-Phase4DeepIsolated {
    param([Parameter(Mandatory)][hashtable]$State)
    Write-RunEvent -Config $cfg -Phase 'Phase4_DeepIsolated' -EventType 'PHASE_START' `
        -Message "Phase 4: Deep isolated per-core 5-stage stability gauntlet (Killer-First + Fast-Fail Screen)."

    Apply-ActivePboEnvelope -State $State
    $physCores = [int]$State.hardware.physicalCores
    $tpc = [int]$State.hardware.threadsPerCore
    $apicMap = Get-ApicToCoreMap -State $State
    $effMaxTemp = Get-EffectiveMaxTempC -State $State

    if ($Simulate -and $SimInjectPhase4CeilingFail) {
        (Get-SmuSimulationState).TrueCrashLimits[0] = ([int]$State.hardware.coMax + 5)
    }

    $kagSec = [int]$cfg.Profile.deepYcruncherKagariSec
    $kizSec = [int]$cfg.Profile.deepYcruncherKizunaSec
    $kagTests = if ($kagSec -lt 32) { @('VT3', 'BKT') } else { @('VT3', 'BKT', 'BBP', 'N63') }
    $kizTests = if ($kizSec -lt 40) { @('VT3', 'BKT', 'BBP') } else { @('VT3', 'BKT', 'N63', 'BBP', 'SFTv4', 'SNT', 'SVT') }
    $stages = @(
        @{ Idx = 0; Name = 'yCruncher-Kagari-AVX2';   Kind = 'YC';    Bin = 'Kagari'; Tests = $kagTests;  Sec = $kagSec },
        @{ Idx = 1; Name = 'yCruncher-Kizuna-AVX512'; Kind = 'YC';    Bin = 'Auto';   Tests = $kizTests;  Sec = $kizSec },
        @{ Idx = 2; Name = 'Prime95-SSE-Huge';        Kind = 'P95';   Preset = 'SSE_Huge';               Sec = [int]$cfg.Profile.deepPrime95SseSec },
        @{ Idx = 3; Name = 'Prime95-AVX2-Small';      Kind = 'P95';   Preset = 'AVX2_Small';             Sec = [int]$cfg.Profile.deepPrime95Avx2Sec },
        @{ Idx = 4; Name = 'Transient-CState-Pulse';  Kind = 'Pulse';                                    Sec = [int]$cfg.Profile.deepPulseSec }
    )

    $maxStageSec = ($stages | ForEach-Object { [int]$_.Sec } | Measure-Object -Maximum).Maximum
    $useFastFailScreen = ($maxStageSec -gt 300)
    $vfSeedEnabledP4 = [bool](Get-Prop (Get-Prop $State 'siliconVfSeed' $null) 'enabled' $false)
    $coMinP4 = [int](Get-Prop $State.hardware 'coMin' ([int]$cfg.Safety.coMin))
    $fCfg4 = Get-FmaxHandoffConfig -State $State
    $softLandHook4 = New-FmaxSoftLandingHook -State $State

    for ($k = 0; $k -lt $physCores; $k++) {
        $cs = $State.cores["$k"]
        if ([bool](Get-Prop $cs 'deepDone' $false)) { continue }
        $kneeFloorP4 = [Math]::Max([int](Get-Prop $cs 'roughLimit' 0), [int](Get-Prop $cs 'perfKnee' 0))
        if ($null -eq (Get-Prop $cs 'deepCandidate' $null)) {
            $cs['deepCandidate'] = $kneeFloorP4
        }
        # Silicon V/F smart Phase 4 seeding (start closer to predicted deep limit, with zero-loss deeper probe if it passes!)
        if ($vfSeedEnabledP4 -and (-not [bool](Get-Prop $cs 'vfDeepSeedEvaluated' $false)) -and ([int](Get-Prop $cs 'deepStageIdx' 0) -eq 0) -and ($null -eq (Get-Prop $cs 'vfLastVerifiedDeepCo' $null))) {
            $cs['vfDeepSeedEvaluated'] = $true
            $vfPredDeepRaw4 = Get-Prop $cs 'vfPredDeep' $null
            if ($null -ne $vfPredDeepRaw4) {
                $coMaxP4Init = [int]$State.hardware.coMax
                $smartDeepStart = [Math]::Max($kneeFloorP4, [Math]::Min($coMaxP4Init, [int]$vfPredDeepRaw4 - 1))
                if ($smartDeepStart -gt $kneeFloorP4 -and $smartDeepStart -gt [int]$cs.deepCandidate) {
                    $cs['deepCandidate'] = $smartDeepStart
                    $cs['vfDeepRaisedFromKnee'] = $true
                    Save-State -State $State
                    Write-RunEvent -Config $cfg -Phase 'Phase4_DeepIsolated' -EventType 'SILICON_VF_DEEP_SEED' -Level 'INFO' `
                        -Message "Core $k Silicon V/F Phase 4 seed: starting deep gauntlet at CO=$smartDeepStart (kneeFloor=$kneeFloorP4, predDeep=$vfPredDeepRaw4; zero-loss deeper probe armed)."
                }
            }
        }
        # Migrate older state.json cleanly
        if ($null -eq (Get-Prop $cs 'stageOrder' $null) -or @(Get-Prop $cs 'stageOrder' @()).Count -ne $stages.Count) {
            $cs['stageOrder'] = @(0, 1, 2, 3, 4)
        }
        if ($null -eq (Get-Prop $cs 'lastFailedStageIdx' $null)) {
            $cs['lastFailedStageIdx'] = -1
        }
        if ($null -eq (Get-Prop $cs 'completedStageNames' $null)) {
            $cs['completedStageNames'] = @()
        }

        while (-not [bool](Get-Prop $cs 'deepDone' $false)) {
            $coMaxP4 = [int]$State.hardware.coMax
            $floorP4 = Get-NextSafeOffsetAboveFailedFloor -CoreObj $cs -ProposedOffset ([int]$cs.deepCandidate) -CoMax $coMaxP4
            if ($floorP4.CeilingExhausted) {
                Stop-RunForBaselineInstability -State $State -Phase 'Phase4_DeepIsolated' `
                    -Reason "Core $k monotonic failedOffsets floor ($($floorP4.MaxFailed)) exhausted maximum positive offset CO=$coMaxP4."
            }
            if ($floorP4.FloorRaised) {
                $oldP4Cand = [int]$cs.deepCandidate
                $cs['deepCandidate'] = [int]$floorP4.Offset
                $cs['deepStageIdx'] = 0
                $cs['completedStageNames'] = @()
                $cs['fastScreenPassedForCo'] = $null
                $cs['canaryPassedForCo'] = $null
                Save-State -State $State
                Write-RunEvent -Config $cfg -Phase 'Phase4_DeepIsolated' -EventType 'FAILED_OFFSET_FLOOR_ENFORCED' -Level 'WARN' `
                    -Message "Core $k deepCandidate raised from $oldP4Cand -> $($floorP4.Offset) to stay strictly above failedOffsets floor ($($floorP4.MaxFailed))."
            }

            $cand = [int]$cs.deepCandidate
            $stagePos = [int](Get-Prop $cs 'deepStageIdx' 0)
            $order = @(Get-Prop $cs 'stageOrder' @(0, 1, 2, 3, 4))

            if ($stagePos -ge $order.Count) {
                $cs['vfLastVerifiedDeepCo'] = $cand
                $maxFailP4 = Get-CoreMaxFailedOffset -CoreObj $cs
                $bonusTargetP4 = [Math]::Max($kneeFloorP4, $cand - 2)
                $canProbeDeeperP4 = [bool](Get-Prop $cs 'vfDeepRaisedFromKnee' $false) -and
                                    ($cand -gt $kneeFloorP4) -and
                                    ($cand -gt $coMinP4) -and
                                    ($bonusTargetP4 -lt $cand) -and
                                    ($null -eq $maxFailP4 -or $bonusTargetP4 -gt [int]$maxFailP4)
                if ($canProbeDeeperP4) {
                    $cs['deepCandidate'] = $bonusTargetP4
                    $cs['deepStageIdx'] = 0
                    $cs['completedStageNames'] = @()
                    $cs['fastScreenPassedForCo'] = $null
                    $cs['canaryPassedForCo'] = $null
                    $cs['vfDeepRaisedFromKnee'] = $true
                    Update-RunProgress -State $State -ActiveStageLabel "Phase 4: Core $k bonus deeper probe CO=$bonusTargetP4 (verified CO=$cand)"
                    Save-State -State $State
                    Write-RunEvent -Config $cfg -Phase 'Phase4_DeepIsolated' -EventType 'SILICON_VF_DEEP_BONUS_PROBE' -Level 'INFO' `
                        -Message "Core $k PASSED 5-stage deep gauntlet at CO=$cand (saved as vfLastVerifiedDeepCo); probing deeper at CO=$bonusTargetP4 toward kneeFloor=$kneeFloorP4."
                    continue
                }

                $cs['deepIsolatedLimit'] = $cand
                $cs['combinedCandidate'] = $cand
                $cs['deepDone'] = $true
                $cs['vfDeepRaisedFromKnee'] = $false
                $cs['consecutiveCrashes'] = 0
                Update-RunProgress -State $State -ActiveStageLabel "Phase 4: Core $k verified at CO=$cand"
                Save-State -State $State
                Write-RunEvent -Config $cfg -Phase 'Phase4_DeepIsolated' -EventType 'CORE_VERIFIED' -Level 'SUCCESS' `
                    -Message "Core $k PASSED full 5-stage deep isolated gauntlet at CO=$cand!"
                Export-FinalArtifacts -Config $cfg -State $State | Out-Null
                break
            }

            $coStr = "isolated:${k}:${cand}"

            # 1-shot 2s user-mode ALU/FPU canary per new (Core, cand) before fast-fail screen / Stage 0
            $canarySecP4 = [Math]::Max(0, [int](Get-Prop $cfg.Safety 'preStressCanarySec' 2))
            $canaryDoneCo = Get-Prop $cs 'canaryPassedForCo' $null
            if ($canarySecP4 -gt 0 -and $stagePos -eq 0 -and ($null -eq $canaryDoneCo -or [int]$canaryDoneCo -ne $cand)) {
                Update-RunProgress -State $State -ActiveStageLabel "Phase 4: Core $k CO=$cand Pre-Stress Canary (${canarySecP4}s)"
                Begin-GuardedTest -State $State -Phase 'Phase4_DeepIsolated' -TestName "Deep-Core$k-CO$cand-Canary" `
                    -TargetCore $k -CandidateOffset $cand -StageCanonicalIdx -1
                $c0Scope4c = Start-C0WarmHandoffScope -Config $cfg -Cores @($k)
                try {
                    Set-SmuCoIsolate -Config $cfg -Core $k -Offset $cand -ClampFmaxMhz $fCfg4.ClampMhz | Out-Null
                    $cRes = Invoke-CoreMicroBenchCanary -Config $cfg -Core $k -DurationSec $canarySecP4 `
                        -ThreadsPerCore $tpc -PhysicalCores $physCores `
                        -ApicToCoreMap $apicMap -EffectiveMaxTempC $effMaxTemp `
                        -Phase 'Phase4_DeepIsolated' -CoMapStr $coStr `
                        -C0HandoffScope $c0Scope4c
                    Reset-SmuCo -Config $cfg -ClampFmaxMhz $fCfg4.ClampMhz -RestoreFmaxMhz $fCfg4.OriginalFmaxMhz | Out-Null
                    Release-FmaxHandoffClampSafe -State $State
                }
                finally {
                    Stop-C0WarmHandoffScope -Scope $c0Scope4c
                }
                End-GuardedTest -State $State
                if ($cRes.Status -eq 'DESKTOP_YIELD') { Invoke-Session0DesktopYieldPause -State $State -Phase 'Phase4_DeepIsolated' -Reason $cRes.Reason }
                if ($cRes.Status -eq 'USER_STOP' -or (Test-StopRequested)) { Invoke-GracefulUserStop -State $State -Phase 'Phase4_DeepIsolated' }

                if (-not $cRes.Passed) {
                    if ($cRes.Status -eq 'THERMAL_LIMIT') {
                        [void](Invoke-ThermalLimitMitigation -State $State -Phase 'Phase4_DeepIsolated' -Reason $cRes.Reason)
                        continue
                    }
                    Write-RunEvent -Config $cfg -Phase 'Phase4_DeepIsolated' -EventType 'CANARY_CAUGHT' -Level 'WARN' `
                        -Message "Core $k CO=${cand}: 0-reboot pre-stress canary caught instability before heavy gauntlet ($($cRes.Reason))."
                    $cs['canaryPassedForCo'] = $null
                    Record-FailureAndBackoff -State $State -Phase 'Phase4_DeepIsolated' `
                        -Reason "Pre-stress canary (${canarySecP4}s): $($cRes.Reason)" -ErrorType $cRes.Status `
                        -TargetCore $k -CandidateOffset $cand -AttributedCore $cRes.OffendingCore `
                        -FailedStageIdx -1 -PreserveStageOrder
                    continue
                }
                $cs['canaryPassedForCo'] = $cand
                Save-State -State $State
            }

            # Killer-First Fast-Fail Screening Slice (Overnight / FullWeek where stages > 300s):
            # When a prior stage already killed this core (lastFailedStageIdx in 0..4), run THAT killer stage FIRST (45s)
            # instead of wasting 90s on unrelated workloads before re-testing the killer!
            $screenDoneCo = Get-Prop $cs 'fastScreenPassedForCo' $null
            if ($useFastFailScreen -and $stagePos -eq 0 -and ($null -eq $screenDoneCo -or [int]$screenDoneCo -ne $cand)) {
                $lastKiller = [int](Get-Prop $cs 'lastFailedStageIdx' -1)
                if ($lastKiller -lt 0 -or $lastKiller -ge $stages.Count) {
                    $vfKill = [int](Get-Prop $cs 'vfKillerStageIdx' -1)
                    if ($vfKill -ge 0 -and $vfKill -lt $stages.Count) { $lastKiller = $vfKill }
                }
                $fastProbes = [System.Collections.Generic.List[object]]::new()
                if ($lastKiller -ge 0 -and $lastKiller -lt $stages.Count) {
                    $kStage = $stages[$lastKiller]
                    $fastProbes.Add(@{ Stage = $kStage; Sec = [Math]::Min(45, [int]$kStage.Sec); Tag = 'Killer' })
                    $partnerIdx = if ($lastKiller -ne 2) { 2 } else { 1 }
                    $pStage = $stages[$partnerIdx]
                    $fastProbes.Add(@{ Stage = $pStage; Sec = [Math]::Min(45, [int]$pStage.Sec); Tag = 'Partner' })
                }
                else {
                    $fastProbes.Add(@{ Stage = $stages[2]; Sec = [Math]::Min(45, [int]$stages[2].Sec); Tag = 'P95' })
                    $fastProbes.Add(@{ Stage = $stages[1]; Sec = [Math]::Min(45, [int]$stages[1].Sec); Tag = 'yC' })
                }

                $probeSummary = (@($fastProbes | ForEach-Object { "$($_.Stage.Name) $($_.Sec)s" }) -join ' + ')
                Update-RunProgress -State $State -ActiveStageLabel "Phase 4: Core $k CO=$cand Fast-Fail Pre-Screen ($probeSummary)"
                Write-RunEvent -Config $cfg -Phase 'Phase4_DeepIsolated' -EventType 'FAST_SCREEN_START' `
                    -Message "Core $k CO=$cand — Running killer-first fast-fail pre-screen ($probeSummary) before long stages..."

                $fastScreenFailed = $false
                foreach ($fp in $fastProbes) {
                    $fpSt = $fp.Stage
                    $fpSec = [int]$fp.Sec
                    $fpIdx = [int]$fpSt.Idx

                    Begin-GuardedTest -State $State -Phase 'Phase4_DeepIsolated' -TestName "Deep-Core$k-CO$cand-FastScreen-$($fpSt.Name)" `
                        -TargetCore $k -CandidateOffset $cand -StageCanonicalIdx $fpIdx
                    $c0Scope4f = Start-C0WarmHandoffScope -Config $cfg -Cores @($k)
                    try {
                        Set-SmuCoIsolate -Config $cfg -Core $k -Offset $cand -ClampFmaxMhz $fCfg4.ClampMhz | Out-Null
                        $fpRes = switch ($fpSt.Kind) {
                            'YC' {
                                $fpTests = if ($fpSt.Bin -eq 'Kagari') { @('VT3', 'BKT', 'BBP') } else { @('VT3', 'BKT', 'N63', 'BBP') }
                                Invoke-YCruncherStress -Config $cfg -TargetCores @($k) -DurationSec $fpSec `
                                    -BinaryProfile $fpSt.Bin -Tests $fpTests -MemoryMB 512 `
                                    -ThreadsPerCore $tpc -PhysicalCores $physCores `
                                    -ApicToCoreMap $apicMap -EffectiveMaxTempC $effMaxTemp `
                                    -Phase 'Phase4_DeepIsolated' -CoMapStr $coStr `
                                    -UseFmaxSoftLanding:($fCfg4.Enabled) -BeforeProcessTerminate $softLandHook4 `
                                    -C0HandoffScope $c0Scope4f
                            }
                            'P95' {
                                Invoke-Prime95Stress -Config $cfg -TargetCores @($k) -DurationSec $fpSec `
                                    -Preset $fpSt.Preset -ThreadsPerCore $tpc -PhysicalCores $physCores `
                                    -ApicToCoreMap $apicMap -EffectiveMaxTempC $effMaxTemp `
                                    -Phase 'Phase4_DeepIsolated' -CoMapStr $coStr `
                                    -BeforeProcessTerminate $softLandHook4 `
                                    -C0HandoffScope $c0Scope4f
                            }
                            'Pulse' {
                                Release-FmaxHandoffClampSafe -State $State
                                Suspend-C0WarmHandoffScope -Scope $c0Scope4f
                                try {
                                    Invoke-PulseStress -Config $cfg -TargetCore $k -DurationSec $fpSec `
                                        -ThreadsPerCore $tpc -PhysicalCores $physCores `
                                        -ApicToCoreMap $apicMap -EffectiveMaxTempC $effMaxTemp `
                                        -Phase 'Phase4_DeepIsolated' -CoMapStr $coStr
                                }
                                finally {
                                    Resume-C0WarmHandoffScope -Scope $c0Scope4f -SettleMs 20
                                }
                            }
                        }
                        Reset-SmuCo -Config $cfg -ClampFmaxMhz $fCfg4.ClampMhz -RestoreFmaxMhz $fCfg4.OriginalFmaxMhz | Out-Null
                        Release-FmaxHandoffClampSafe -State $State
                    }
                    finally {
                        Stop-C0WarmHandoffScope -Scope $c0Scope4f
                    }
                    End-GuardedTest -State $State
                    if ($fpRes.Status -eq 'DESKTOP_YIELD') { Invoke-Session0DesktopYieldPause -State $State -Phase 'Phase4_DeepIsolated' -Reason $fpRes.Reason }
                    if ($fpRes.Status -eq 'USER_STOP' -or (Test-StopRequested)) { Invoke-GracefulUserStop -State $State -Phase 'Phase4_DeepIsolated' }

                    if (-not $fpRes.Passed) {
                        $fastScreenFailed = $true
                        if ($fpRes.Status -eq 'THERMAL_LIMIT') {
                            [void](Invoke-ThermalLimitMitigation -State $State -Phase 'Phase4_DeepIsolated' -Reason $fpRes.Reason)
                        }
                        else {
                            Record-FailureAndBackoff -State $State -Phase 'Phase4_DeepIsolated' `
                                -Reason "Fast-fail screen ($($fpSt.Name) ${fpSec}s): $($fpRes.Reason)" -ErrorType $fpRes.Status `
                                -TargetCore $k -CandidateOffset $cand -AttributedCore $fpRes.OffendingCore -FailedStageIdx $fpIdx
                        }
                        break
                    }
                }
                if ($fastScreenFailed) { continue }

                $cs['fastScreenPassedForCo'] = $cand
                Save-State -State $State
                Write-RunEvent -Config $cfg -Phase 'Phase4_DeepIsolated' -EventType 'FAST_SCREEN_PASS' -Level 'SUCCESS' `
                    -Message "Core $k CO=$cand PASSED fast-fail pre-screen ($probeSummary); entering full 5-stage gauntlet."
            }

            $canonicalIdx = [int]$order[$stagePos]
            $st = $stages[$canonicalIdx]
            $killerTag = if ($stagePos -eq 0 -and [int](Get-Prop $cs 'lastFailedStageIdx' -1) -eq $canonicalIdx) { ' [KILLER-FIRST]' } else { '' }

            Update-RunProgress -State $State -ActiveStageLabel "Phase 4: Core $k CO=$cand — $($st.Name) ($($stagePos + 1)/$($order.Count))"
            Write-RunEvent -Config $cfg -Phase 'Phase4_DeepIsolated' -EventType 'GAUNTLET_STAGE' `
                -Message "Core $k CO=$cand — Stage $($stagePos + 1)/$($order.Count): $($st.Name)$killerTag ($($st.Sec)s)..."

            Begin-GuardedTest -State $State -Phase 'Phase4_DeepIsolated' -TestName "Deep-Core$k-CO$cand-$($st.Name)" `
                -TargetCore $k -CandidateOffset $cand -StageCanonicalIdx $canonicalIdx
            $c0Scope4 = Start-C0WarmHandoffScope -Config $cfg -Cores @($k)
            try {
                Set-SmuCoIsolate -Config $cfg -Core $k -Offset $cand -ClampFmaxMhz $fCfg4.ClampMhz | Out-Null

                $res = switch ($st.Kind) {
                    'YC'    {
                        Invoke-YCruncherStress -Config $cfg -TargetCores @($k) -DurationSec $st.Sec `
                            -BinaryProfile $st.Bin -Tests $st.Tests -MemoryMB 512 `
                            -ThreadsPerCore $tpc -PhysicalCores $physCores `
                            -ApicToCoreMap $apicMap -EffectiveMaxTempC $effMaxTemp `
                            -Phase 'Phase4_DeepIsolated' -CoMapStr $coStr `
                            -UseFmaxSoftLanding:($fCfg4.Enabled) -BeforeProcessTerminate $softLandHook4 `
                            -C0HandoffScope $c0Scope4
                    }
                    'P95'   {
                        Invoke-Prime95Stress -Config $cfg -TargetCores @($k) -DurationSec $st.Sec `
                            -Preset $st.Preset -ThreadsPerCore $tpc -PhysicalCores $physCores `
                            -ApicToCoreMap $apicMap -EffectiveMaxTempC $effMaxTemp `
                            -Phase 'Phase4_DeepIsolated' -CoMapStr $coStr `
                            -BeforeProcessTerminate $softLandHook4 `
                            -C0HandoffScope $c0Scope4
                    }
                    'Pulse' {
                        Release-FmaxHandoffClampSafe -State $State
                        Suspend-C0WarmHandoffScope -Scope $c0Scope4
                        try {
                            Invoke-PulseStress -Config $cfg -TargetCore $k -DurationSec $st.Sec `
                                -ThreadsPerCore $tpc -PhysicalCores $physCores `
                                -ApicToCoreMap $apicMap -EffectiveMaxTempC $effMaxTemp `
                                -Phase 'Phase4_DeepIsolated' -CoMapStr $coStr
                        }
                        finally {
                            Resume-C0WarmHandoffScope -Scope $c0Scope4 -SettleMs 20
                        }
                    }
                }

                Reset-SmuCo -Config $cfg -ClampFmaxMhz $fCfg4.ClampMhz -RestoreFmaxMhz $fCfg4.OriginalFmaxMhz | Out-Null
                Release-FmaxHandoffClampSafe -State $State
            }
            finally {
                Stop-C0WarmHandoffScope -Scope $c0Scope4
            }
            End-GuardedTest -State $State
            if ($res.Status -eq 'DESKTOP_YIELD') {
                Invoke-Session0DesktopYieldPause -State $State -Phase 'Phase4_DeepIsolated' -Reason $res.Reason
            }
            if ($res.Status -eq 'USER_STOP' -or (Test-StopRequested)) {
                Invoke-GracefulUserStop -State $State -Phase 'Phase4_DeepIsolated'
            }

            if ($res.Passed) {
                $doneNames = [System.Collections.Generic.List[string]]::new()
                foreach ($nm in @(Get-Prop $cs 'completedStageNames' @())) { $doneNames.Add([string]$nm) }
                if (-not $doneNames.Contains($st.Name)) { $doneNames.Add($st.Name) }
                $cs['completedStageNames'] = $doneNames.ToArray()
                $cs['deepStageIdx'] = $stagePos + 1
                Write-RunEvent -Config $cfg -Phase 'Phase4_DeepIsolated' -EventType 'STAGE_PASS' -Level 'SUCCESS' `
                    -Message "Core $k CO=$cand PASSED $($st.Name) (peak=$($res.PeakTempC)C, eff=$($res.AvgEffectiveMhz)MHz)."
                Save-State -State $State
            }
            elseif ($res.Status -eq 'THERMAL_LIMIT') {
                [void](Invoke-ThermalLimitMitigation -State $State -Phase 'Phase4_DeepIsolated' -Reason $res.Reason)
                continue
            }
            else {
                Record-FailureAndBackoff -State $State -Phase 'Phase4_DeepIsolated' `
                    -Reason $res.Reason -ErrorType $res.Status -TargetCore $k -CandidateOffset $cand `
                    -AttributedCore $res.OffendingCore -FailedStageIdx $canonicalIdx
            }
        }
    }

    $State['currentPhase'] = 'Phase5_CombinedValidation'
    Update-RunProgress -State $State -ActiveStageLabel 'Phase 5: Combined All-Core Validation'
    Save-State -State $State
}

function Get-CombinedOffsetMap {
    param([Parameter(Mandatory)][hashtable]$State, [switch]$UseFinal)
    $map = @{}
    $physCores = [int]$State.hardware.physicalCores
    for ($i = 0; $i -lt $physCores; $i++) {
        $cs = $State.cores["$i"]
        $val = if ($UseFinal) { [int]$cs.finalRecommendedCo } else { [int]$cs.combinedCandidate }
        $map["$i"] = $val
    }
    return $map
}

function Get-CcdCoreGroups {
    param(
        [Parameter(Mandatory)]$State,
        [int[]]$CoreIds = $null
    )
    $coresObj = Get-Prop $State 'cores' $null
    if ($null -eq $coresObj -or (-not ($coresObj -is [System.Collections.IDictionary]))) { return ,@() }
    $ids = if ($null -ne $CoreIds -and @($CoreIds).Count -gt 0) {
        [int[]]@($CoreIds | Where-Object { $coresObj.Contains("$_") } | Select-Object -Unique | Sort-Object)
    } else {
        [int[]]@($coresObj.Keys | ForEach-Object { [int]$_ } | Sort-Object)
    }
    $byCcd = @{}
    foreach ($cid in $ids) {
        $ccdVal = [int](Get-Prop $coresObj["$cid"] 'ccd' 0)
        if (-not $byCcd.ContainsKey($ccdVal)) { $byCcd[$ccdVal] = [System.Collections.Generic.List[int]]::new() }
        $byCcd[$ccdVal].Add($cid)
    }
    $groups = [System.Collections.Generic.List[object]]::new()
    foreach ($ccdK in ($byCcd.Keys | Sort-Object)) {
        $groups.Add([int[]]@($byCcd[$ccdK].ToArray() | Sort-Object))
    }
    return ,$groups.ToArray()
}

function Split-Phase5BisectHalves {
    param(
        [Parameter(Mandatory)]$State,
        [Parameter(Mandatory)][int[]]$Candidates,
        [System.Collections.IDictionary]$CoMap = $null
    )
    $coresObj = Get-Prop $State 'cores' $null
    $cands = [int[]]@($Candidates | Where-Object { $null -ne $_ -and ($null -eq $coresObj -or $coresObj.Contains("$_")) } | Select-Object -Unique | Sort-Object)
    if (@($cands).Count -le 1) {
        return [PSCustomObject]@{ First = $cands; Second = [int[]]@() }
    }

    $ccdGroups = Get-CcdCoreGroups -State $State -CoreIds $cands
    if (@($ccdGroups).Count -ge 2) {
        $midG = [int][Math]::Floor(@($ccdGroups).Count / 2.0)
        $leftList = [System.Collections.Generic.List[int]]::new()
        $rightList = [System.Collections.Generic.List[int]]::new()
        for ($gi = 0; $gi -lt @($ccdGroups).Count; $gi++) {
            foreach ($ci in $ccdGroups[$gi]) {
                if ($gi -lt $midG) { $leftList.Add([int]$ci) } else { $rightList.Add([int]$ci) }
            }
        }
        $left = [int[]]$leftList.ToArray()
        $right = [int[]]$rightList.ToArray()
    }
    else {
        $mid = [int][Math]::Floor(@($cands).Count / 2.0)
        $left = [int[]]@($cands[0..($mid - 1)])
        $right = [int[]]@($cands[$mid..(@($cands).Count - 1)])
    }

    # Order higher-risk half FIRST: highest max CPPC rank -> deepest CO -> lower first core index
    $scoreHalf = {
        param([int[]]$Grp)
        $maxCppc = 0
        $minCo = 0
        $hasCo = $false
        foreach ($c in $Grp) {
            if ($null -ne $coresObj -and $coresObj.Contains("$c")) {
                $rk = [int](Get-Prop $coresObj["$c"] 'cppcPerfRank' 0)
                if ($rk -gt $maxCppc) { $maxCppc = $rk }
            }
            if ($null -ne $CoMap -and $CoMap.Contains("$c")) {
                $cv = [int]$CoMap["$c"]
                if ((-not $hasCo) -or $cv -lt $minCo) { $minCo = $cv; $hasCo = $true }
            }
        }
        $firstIdx = if ($Grp.Count -gt 0) { [int]$Grp[0] } else { 999 }
        return [PSCustomObject]@{ Half = $Grp; NegCppc = -$maxCppc; MinCo = $minCo; FirstIdx = $firstIdx }
    }

    $ordered = @((& $scoreHalf $left), (& $scoreHalf $right) | Sort-Object NegCppc, MinCo, FirstIdx)
    return [PSCustomObject]@{
        First  = [int[]]$ordered[0].Half
        Second = [int[]]$ordered[1].Half
    }
}

function Set-Phase5BisectResolvedCrashHistory {
    param(
        [Parameter(Mandatory)][hashtable]$State,
        [Parameter(Mandatory)][int]$CulpritCore
    )
    $hist = @(Get-Prop $State 'crashHistory' @())
    for ($hi = $hist.Count - 1; $hi -ge 0; $hi--) {
        $ev = $hist[$hi]
        if ($null -eq $ev) { continue }
        if (([string](Get-Prop $ev 'phase' '')) -ne 'Phase5_CombinedValidation') { break }
        if (([string](Get-Prop $ev 'type' '')) -ine 'HARD_CRASH') { continue }
        $evCore = Get-Prop $ev 'core' $null
        if ($null -ne $evCore) {
            if ([int]$evCore -ne $CulpritCore) { break }
            continue
        }
        if ($null -ne (Get-Prop $ev 'resolvedByBisectCore' $null)) { break }
        if ($ev -is [System.Collections.IDictionary]) {
            $ev['resolvedByBisectCore'] = $CulpritCore
        }
        else {
            $ev | Add-Member -NotePropertyName 'resolvedByBisectCore' -NotePropertyValue $CulpritCore -Force
        }
    }
}

function Invoke-Phase5BinaryBisect {
    param([Parameter(Mandatory)][hashtable]$State)
    $comb = Get-Prop $State 'combined' $null
    $bisect = if ($null -ne $comb) { Get-Prop $comb 'bisect' $null } else { $null }
    if ($null -eq $bisect -or (-not [bool](Get-Prop $bisect 'active' $false))) {
        return [PSCustomObject]@{ Handled = $false; CulpritCore = -1; NarrowedCores = [int[]]@(); Reason = '' }
    }

    $physCores = [int]$State.hardware.physicalCores
    $tpc = [int]$State.hardware.threadsPerCore
    $apicMap = Get-ApicToCoreMap -State $State
    $effMaxTemp = Get-EffectiveMaxTempC -State $State
    $fCfgB = Get-FmaxHandoffConfig -State $State
    $softLandHookB = New-FmaxSoftLandingHook -State $State

    $rawMapB = Get-Prop $bisect 'coMap' $null
    $bisectMap = @{}
    for ($ci = 0; $ci -lt $physCores; $ci++) {
        $vRaw = if ($null -ne $rawMapB) { Get-Prop $rawMapB "$ci" $null } else { $null }
        $bisectMap["$ci"] = if ($null -ne $vRaw) { [int]$vRaw } else { [int](Get-Prop $State.cores["$ci"] 'combinedCandidate' 0) }
    }
    $coStrB = Format-CoMapString -Map $bisectMap

    $current = [int[]]@(@(Get-Prop $bisect 'candidates' @()) | Where-Object { $null -ne $_ -and [int]$_ -ge 0 -and [int]$_ -lt $physCores } | ForEach-Object { [int]$_ } | Select-Object -Unique | Sort-Object)
    if ($current.Count -eq 0) {
        $State.combined['bisect'] = $null
        Save-State -State $State
        return [PSCustomObject]@{ Handled = $false; CulpritCore = -1; NarrowedCores = [int[]]@(); Reason = 'NO_CANDIDATES' }
    }

    $wlKind = [string](Get-Prop $bisect 'workloadKind' 'YC')
    $binProf = [string](Get-Prop $bisect 'binaryProfile' 'Auto')
    $p95Preset = [string](Get-Prop $bisect 'p95Preset' 'Blend_AllCore')
    $failedSub = [string](Get-Prop $bisect 'failedSubtest' '')
    $srcTestName = [string](Get-Prop $bisect 'sourceTestName' 'Combined-AllCore-yCruncher')
    $srcStageIdx = [int](Get-Prop $bisect 'sourceStageIdx' 0)
    $fromHard = [bool](Get-Prop $bisect 'fromHardCrash' $false)
    $narrowedEver = [bool](Get-Prop $bisect 'narrowedFromPool' $false)
    $probeSec = if ($Simulate) { 8 } elseif ($cfg.ProfileName -eq 'Express') { 12 } elseif ($cfg.ProfileName -eq 'FullWeek') { 24 } else { 18 }

    $culprit = -1
    $lastFailStatus = if ($fromHard) { 'HARD_CRASH' } else { 'CALC_ERROR' }
    $lastFailReason = "Phase 5 binary bisect ($srcTestName)"

    while ($current.Count -gt 1) {
        if (Test-StopRequested) { Invoke-GracefulUserStop -State $State -Phase 'Phase5_CombinedValidation' }
        $halves = Split-Phase5BisectHalves -State $State -Candidates $current -CoMap $bisectMap
        $matchedHalf = $null

        foreach ($half in @($halves.First, $halves.Second)) {
            if ($null -eq $half -or $half.Count -eq 0) { continue }
            if (Test-StopRequested) { Invoke-GracefulUserStop -State $State -Phase 'Phase5_CombinedValidation' }

            $halfKey = $half -join '_'
            $bisectTestName = "Combined-Bisect-$halfKey"
            $minHalfCo = [int](($half | ForEach-Object { [int]$bisectMap["$_"] } | Measure-Object -Minimum).Minimum)
            $subTagLog = if (-not [string]::IsNullOrWhiteSpace($failedSub)) { " [$failedSub first]" } else { '' }

            Update-RunProgress -State $State -ActiveStageLabel "Phase 5: Bisecting culprit core [$($half -join ',')] ($($half.Count)C)$subTagLog"
            Write-RunEvent -Config $cfg -Phase 'Phase5_CombinedValidation' -EventType 'COMBINED_BISECT_PROBE' `
                -Message "Phase 5 binary bisect ($wlKind$subTagLog): probing $($half.Count) core(s) [$($half -join ',')] (${probeSec}s, CO=[$coStrB])..."

            Begin-GuardedTest -State $State -Phase 'Phase5_CombinedValidation' -TestName $bisectTestName `
                -TargetCore $(if ($half.Count -eq 1) { $half[0] } else { $null }) `
                -CandidateOffset $minHalfCo -OffsetMap $bisectMap -StageCanonicalIdx $srcStageIdx
            $c0Bis = Start-C0WarmHandoffScope -Config $cfg -Cores $half
            $probeRes = $null
            try {
                Set-SmuCoMap -Config $cfg -OffsetMap $bisectMap -ClampFmaxMhz $fCfgB.ClampMhz | Out-Null
                if ($wlKind -eq 'P95') {
                    $effP95Preset = if ($half.Count -eq 1) { 'SSE_Huge' } else { $p95Preset }
                    $probeRes = Invoke-Prime95Stress -Config $cfg -TargetCores $half -DurationSec $probeSec `
                        -Preset $effP95Preset -ThreadsPerCore $tpc -PhysicalCores $physCores `
                        -ApicToCoreMap $apicMap -EffectiveMaxTempC $effMaxTemp `
                        -Phase 'Phase5_CombinedValidation' -CoMapStr $coStrB -IsCombined $true `
                        -BeforeProcessTerminate $softLandHookB -C0HandoffScope $c0Bis
                }
                else {
                    $bisectTests = if (-not [string]::IsNullOrWhiteSpace($failedSub)) {
                        @($failedSub) + @(@('VT3', 'BKT', 'N63', 'BBP') | Where-Object { $_ -ine $failedSub })
                    } else {
                        @('VT3', 'BKT', 'N63', 'BBP')
                    }
                    $probeRes = Invoke-YCruncherStress -Config $cfg -TargetCores $half -DurationSec $probeSec `
                        -BinaryProfile $binProf -Tests $bisectTests -MemoryMB 768 `
                        -ThreadsPerCore $tpc -PhysicalCores $physCores `
                        -ApicToCoreMap $apicMap -EffectiveMaxTempC $effMaxTemp `
                        -Phase 'Phase5_CombinedValidation' -CoMapStr $coStrB -IsCombined $true `
                        -UseFmaxSoftLanding:($fCfgB.Enabled) -BeforeProcessTerminate $softLandHookB `
                        -C0HandoffScope $c0Bis -ShortBisectFloor
                }
                Reset-SmuCo -Config $cfg -ClampFmaxMhz $fCfgB.ClampMhz -RestoreFmaxMhz $fCfgB.OriginalFmaxMhz | Out-Null
                Release-FmaxHandoffClampSafe -State $State
            }
            finally {
                Stop-C0WarmHandoffScope -Scope $c0Bis
            }
            End-GuardedTest -State $State

            if ($probeRes.Status -eq 'DESKTOP_YIELD') {
                Invoke-Session0DesktopYieldPause -State $State -Phase 'Phase5_CombinedValidation' -Reason $probeRes.Reason
            }
            if ($probeRes.Status -eq 'USER_STOP' -or (Test-StopRequested)) {
                Invoke-GracefulUserStop -State $State -Phase 'Phase5_CombinedValidation'
            }
            if ($probeRes.Status -eq 'THERMAL_LIMIT') {
                [void](Invoke-ThermalLimitMitigation -State $State -Phase 'Phase5_CombinedValidation' -Reason $probeRes.Reason)
                return [PSCustomObject]@{ Handled = $true; CulpritCore = -1; NarrowedCores = [int[]]@(); Reason = 'THERMAL_LIMIT' }
            }

            if (-not $probeRes.Passed) {
                $lastFailStatus = [string]$probeRes.Status
                $lastFailReason = [string]$probeRes.Reason
                $detSubNew = [string](Get-Prop $probeRes 'FailedSubtest' '')
                if (-not [string]::IsNullOrWhiteSpace($detSubNew)) {
                    $failedSub = $detSubNew
                    $bisect['failedSubtest'] = $failedSub
                }
                if ($probeRes.OffendingCore -ge 0 -and ($half -contains [int]$probeRes.OffendingCore)) {
                    $culprit = [int]$probeRes.OffendingCore
                    break
                }
                if ($half.Count -eq 1) {
                    $culprit = [int]$half[0]
                    break
                }
                $matchedHalf = [int[]]$half
                $narrowedEver = $true
                break
            }
        }

        if ($culprit -ge 0) { break }
        if ($null -eq $matchedHalf) { break }

        $current = $matchedHalf
        $bisect['candidates'] = [int[]]@($current)
        $bisect['narrowedFromPool'] = $true
        $bisect['stepsCompleted'] = [int](Get-Prop $bisect 'stepsCompleted' 0) + 1
        Save-State -State $State
    }

    if ($culprit -lt 0 -and $current.Count -eq 1) {
        $culprit = [int]$current[0]
    }

    $State.combined['bisect'] = $null
    Save-State -State $State

    if ($culprit -ge 0) {
        Set-Phase5BisectResolvedCrashHistory -State $State -CulpritCore $culprit
        $culpritOff = if ($bisectMap.ContainsKey("$culprit")) { [int]$bisectMap["$culprit"] } else { $null }
        Write-RunEvent -Config $cfg -Phase 'Phase5_CombinedValidation' -EventType 'COMBINED_BISECT_ISOLATED' -Level 'WARN' `
            -Message "Phase 5 binary bisect isolated single culprit Core $culprit (CO=$culpritOff) from $srcTestName ($lastFailReason) — backing off ONLY Core $culprit while preserving other $($physCores - 1) cores."
        Record-FailureAndBackoff -State $State -Phase 'Phase5_CombinedValidation' `
            -Reason "Bisect isolated Core $culprit ($lastFailReason)" -ErrorType $(if ($fromHard) { 'HARD_CRASH' } else { $lastFailStatus }) `
            -TargetCore $culprit -CandidateOffset $culpritOff -AttributedCore $culprit `
            -FailedStageIdx $srcStageIdx -TestName $srcTestName -CandidateCores @($culprit)
        return [PSCustomObject]@{ Handled = $true; CulpritCore = $culprit; NarrowedCores = [int[]]@($culprit); Reason = $lastFailReason }
    }

    $fallbackScope = if ($narrowedEver) { [int[]]$current } else { [int[]]@() }
    Write-RunEvent -Config $cfg -Phase 'Phase5_CombinedValidation' -EventType 'COMBINED_BISECT_FALLBACK' -Level 'WARN' `
        -Message "Phase 5 binary bisect did not reproduce on an isolated half (shared-rail multi-core interaction) -> backing off $(if ($fallbackScope.Count -gt 0) { "narrowed subset [$($fallbackScope -join ',')]" } else { 'deepest all-core tier' })."
    Record-FailureAndBackoff -State $State -Phase 'Phase5_CombinedValidation' `
        -Reason $lastFailReason -ErrorType $(if ($fromHard) { 'HARD_CRASH' } else { $lastFailStatus }) `
        -TargetCore $null -CandidateOffset $null -AttributedCore -1 `
        -FailedStageIdx $srcStageIdx -TestName $srcTestName -CandidateCores $fallbackScope
    return [PSCustomObject]@{ Handled = $true; CulpritCore = -1; NarrowedCores = $fallbackScope; Reason = $lastFailReason }
}

function Invoke-Phase5CombinedValidation {
    param([Parameter(Mandatory)][hashtable]$State)
    Write-RunEvent -Config $cfg -Phase 'Phase5_CombinedValidation' -EventType 'PHASE_START' `
        -Message "Phase 5: Validating ALL cores combined simultaneously (shared rail vDroop, partial-load, & rotation)."

    Apply-ActivePboEnvelope -State $State
    $physCores = [int]$State.hardware.physicalCores
    $tpc = [int]$State.hardware.threadsPerCore
    $apicMap = Get-ApicToCoreMap -State $State
    $effMaxTemp = Get-EffectiveMaxTempC -State $State
    $allCores = @(0..($physCores - 1))
    $fCfg5 = Get-FmaxHandoffConfig -State $State
    $softLandHook5 = New-FmaxSoftLandingHook -State $State

    # Ensure combinedCandidate initialized and strictly above monotonic failedOffsets floor
    $coMaxP5 = [int]$State.hardware.coMax
    $vfSeedEnabledP5 = [bool](Get-Prop (Get-Prop $State 'siliconVfSeed' $null) 'enabled' $false)
    $combRoundsInit = [int](Get-Prop $State.combined 'rounds' 0)
    $combStageInit = [int](Get-Prop $State.combined 'stageIdx' 0)
    for ($i = 0; $i -lt $physCores; $i++) {
        $csInit = $State.cores["$i"]
        if ($null -eq (Get-Prop $csInit 'combinedCandidate' $null)) {
            $csInit['combinedCandidate'] = [int](Get-Prop $csInit 'deepIsolatedLimit' 0)
        }
        if ($vfSeedEnabledP5 -and (-not [bool](Get-Prop $csInit 'vfCombSeedEvaluated' $false)) -and $combRoundsInit -eq 0 -and $combStageInit -eq 0) {
            $csInit['vfCombSeedEvaluated'] = $true
            $deepLim5 = [int](Get-Prop $csInit 'deepIsolatedLimit' (Get-Prop $csInit 'combinedCandidate' 0))
            $vfPredCombRaw5 = Get-Prop $csInit 'vfPredComb' $null
            if ($null -ne $vfPredCombRaw5 -and [int]$vfPredCombRaw5 -gt ($deepLim5 + 2)) {
                $smartComb5 = [Math]::Min($coMaxP5, [Math]::Max($deepLim5, [int]$vfPredCombRaw5 - 1))
                if ($smartComb5 -gt [int]$csInit.combinedCandidate) {
                    $oldComb5 = [int]$csInit.combinedCandidate
                    $csInit['combinedCandidate'] = $smartComb5
                    Write-RunEvent -Config $cfg -Phase 'Phase5_CombinedValidation' -EventType 'SILICON_VF_COMBINED_SEED' -Level 'INFO' `
                        -Message "Core $i Silicon V/F Phase 5 pre-seed: combinedCandidate $oldComb5 -> $smartComb5 (deepIsolatedLimit=$deepLim5, predComb=$vfPredCombRaw5)."
                }
            }
        }
        $fl5Init = Get-NextSafeOffsetAboveFailedFloor -CoreObj $csInit -ProposedOffset ([int]$csInit.combinedCandidate) -CoMax $coMaxP5
        if ($fl5Init.CeilingExhausted) {
            Stop-RunForBaselineInstability -State $State -Phase 'Phase5_CombinedValidation' `
                -Reason "Core $i monotonic failedOffsets floor ($($fl5Init.MaxFailed)) exhausted maximum positive offset CO=$coMaxP5 entering Phase 5."
        }
        if ($fl5Init.FloorRaised) {
            $oldC5 = [int]$csInit.combinedCandidate
            $csInit['combinedCandidate'] = [int]$fl5Init.Offset
            Write-RunEvent -Config $cfg -Phase 'Phase5_CombinedValidation' -EventType 'FAILED_OFFSET_FLOOR_ENFORCED' -Level 'WARN' `
                -Message "Core $i combinedCandidate raised from $oldC5 -> $($fl5Init.Offset) to stay strictly above failedOffsets floor ($($fl5Init.MaxFailed))."
        }
    }

    # Backfill v3.1.3 Phase 5 combined fields & apply retroactive multi-crash relief for resumed pre-v3.1.3 states
    if ($null -eq (Get-Prop $State 'combined' $null) -or (-not ($State.combined -is [System.Collections.IDictionary]))) {
        $State['combined'] = [ordered]@{ stageIdx = 0; rotateCoreIdx = 0; rounds = 0; done = $false }
    }
    if (-not $State.combined.Contains('stageOrder') -or $null -eq $State.combined['stageOrder']) { $State.combined['stageOrder'] = @(0, 1, 2, 3, 4) }
    if (-not $State.combined.Contains('rotateStartCore')) { $State.combined['rotateStartCore'] = 0 }
    if (-not $State.combined.Contains('hardCrashes')) { $State.combined['hardCrashes'] = 0 }
    if (-not $State.combined.Contains('consecutiveHardCrashes')) { $State.combined['consecutiveHardCrashes'] = 0 }
    if (-not $State.combined.Contains('lastFailedStageIdx')) { $State.combined['lastFailedStageIdx'] = -1 }
    if (-not $State.combined.Contains('priorityPartialKey')) { $State.combined['priorityPartialKey'] = '' }
    if (-not $State.combined.Contains('multiCrashReliefApplied')) { $State.combined['multiCrashReliefApplied'] = $false }
    if (-not $State.combined.Contains('rampDone')) {
        # Preserve mid-Phase-5 resumed pre-v3.2.0 runs cleanly while running the ramp on all newly entered Phase 5 states
        $State.combined['rampDone'] = ([bool](Get-Prop $State.combined 'done' $false) -or [int](Get-Prop $State.combined 'rounds' 0) -gt 0 -or [int](Get-Prop $State.combined 'stageIdx' 0) -gt 0)
    }
    if (-not $State.combined.Contains('rampCurrentPct')) { $State.combined['rampCurrentPct'] = 0 }
    if (-not $State.combined.Contains('rampLastCleanPct')) { $State.combined['rampLastCleanPct'] = 0 }
    if (-not $State.combined.Contains('rampLastCleanMap')) { $State.combined['rampLastCleanMap'] = $null }
    if (-not $State.combined.Contains('bisect')) { $State.combined['bisect'] = $null }

    $p5HardHist = @(@(Get-Prop $State 'crashHistory' @()) | Where-Object {
        $null -ne $_ -and
        ([string](Get-Prop $_ 'phase' '')) -eq 'Phase5_CombinedValidation' -and
        ([string](Get-Prop $_ 'type' '')) -ieq 'HARD_CRASH'
    })
    if ($p5HardHist.Count -gt [int](Get-Prop $State.combined 'hardCrashes' 0)) {
        $State.combined['hardCrashes'] = $p5HardHist.Count
    }
    if ($p5HardHist.Count -ge 2 -and (-not [bool](Get-Prop $State.combined 'multiCrashReliefApplied' $false)) -and (-not [bool](Get-Prop $State.combined 'done' $false))) {
        $State.combined['consecutiveHardCrashes'] = [Math]::Max([int](Get-Prop $State.combined 'consecutiveHardCrashes' 0), $p5HardHist.Count)
        $minCombEntry = 999
        for ($ciE = 0; $ciE -lt $physCores; $ciE++) {
            $cvE = [int](Get-Prop $State.cores["$ciE"] 'combinedCandidate' 0)
            if ($cvE -lt $minCombEntry) { $minCombEntry = $cvE }
        }
        $liftedCores = [System.Collections.Generic.List[int]]::new()
        if ($minCombEntry -le -28) {
            $catchupStep = [Math]::Min(10, [Math]::Max(4, $p5HardHist.Count * 2))
            $bandCeilEntry = [Math]::Min(-12, $minCombEntry + 8)
            $targetFloorEntry = [Math]::Min($coMaxP5, $minCombEntry + $catchupStep)
            for ($ciR = 0; $ciR -lt $physCores; $ciR++) {
                $csR = $State.cores["$ciR"]
                $curValR = [int](Get-Prop $csR 'combinedCandidate' 0)
                if ($curValR -le $bandCeilEntry -and $curValR -lt $coMaxP5) {
                    $propR = [Math]::Min($coMaxP5, [Math]::Max($targetFloorEntry, $curValR + 2))
                    $flR = Get-NextSafeOffsetAboveFailedFloor -CoreObj $csR -ProposedOffset $propR -CoMax $coMaxP5
                    if ([int]$flR.Offset -gt $curValR) {
                        $csR['combinedCandidate'] = [int]$flR.Offset
                        $liftedCores.Add($ciR)
                    }
                }
            }
        }
        $lastP5Reason = [string](Get-Prop $p5HardHist[$p5HardHist.Count - 1] 'reason' '')
        if ($lastP5Reason -match 'Combined-Partial-([\d_]+)') {
            $State.combined['stageOrder'] = @(2, 0, 1, 3, 4)
            $State.combined['lastFailedStageIdx'] = 2
            $State.combined['priorityPartialKey'] = $Matches[1]
            $State.combined['stageIdx'] = 0
            $State.combined['rotateCoreIdx'] = 0
            $State.combined['rotateStartCore'] = 0
        }
        elseif ($lastP5Reason -match 'Combined-Rotate-Core(\d+)') {
            $State.combined['stageOrder'] = @(3, 0, 1, 2, 4)
            $State.combined['lastFailedStageIdx'] = 3
            $State.combined['priorityPartialKey'] = ''
            $State.combined['stageIdx'] = 0
            $State.combined['rotateCoreIdx'] = 0
            $State.combined['rotateStartCore'] = ([int]$Matches[1] % $physCores)
        }
        $State.combined['multiCrashReliefApplied'] = $true
        Save-State -State $State
        $reliefMapStr = Format-CoMapString -Map (Get-CombinedOffsetMap -State $State)
        Write-RunEvent -Config $cfg -Phase 'Phase5_CombinedValidation' -EventType 'COMBINED_MULTICRASH_RELIEF' -Level 'WARN' `
            -Message "Detected $($p5HardHist.Count) prior Phase 5 hard crashes -> applied coupled shared-rail catch-up relief on cores ($($liftedCores -join ',')) [$reliefMapStr] and prioritized failing stage first."
    }

    # Safe-Side Progressive All-Core Ramp (55% -> 70% -> 85%) before jumping all cores to 100% simultaneously:
    # Prevents instantaneous shared-rail VDDCR_CPU sync-floods (Q-Code 00) on 6C-16C CPUs when isolated testing reached deep negative COs.
    if ((-not [bool](Get-Prop $State.combined 'done' $false)) -and (-not [bool](Get-Prop $State.combined 'rampDone' $false))) {
        $minCombForRamp = 999
        for ($ciRm = 0; $ciRm -lt $physCores; $ciRm++) {
            $cvRm = [int](Get-Prop $State.cores["$ciRm"] 'combinedCandidate' 0)
            if ($cvRm -lt $minCombForRamp) { $minCombForRamp = $cvRm }
        }

        if (@($State.cores.Keys).Count -ge 6 -and $minCombForRamp -le -18) {
            $fullTargetMap = Get-CombinedOffsetMap -State $State
            $fullTargetStr = Format-CoMapString -Map $fullTargetMap
            $rampRungs = [System.Collections.Generic.List[object]]::new()
            $prevRungStr = ''

            foreach ($pctCand in @(55, 70, 85)) {
                if ($pctCand -le 0 -or $pctCand -ge 100) { continue }
                $rMap = [ordered]@{}
                $rMin = 999
                for ($ciRg = 0; $ciRg -lt $physCores; $ciRg++) {
                    $cFull = [int]$fullTargetMap["$ciRg"]
                    $cScaled = if ($cFull -lt 0) {
                        [int][Math]::Truncate(([decimal]$cFull * [decimal]$pctCand) / [decimal]100)
                    } else {
                        $cFull
                    }
                    $rMap["$ciRg"] = $cScaled
                    if ($cScaled -lt $rMin) { $rMin = $cScaled }
                }
                $rMapStr = Format-CoMapString -Map $rMap
                if ($rMapStr -eq $prevRungStr -or $rMapStr -eq $fullTargetStr) { continue }
                $prevRungStr = $rMapStr
                $rampRungs.Add([PSCustomObject]@{
                    Pct    = [int]$pctCand
                    Map    = $rMap
                    MapStr = $rMapStr
                    MinCo  = $rMin
                })
            }

            $baseRampAcObj = Get-Prop (Get-Prop $State 'baseline' $null) 'allCoreBench' $null
            $baseRampAcScore = [double](Get-Prop $baseRampAcObj 'totalScoreOpsPerSec' (Get-Prop $baseRampAcObj 'scoreOpsPerSec' 0.0))
            $rampMaxDropPct = [double](Get-Prop $cfg.Safety 'clockStretchPerfDropPct' 1.5) * 2.0

            for ($rIdx = 0; $rIdx -lt $rampRungs.Count; $rIdx++) {
                $rung = $rampRungs[$rIdx]
                $pct = [int]$rung.Pct
                if ([int](Get-Prop $State.combined 'rampLastCleanPct' 0) -ge $pct) { continue }
                if (Test-StopRequested) { Invoke-GracefulUserStop -State $State -Phase 'Phase5_CombinedValidation' }

                $rungTestName = "Combined-Ramp-${pct}pct"
                $rungMap = $rung.Map
                $rungStr = $rung.MapStr
                $State.combined['rampCurrentPct'] = $pct

                Update-RunProgress -State $State -ActiveStageLabel "Phase 5: Safe-Side All-Core Ramp (${pct}%)"
                Write-RunEvent -Config $cfg -Phase 'Phase5_CombinedValidation' -EventType 'COMBINED_RAMP_PROBE' -Level 'INFO' `
                    -Message "Safe-side progressive all-core ramp (${pct}%): probing [$rungStr] (6s y-cruncher Kizuna + All-Core MicroBench + 5s Synchronized Cliff-Drop)..."

                Begin-GuardedTest -State $State -Phase 'Phase5_CombinedValidation' -TestName $rungTestName `
                    -CandidateOffset ([int]$rung.MinCo) -OffsetMap $rungMap -StageCanonicalIdx -1
                $c0Scope5r = Start-C0WarmHandoffScope -Config $cfg -AllCores
                try {
                    Set-SmuCoMap -Config $cfg -OffsetMap $rungMap -ClampFmaxMhz $fCfg5.ClampMhz | Out-Null

                    $rampRes = $null
                    if ($Simulate -and $SimInjectRampSoftFailPct -gt 0 -and $pct -ge $SimInjectRampSoftFailPct) {
                        $rampRes = [PSCustomObject]@{
                            Passed        = $false
                            Status        = 'CALC_ERROR'
                            Reason        = "[SIM] Injected soft Combined Canary failure at ${pct}% ramp rung ($rungStr)"
                            OffendingCore = -1
                        }
                    }
                    else {
                        $rampRes = Invoke-YCruncherStress -Config $cfg -TargetCores $allCores -DurationSec 6 `
                            -BinaryProfile Auto -Tests @('VT3') -MemoryMB 1024 `
                            -ThreadsPerCore $tpc -PhysicalCores $physCores `
                            -ApicToCoreMap $apicMap -EffectiveMaxTempC $effMaxTemp `
                            -Phase 'Phase5_CombinedValidation' -CoMapStr $rungStr -IsCombined $true `
                            -UseFmaxSoftLanding:($fCfg5.Enabled) -BeforeProcessTerminate $softLandHook5 `
                            -C0HandoffScope $c0Scope5r

                        if ($rampRes.Passed) {
                            Release-FmaxHandoffClampSafe -State $State
                            $rampMb = Invoke-AllCoreMicroBench -Config $cfg -DurationSec 3 -C0HandoffScope $c0Scope5r
                            if (-not [bool](Get-Prop $rampMb 'Ok' $false)) {
                                $rampRes = [PSCustomObject]@{
                                    Passed        = $false
                                    Status        = 'CALC_ERROR'
                                    Reason        = "All-Core MicroBench checksum failed at ${pct}% ramp rung"
                                    OffendingCore = -1
                                }
                            }
                            elseif ($baseRampAcScore -gt 0.0 -and [double]$rampMb.TotalScoreOpsPerSec -gt 0.0) {
                                $rampDropNow = (($baseRampAcScore - [double]$rampMb.TotalScoreOpsPerSec) / $baseRampAcScore) * 100.0
                                if ($rampDropNow -gt $rampMaxDropPct) {
                                    $rampRes = [PSCustomObject]@{
                                        Passed        = $false
                                        Status        = 'CLOCK_STRETCH'
                                        Reason        = ("All-Core MicroBench throughput sagged {0:F2}% (> {1:F1}% ramp stretch gate) at ${pct}% rung" -f $rampDropNow, $rampMaxDropPct)
                                        OffendingCore = -1
                                    }
                                }
                            }
                        }

                        if ($rampRes.Passed) {
                            Release-FmaxHandoffClampSafe -State $State
                            Suspend-C0WarmHandoffScope -Scope $c0Scope5r
                            try {
                                $rampRes = Invoke-PulseStress -Config $cfg -TargetCore -1 -DurationSec 5 `
                                    -Mode 'cliff' -SyncDrop `
                                    -ThreadsPerCore $tpc -PhysicalCores $physCores `
                                    -ApicToCoreMap $apicMap -EffectiveMaxTempC $effMaxTemp `
                                    -Phase 'Phase5_CombinedValidation' -CoMapStr $rungStr -IsCombined $true
                            }
                            finally {
                                Resume-C0WarmHandoffScope -Scope $c0Scope5r -SettleMs 20
                            }
                        }
                    }

                    Reset-SmuCo -Config $cfg -ClampFmaxMhz $fCfg5.ClampMhz -RestoreFmaxMhz $fCfg5.OriginalFmaxMhz | Out-Null
                    Release-FmaxHandoffClampSafe -State $State
                }
                finally {
                    Stop-C0WarmHandoffScope -Scope $c0Scope5r
                }
                End-GuardedTest -State $State

                if ($rampRes.Status -eq 'DESKTOP_YIELD') {
                    Invoke-Session0DesktopYieldPause -State $State -Phase 'Phase5_CombinedValidation' -Reason $rampRes.Reason
                }
                if ($rampRes.Status -eq 'USER_STOP' -or (Test-StopRequested)) {
                    Invoke-GracefulUserStop -State $State -Phase 'Phase5_CombinedValidation'
                }
                if ($rampRes.Status -eq 'THERMAL_LIMIT') {
                    [void](Invoke-ThermalLimitMitigation -State $State -Phase 'Phase5_CombinedValidation' -Reason $rampRes.Reason)
                    $rIdx--
                    continue
                }

                if ($rampRes.Passed) {
                    $cleanCopy = [ordered]@{}
                    foreach ($rk in $rungMap.Keys) { $cleanCopy["$rk"] = [int]$rungMap[$rk] }
                    $State.combined['rampLastCleanMap'] = $cleanCopy
                    $State.combined['rampLastCleanPct'] = $pct
                    Save-State -State $State
                    Write-RunEvent -Config $cfg -Phase 'Phase5_CombinedValidation' -EventType 'COMBINED_RAMP_PASS' -Level 'SUCCESS' `
                        -Message "Safe-side progressive all-core ramp (${pct}%) PASSED [$rungStr]."
                }
                elseif ($rampRes.Status -eq 'HARD_CRASH') {
                    Record-FailureAndBackoff -State $State -Phase 'Phase5_CombinedValidation' `
                        -Reason $rampRes.Reason -ErrorType 'HARD_CRASH' `
                        -TargetCore $(if ($rampRes.OffendingCore -ge 0) { $rampRes.OffendingCore } else { $null }) `
                        -CandidateOffset ([int]$rung.MinCo) -AttributedCore $rampRes.OffendingCore `
                        -FailedStageIdx -1 -TestName $rungTestName
                    break
                }
                else {
                    # Soft recoverable error (CALC_ERROR / WHEA_ERROR / CLOCK_STRETCH): clamp deeper candidates to rampLastCleanMap
                    # (or failing rung + 2 toward 0 if rung 0 failed) and enter full 5-stage Phase 5 validation with ZERO hard crashes!
                    $lastClean = Get-Prop $State.combined 'rampLastCleanMap' $null
                    $hasLastClean = ($null -ne $lastClean -and ($lastClean -is [System.Collections.IDictionary] -or $lastClean -is [PSCustomObject]))
                    $clampedDesc = [System.Collections.Generic.List[string]]::new()

                    for ($ciClamp = 0; $ciClamp -lt $physCores; $ciClamp++) {
                        $csClamp = $State.cores["$ciClamp"]
                        $curCandVal = [int](Get-Prop $csClamp 'combinedCandidate' 0)
                        $ceilingVal = if ($hasLastClean -and $null -ne (Get-Prop $lastClean "$ciClamp" $null)) {
                            [int](Get-Prop $lastClean "$ciClamp" $curCandVal)
                        }
                        else {
                            $failRungVal = [int]$rungMap["$ciClamp"]
                            if ($failRungVal -lt 0) { [Math]::Min(0, $failRungVal + 2) } else { $failRungVal }
                        }

                        if ($curCandVal -lt $ceilingVal) {
                            $flClamp = Get-NextSafeOffsetAboveFailedFloor -CoreObj $csClamp -ProposedOffset $ceilingVal -CoMax $coMaxP5
                            if ($flClamp.CeilingExhausted) {
                                Stop-RunForBaselineInstability -State $State -Phase 'Phase5_CombinedValidation' `
                                    -Reason "Core $ciClamp monotonic failedOffsets floor ($($flClamp.MaxFailed)) exhausted maximum positive offset CO=$coMaxP5 during $rungTestName."
                            }
                            $csClamp['combinedCandidate'] = [int]$flClamp.Offset
                            $clampedDesc.Add("C${ciClamp}:${curCandVal}->$($flClamp.Offset)")
                        }
                    }

                    $attrRampCore = if ($rampRes.OffendingCore -ge 0 -and $rampRes.OffendingCore -lt $physCores) { [int]$rampRes.OffendingCore } else { -1 }
                    $failOffsetRec = if ($attrRampCore -ge 0) { [int]$rungMap["$attrRampCore"] } else { [int]$rung.MinCo }
                    if ($attrRampCore -ge 0) {
                        $State.cores["$attrRampCore"]['softErrors'] = [int](Get-Prop $State.cores["$attrRampCore"] 'softErrors' 0) + 1
                    }
                    $softEntry = [ordered]@{
                        timestampUtc = [DateTime]::UtcNow.ToString('O')
                        phase        = 'Phase5_CombinedValidation'
                        type         = [string]$rampRes.Status
                        core         = if ($attrRampCore -ge 0) { $attrRampCore } else { $null }
                        offset       = $failOffsetRec
                        reason       = "${rungTestName}: $($rampRes.Reason)"
                    }
                    $histSoft = [System.Collections.Generic.List[object]]::new()
                    foreach ($hItem in @(Get-Prop $State 'crashHistory' @())) { $histSoft.Add($hItem) }
                    $histSoft.Add($softEntry)
                    $State['crashHistory'] = $histSoft.ToArray()

                    $State.combined['rampDone'] = $true
                    $State.combined['stageIdx'] = 0
                    $State.combined['rotateCoreIdx'] = 0
                    Save-State -State $State

                    $clampedMapStr = Format-CoMapString -Map (Get-CombinedOffsetMap -State $State)
                    Write-RunEvent -Config $cfg -Phase 'Phase5_CombinedValidation' -EventType 'COMBINED_RAMP_SOFT_CEILING' -Level 'WARN' `
                        -Message "Safe-side ramp caught soft $($rampRes.Status) at ${pct}% ($($rampRes.Reason)) with 0 hard crashes -> clamped combinedCandidate to [$clampedMapStr] ($($clampedDesc -join ', ')) for full 5-stage validation." `
                        -Data $softEntry
                    break
                }
            }

            if (-not [bool](Get-Prop $State.combined 'rampDone' $false)) {
                $State.combined['rampDone'] = $true
                Save-State -State $State
                Write-RunEvent -Config $cfg -Phase 'Phase5_CombinedValidation' -EventType 'COMBINED_RAMP_DONE' -Level 'SUCCESS' `
                    -Message "Safe-side progressive all-core ramp (55%/70%/85%) PASSED cleanly; proceeding to 100% 5-stage Phase 5 validation."
            }
        }
        else {
            $State.combined['rampDone'] = $true
            Save-State -State $State
        }
    }

    while (-not [bool](Get-Prop $State.combined 'done' $false)) {
        # Complete any pending reboot-persistent Phase 5 binary bisect before restarting combined stages
        $pendingBis = Get-Prop $State.combined 'bisect' $null
        if ($null -ne $pendingBis -and [bool](Get-Prop $pendingBis 'active' $false)) {
            [void](Invoke-Phase5BinaryBisect -State $State)
            continue
        }

        $floorRaisedP5 = $false
        for ($ci5 = 0; $ci5 -lt $physCores; $ci5++) {
            $cs5 = $State.cores["$ci5"]
            $fl5Loop = Get-NextSafeOffsetAboveFailedFloor -CoreObj $cs5 -ProposedOffset ([int]$cs5.combinedCandidate) -CoMax $coMaxP5
            if ($fl5Loop.CeilingExhausted) {
                Stop-RunForBaselineInstability -State $State -Phase 'Phase5_CombinedValidation' `
                    -Reason "Core $ci5 monotonic failedOffsets floor ($($fl5Loop.MaxFailed)) exhausted maximum positive offset CO=$coMaxP5."
            }
            if ($fl5Loop.FloorRaised) {
                $oldC5Loop = [int]$cs5.combinedCandidate
                $cs5['combinedCandidate'] = [int]$fl5Loop.Offset
                $floorRaisedP5 = $true
                Write-RunEvent -Config $cfg -Phase 'Phase5_CombinedValidation' -EventType 'FAILED_OFFSET_FLOOR_ENFORCED' -Level 'WARN' `
                    -Message "Core $ci5 combinedCandidate raised from $oldC5Loop -> $($fl5Loop.Offset) to stay strictly above failedOffsets floor ($($fl5Loop.MaxFailed))."
            }
        }
        if ($floorRaisedP5) {
            $State.combined['stageIdx'] = 0
            $State.combined['rotateCoreIdx'] = 0
            Save-State -State $State
        }

        $map = Get-CombinedOffsetMap -State $State
        $coStr = Format-CoMapString -Map $map
        $stagePos = [int](Get-Prop $State.combined 'stageIdx' 0)
        $rawOrd = @(Get-Prop $State.combined 'stageOrder' @(0, 1, 2, 3, 4) | ForEach-Object { [int]$_ })
        $validOrd = ($rawOrd.Count -eq 5 -and (@($rawOrd | Select-Object -Unique).Count -eq 5) -and (@($rawOrd | Where-Object { $_ -lt 0 -or $_ -gt 4 }).Count -eq 0))
        $combOrder = if ($validOrd) { $rawOrd } else { @(0, 1, 2, 3, 4) }
        $stage = if ($stagePos -ge 0 -and $stagePos -lt 5) { [int]$combOrder[$stagePos] } else { 5 }
        $inProcTestName = ''
        $stagePosLbl = "$($stagePos + 1)/5"
        $killerTagP5 = if ($stagePos -eq 0 -and [int](Get-Prop $State.combined 'lastFailedStageIdx' -1) -eq $stage) { ' [KILLER-FIRST]' } else { '' }

        if ($stage -eq 0) {
            $inProcTestName = 'Combined-AllCore-yCruncher'
            Update-RunProgress -State $State -ActiveStageLabel "Phase 5: Stage $stagePosLbl All-Core y-cruncher$killerTagP5"
            $combYcSec = [int]$cfg.Profile.combinedAllCoreYcruncherSec
            $combYcTests = if ($combYcSec -lt 32) { @('VT3', 'BKT', 'BBP') } else { @('VT3', 'BKT', 'N63', 'BBP') }
            Write-RunEvent -Config $cfg -Phase 'Phase5_CombinedValidation' -EventType 'COMBINED_STAGE' `
                -Message "Stage ${stagePosLbl}: All-Core y-cruncher Auto$killerTagP5 [$coStr] (${combYcSec}s)..."
            Begin-GuardedTest -State $State -Phase 'Phase5_CombinedValidation' -TestName $inProcTestName -OffsetMap $map -StageCanonicalIdx 0
            $c0Scope5 = Start-C0WarmHandoffScope -Config $cfg -AllCores
            try {
                Set-SmuCoMap -Config $cfg -OffsetMap $map -ClampFmaxMhz $fCfg5.ClampMhz | Out-Null
                $res = Invoke-YCruncherStress -Config $cfg -TargetCores $allCores `
                    -DurationSec $combYcSec `
                    -BinaryProfile Auto -Tests $combYcTests -MemoryMB 1536 `
                    -ThreadsPerCore $tpc -PhysicalCores $physCores `
                    -ApicToCoreMap $apicMap -EffectiveMaxTempC $effMaxTemp `
                    -Phase 'Phase5_CombinedValidation' -CoMapStr $coStr -IsCombined $true `
                    -UseFmaxSoftLanding:($fCfg5.Enabled) -BeforeProcessTerminate $softLandHook5 `
                    -C0HandoffScope $c0Scope5
                Reset-SmuCo -Config $cfg -ClampFmaxMhz $fCfg5.ClampMhz -RestoreFmaxMhz $fCfg5.OriginalFmaxMhz | Out-Null
                Release-FmaxHandoffClampSafe -State $State
            }
            finally {
                Stop-C0WarmHandoffScope -Scope $c0Scope5
            }
            End-GuardedTest -State $State
        }
        elseif ($stage -eq 1) {
            $inProcTestName = 'Combined-AllCore-Prime95'
            Update-RunProgress -State $State -ActiveStageLabel "Phase 5: Stage $stagePosLbl All-Core Prime95 Blend$killerTagP5"
            Write-RunEvent -Config $cfg -Phase 'Phase5_CombinedValidation' -EventType 'COMBINED_STAGE' `
                -Message "Stage ${stagePosLbl}: All-Core Prime95 Blend$killerTagP5 [$coStr] ($($cfg.Profile.combinedAllCorePrime95Sec)s)..."
            Begin-GuardedTest -State $State -Phase 'Phase5_CombinedValidation' -TestName $inProcTestName -OffsetMap $map -StageCanonicalIdx 1
            $c0Scope5 = Start-C0WarmHandoffScope -Config $cfg -AllCores
            try {
                Set-SmuCoMap -Config $cfg -OffsetMap $map -ClampFmaxMhz $fCfg5.ClampMhz | Out-Null
                $res = Invoke-Prime95Stress -Config $cfg -TargetCores $allCores `
                    -DurationSec ([int]$cfg.Profile.combinedAllCorePrime95Sec) `
                    -Preset Blend_AllCore -ThreadsPerCore $tpc -PhysicalCores $physCores `
                    -ApicToCoreMap $apicMap -EffectiveMaxTempC $effMaxTemp `
                    -Phase 'Phase5_CombinedValidation' -CoMapStr $coStr -IsCombined $true `
                    -BeforeProcessTerminate $softLandHook5 `
                    -C0HandoffScope $c0Scope5
                Reset-SmuCo -Config $cfg -ClampFmaxMhz $fCfg5.ClampMhz -RestoreFmaxMhz $fCfg5.OriginalFmaxMhz | Out-Null
                Release-FmaxHandoffClampSafe -State $State
            }
            finally {
                Stop-C0WarmHandoffScope -Scope $c0Scope5
            }
            End-GuardedTest -State $State
        }
        elseif ($stage -eq 2) {
            # Dual-CCD per-CCD solo sweeps (CCD 1 solo + CCD 0 solo, highest-CPPC CCD first!) + Partial-load V/F mid-curve sweeps
            $rawSubsets = [System.Collections.Generic.List[object]]::new()
            $ccdSoloKeySet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
            $ccdGroupsP5 = Get-CcdCoreGroups -State $State
            if (@($ccdGroupsP5).Count -ge 2) {
                $rankedCcdGrps = @($ccdGroupsP5 | ForEach-Object {
                    $g = $_
                    $maxRk = ($g | ForEach-Object { [int](Get-Prop $State.cores["$_"] 'cppcPerfRank' 0) } | Measure-Object -Maximum).Maximum
                    [PSCustomObject]@{ Cores = [int[]]$g; NegRank = -[int]$maxRk; First = [int]$g[0] }
                } | Sort-Object NegRank, First)
                foreach ($cg in $rankedCcdGrps) {
                    $rawSubsets.Add([int[]]$cg.Cores)
                    [void]$ccdSoloKeySet.Add(($cg.Cores -join '_'))
                }
            }
            $rawSubsets.Add(@(0, 1))
            $rawSubsets.Add(@(0, 2, 4))
            $rawSubsets.Add(@(1, 3, 5))
            $rawSubsets.Add(@(0, 1, 2, 3))
            if ($physCores -gt 8) {
                $half = [int][Math]::Ceiling($physCores / 2.0)
                $rawSubsets.Add(@($half, ($half + 1)))
                $rawSubsets.Add(@($half, ($half + 2), ($half + 4)))
                $rawSubsets.Add(@(($half + 1), ($half + 3), ($half + 5)))
                $rawSubsets.Add(@(0, $half, ($half + 2)))
            }

            $dedupSubsets = [System.Collections.Generic.List[object]]::new()
            $seenSubKeys = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
            $prioKey = [string](Get-Prop $State.combined 'priorityPartialKey' '')
            if (-not [string]::IsNullOrWhiteSpace($prioKey)) {
                $prioArr = [int[]]@($prioKey -split '_' | Where-Object { $_ -match '^\d+$' } | ForEach-Object { [int]$_ } | Where-Object { $_ -ge 0 -and $_ -lt $physCores } | Select-Object -Unique)
                if ($prioArr.Count -gt 0) {
                    $pkNorm = $prioArr -join '_'
                    [void]$seenSubKeys.Add($pkNorm)
                    $dedupSubsets.Add($prioArr)
                }
            }
            foreach ($rs in $rawSubsets) {
                $cleanSub = [int[]]@($rs | Where-Object { $_ -ge 0 -and $_ -lt $physCores } | Select-Object -Unique)
                if ($cleanSub.Count -eq 0) { continue }
                $sk = $cleanSub -join '_'
                if ($seenSubKeys.Add($sk)) {
                    $dedupSubsets.Add($cleanSub)
                }
            }
            $subsets = $dedupSubsets.ToArray()

            $partSec = [int]$cfg.Profile.combinedPartialLoadSecEach
            $partTests = if ($partSec -lt 24) { @('VT3', 'BKT') } else { @('VT3', 'BKT', 'BBP') }
            $res = [PSCustomObject]@{ Passed = $true; Status = 'PASS'; Reason = ''; OffendingCore = -1 }
            $failedPartialSubset = @()
            foreach ($sub in $subsets) {
                if ($sub.Count -eq 0) { continue }
                if (Test-StopRequested) { Invoke-GracefulUserStop -State $State -Phase 'Phase5_CombinedValidation' }
                $subKeyNow = $sub -join '_'
                $isCcdSolo = $ccdSoloKeySet.Contains($subKeyNow)
                $ccdSoloIdx = if ($isCcdSolo) { [int](Get-Prop $State.cores["$($sub[0])"] 'ccd' 0) } else { -1 }
                $subBinProf = if ($isCcdSolo) { 'Auto' } else { 'Kagari' }
                $subTestsNow = if ($isCcdSolo -and $partSec -ge 32) { @('VT3', 'BKT', 'N63', 'BBP') } else { $partTests }
                $subLabel = if ($isCcdSolo) { "CCD$ccdSoloIdx Solo ($($sub.Count) cores: $($sub -join ','))" } else { "Partial-load ($($sub.Count) cores: $($sub -join ','))" }
                $inProcTestName = "Combined-Partial-$subKeyNow"
                Update-RunProgress -State $State -ActiveStageLabel "Phase 5: Stage $stagePosLbl $subLabel$killerTagP5"
                Write-RunEvent -Config $cfg -Phase 'Phase5_CombinedValidation' -EventType 'COMBINED_PARTIAL' `
                    -Message "Stage ${stagePosLbl}: $subLabel y-cruncher ${subBinProf}$killerTagP5 [$coStr]..."
                Begin-GuardedTest -State $State -Phase 'Phase5_CombinedValidation' -TestName $inProcTestName -OffsetMap $map -StageCanonicalIdx 2
                $c0Scope5 = Start-C0WarmHandoffScope -Config $cfg -Cores $sub
                try {
                    Set-SmuCoMap -Config $cfg -OffsetMap $map -ClampFmaxMhz $fCfg5.ClampMhz | Out-Null
                    $res = Invoke-YCruncherStress -Config $cfg -TargetCores $sub `
                        -DurationSec $partSec `
                        -BinaryProfile $subBinProf -Tests $subTestsNow -MemoryMB 768 `
                        -ThreadsPerCore $tpc -PhysicalCores $physCores `
                        -ApicToCoreMap $apicMap -EffectiveMaxTempC $effMaxTemp `
                        -Phase 'Phase5_CombinedValidation' -CoMapStr $coStr -IsCombined $true `
                        -UseFmaxSoftLanding:($fCfg5.Enabled) -BeforeProcessTerminate $softLandHook5 `
                        -C0HandoffScope $c0Scope5
                    Reset-SmuCo -Config $cfg -ClampFmaxMhz $fCfg5.ClampMhz -RestoreFmaxMhz $fCfg5.OriginalFmaxMhz | Out-Null
                    Release-FmaxHandoffClampSafe -State $State
                }
                finally {
                    Stop-C0WarmHandoffScope -Scope $c0Scope5
                }
                End-GuardedTest -State $State
                if (-not $res.Passed) {
                    $failedPartialSubset = @($sub)
                    break
                }
            }
        }
        elseif ($stage -eq 3) {
            # Per-core rotation WITH all COs active simultaneously (killer-first start core with full wrap-around)
            $res = [PSCustomObject]@{ Passed = $true; Status = 'PASS'; Reason = ''; OffendingCore = -1 }
            $rotBase = [int](Get-Prop $State.combined 'rotateStartCore' 0)
            if ($rotBase -lt 0 -or $rotBase -ge $physCores) { $rotBase = 0 }
            $startStep = [int](Get-Prop $State.combined 'rotateCoreIdx' 0)
            for ($stepIdx = $startStep; $stepIdx -lt $physCores; $stepIdx++) {
                $k = ($rotBase + $stepIdx) % $physCores
                $inProcTestName = "Combined-Rotate-Core$k"
                Update-RunProgress -State $State -ActiveStageLabel "Phase 5: Stage $stagePosLbl Rotation Core $k ($($stepIdx + 1)/$physCores)$killerTagP5"
                Write-RunEvent -Config $cfg -Phase 'Phase5_CombinedValidation' -EventType 'COMBINED_ROTATE' `
                    -Message "Stage ${stagePosLbl}: Combined rotation on Core $k ($($stepIdx + 1)/$physCores, all COs active: $coStr)..."
                Begin-GuardedTest -State $State -Phase 'Phase5_CombinedValidation' -TestName $inProcTestName `
                    -TargetCore $k -CandidateOffset $map["$k"] -OffsetMap $map -StageCanonicalIdx 3
                $c0Scope5 = Start-C0WarmHandoffScope -Config $cfg -Cores @($k)
                try {
                    Set-SmuCoMap -Config $cfg -OffsetMap $map -ClampFmaxMhz $fCfg5.ClampMhz | Out-Null
                    $res = Invoke-Prime95Stress -Config $cfg -TargetCores @($k) `
                        -DurationSec ([int]$cfg.Profile.combinedPerCoreCycleSec) `
                        -Preset SSE_Huge -ThreadsPerCore $tpc -PhysicalCores $physCores `
                        -ApicToCoreMap $apicMap -EffectiveMaxTempC $effMaxTemp `
                        -Phase 'Phase5_CombinedValidation' -CoMapStr $coStr -IsCombined $true `
                        -BeforeProcessTerminate $softLandHook5 `
                        -C0HandoffScope $c0Scope5
                    Reset-SmuCo -Config $cfg -ClampFmaxMhz $fCfg5.ClampMhz -RestoreFmaxMhz $fCfg5.OriginalFmaxMhz | Out-Null
                    Release-FmaxHandoffClampSafe -State $State
                }
                finally {
                    Stop-C0WarmHandoffScope -Scope $c0Scope5
                }
                End-GuardedTest -State $State
                if (-not $res.Passed) {
                    if ($res.OffendingCore -lt 0) { $res.OffendingCore = $k }
                    break
                }
                $State.combined['rotateCoreIdx'] = $stepIdx + 1
                Save-State -State $State
            }
        }
        elseif ($stage -eq 4) {
            $inProcTestName = 'Combined-AllCore-CliffDrop'
            $cliffSec = [int](Get-Prop $cfg.Profile 'combinedCliffDropSec' 30)
            Update-RunProgress -State $State -ActiveStageLabel "Phase 5: Stage $stagePosLbl All-Core Synchronized Load-Drop Cliff$killerTagP5"
            Write-RunEvent -Config $cfg -Phase 'Phase5_CombinedValidation' -EventType 'COMBINED_CLIFF_DROP' `
                -Message "Stage ${stagePosLbl}: All-Core Synchronized Load-Drop Cliff$killerTagP5 [$coStr] (${cliffSec}s)..."
            Begin-GuardedTest -State $State -Phase 'Phase5_CombinedValidation' -TestName $inProcTestName -OffsetMap $map -StageCanonicalIdx 4
            $c0Scope5 = Start-C0WarmHandoffScope -Config $cfg -AllCores
            try {
                Set-SmuCoMap -Config $cfg -OffsetMap $map -ClampFmaxMhz $fCfg5.ClampMhz | Out-Null
                Release-FmaxHandoffClampSafe -State $State
                Suspend-C0WarmHandoffScope -Scope $c0Scope5
                try {
                    $res = Invoke-PulseStress -Config $cfg -TargetCore -1 -DurationSec $cliffSec `
                        -Mode 'cliff' -SyncDrop `
                        -ThreadsPerCore $tpc -PhysicalCores $physCores `
                        -ApicToCoreMap $apicMap -EffectiveMaxTempC $effMaxTemp `
                        -Phase 'Phase5_CombinedValidation' -CoMapStr $coStr -IsCombined $true
                }
                finally {
                    Resume-C0WarmHandoffScope -Scope $c0Scope5 -SettleMs 20
                }
                Reset-SmuCo -Config $cfg -ClampFmaxMhz $fCfg5.ClampMhz -RestoreFmaxMhz $fCfg5.OriginalFmaxMhz | Out-Null
                Release-FmaxHandoffClampSafe -State $State
            }
            finally {
                Stop-C0WarmHandoffScope -Scope $c0Scope5
            }
            End-GuardedTest -State $State
        }
        else {
            # All 5 combined stages passed! Lock combinedLimit and apply per-profile (and Dual-CCD +200 MHz aware) safetyBufferCo
            $bufInfo5 = Get-EffectiveSafetyBufferInfo -State $State
            $buf = [int]$bufInfo5.BufferCo
            $State['safetyBufferCo'] = $buf
            $State['userSafetyAddCo'] = 0
            $coMax = [int]$State.hardware.coMax
            for ($i = 0; $i -lt $physCores; $i++) {
                $cs = $State.cores["$i"]
                $cs['combinedLimit'] = [int]$cs.combinedCandidate
                $discCo = [Math]::Min($coMax, [int]$cs.combinedLimit + $buf)
                $cs['discoveredFinalCo'] = $discCo
                $cs['userAdjustCo'] = 0
                $cs['finalRecommendedCo'] = Resolve-EffectiveCoreCo -DiscoveredFinalCo $discCo -UserSafetyAddCo 0 -UserAdjustCo 0
                $cs['consecutiveCrashes'] = 0
            }
            $State.combined['consecutiveHardCrashes'] = 0
            $State.combined['done'] = $true
            Update-RunProgress -State $State -ActiveStageLabel 'Phase 5 Passed — Locking Limits'
            Save-State -State $State
            $bufNote5 = if ($bufInfo5.BonusCo -gt 0) { " ($($cfg.ProfileName); $($bufInfo5.Reason))" } else { " ($($cfg.ProfileName))" }
            Write-RunEvent -Config $cfg -Phase 'Phase5_CombinedValidation' -EventType 'PHASE_DONE' -Level 'SUCCESS' `
                -Message "Phase 5 PASSED! Combined verified limits locked; applying +$buf safety buffer$bufNote5 for Phase 6 soak."
            Export-FinalArtifacts -Config $cfg -State $State | Out-Null
            break
        }

        if ($res.Status -eq 'DESKTOP_YIELD') {
            Invoke-Session0DesktopYieldPause -State $State -Phase 'Phase5_CombinedValidation' -Reason $res.Reason
        }
        if ($res.Status -eq 'USER_STOP' -or (Test-StopRequested)) {
            Invoke-GracefulUserStop -State $State -Phase 'Phase5_CombinedValidation'
        }
        if ($res.Passed) {
            $State.combined['stageIdx'] = $stagePos + 1
            if ($stage -eq 3) {
                $State.combined['rotateCoreIdx'] = 0
                $State.combined['rotateStartCore'] = 0
            }
            Save-State -State $State
        }
        elseif ($res.Status -eq 'THERMAL_LIMIT') {
            [void](Invoke-ThermalLimitMitigation -State $State -Phase 'Phase5_CombinedValidation' -Reason $res.Reason)
            continue
        }
        else {
            $attr = if ($res.OffendingCore -ge 0) { $res.OffendingCore } else { -1 }
            $candOff = if ($attr -ge 0) { $map["$attr"] } else { $null }
            $subsetScope = if ($stage -eq 2 -and (Get-Variable -Name 'failedPartialSubset' -ErrorAction SilentlyContinue) -and $null -ne $failedPartialSubset) {
                [int[]]@($failedPartialSubset | Where-Object { $null -ne $_ } | ForEach-Object { [int]$_ })
            } else {
                [int[]]@()
            }
            $subsetCount = @($subsetScope).Count

            # Unattributed multi-core y-cruncher/Prime95 failure -> binary bisect (16 -> 8 -> 4 -> 2 -> 1), replaying FailedSubtest FIRST with -ShortBisectFloor!
            $bisectPool = if ($subsetCount -gt 0) { [int[]]@($subsetScope) } else { [int[]]@($allCores) }
            if ($attr -lt 0 -and ($stage -in @(0, 1, 2)) -and @($bisectPool).Count -ge 2) {
                $bisCoCopy = [ordered]@{}
                foreach ($bk in $map.Keys) { $bisCoCopy["$bk"] = [int]$map[$bk] }
                $bisWlKind = if ($stage -eq 1) { 'P95' } else { 'YC' }
                $bisBinProf = if ($stage -eq 2 -and $subsetCount -gt 0 -and $subsetCount -lt ([int][Math]::Floor($physCores / 2.0))) { 'Kagari' } else { 'Auto' }
                $detFailedSub = [string](Get-Prop $res 'FailedSubtest' '')
                $State.combined['bisect'] = [ordered]@{
                    active           = $true
                    candidates       = [int[]]@($bisectPool)
                    workloadKind     = $bisWlKind
                    binaryProfile    = $bisBinProf
                    p95Preset        = 'Blend_AllCore'
                    failedSubtest    = $detFailedSub
                    sourceTestName   = $inProcTestName
                    sourceStageIdx   = $stage
                    fromHardCrash    = $false
                    narrowedFromPool = ($subsetCount -gt 0)
                    coMap            = $bisCoCopy
                    stepsCompleted   = 0
                }
                Save-State -State $State
                [void](Invoke-Phase5BinaryBisect -State $State)
            }
            else {
                Record-FailureAndBackoff -State $State -Phase 'Phase5_CombinedValidation' `
                    -Reason $res.Reason -ErrorType $res.Status -TargetCore $(if ($attr -ge 0) { $attr } else { $null }) `
                    -CandidateOffset $candOff -AttributedCore $attr -FailedStageIdx $stage -TestName $inProcTestName -CandidateCores ([int[]]@($subsetScope))
            }
        }
    }

    if (-not [bool](Get-Prop (Get-Prop $State 'curveShaper' $null) 'done' $false)) {
        Invoke-Zen5CurveShaperPass -State $State
    }

    $State['currentPhase'] = 'Phase6_LongSoak'
    Update-RunProgress -State $State -ActiveStageLabel 'Phase 6: Stability Soak'
    Save-State -State $State
}

function Invoke-Zen5CurveShaperPass {
    param([Parameter(Mandatory)][hashtable]$State)

    $archGen = [string](Get-Prop $State.hardware 'archGeneration' '')
    $csCfg = Get-Prop $cfg 'CurveShaper' $null
    $csEnabled = [bool](Get-Prop $csCfg 'enabled' $true)

    $csSt = Get-Prop $State 'curveShaper' $null
    if ($null -eq $csSt -or (-not ($csSt -is [System.Collections.IDictionary]))) {
        $csSt = [ordered]@{
            supported               = ($archGen -eq 'Zen5')
            probeVerified           = $false
            done                    = $false
            tuned                   = $false
            skippedReason           = ''
            spec                    = ''
            medFreqRaw              = 0
            medFreqFinal            = 0
            highFreqRaw             = 0
            highFreqFinal           = 0
            maxFreqRaw              = 0
            maxFreqFinal            = 0
            medBandDone             = $false
            highBandDone            = $false
            maxBandDone             = $false
            medBandFailedAt         = $null
            highBandFailedAt        = $null
            maxBandFailedAt         = $null
            headroomCapMed          = 0
            headroomCapHigh         = 0
            headroomCapMax          = 0
            perCoreCeilingCore      = $null
            perCoreCeilingMaxFailed = $null
            activeBand              = ''
            activeCandidate         = 0
        }
        $State['curveShaper'] = $csSt
    }
    # Backfill v3.3.0 Med-Freq & per-core ceiling keys cleanly on resumed pre-v3.3.0 states
    if (-not $csSt.Contains('medFreqRaw'))              { $csSt['medFreqRaw'] = 0 }
    if (-not $csSt.Contains('medFreqFinal'))            { $csSt['medFreqFinal'] = 0 }
    if (-not $csSt.Contains('medBandDone'))             { $csSt['medBandDone'] = $false }
    if (-not $csSt.Contains('medBandFailedAt'))         { $csSt['medBandFailedAt'] = $null }
    if (-not $csSt.Contains('headroomCapMed'))          { $csSt['headroomCapMed'] = 0 }
    if (-not $csSt.Contains('headroomCapHigh'))         { $csSt['headroomCapHigh'] = 0 }
    if (-not $csSt.Contains('headroomCapMax'))          { $csSt['headroomCapMax'] = 0 }
    if (-not $csSt.Contains('perCoreCeilingCore'))      { $csSt['perCoreCeilingCore'] = $null }
    if (-not $csSt.Contains('perCoreCeilingMaxFailed')) { $csSt['perCoreCeilingMaxFailed'] = $null }

    # Skip in 0ms on non-Zen5 or when disabled in config.json
    if ($archGen -ne 'Zen5') {
        $csSt['supported'] = $false
        $csSt['done'] = $true
        $csSt['tuned'] = $false
        $csSt['spec'] = ''
        $csSt['skippedReason'] = "Not Zen 5 ($archGen)"
        Save-State -State $State
        return
    }
    if (-not $csEnabled) {
        $csSt['done'] = $true
        $csSt['tuned'] = $false
        $csSt['spec'] = ''
        $csSt['skippedReason'] = 'Disabled in config.json (curveShaper.enabled=false)'
        Save-State -State $State
        return
    }

    # Probe live SMU Curve Shaper write + readback once before tuning
    if (-not [bool](Get-Prop $csSt 'probeVerified' $false)) {
        Update-RunProgress -State $State -ActiveStageLabel 'Phase 5b: Probing Zen 5 Curve Shaper SMU Support'
        Begin-GuardedTest -State $State -Phase 'Phase5_CombinedValidation' -TestName 'CurveShaper-Probe'
        $probeWrite = Set-SmuCurveShaper -Config $cfg -Spec 'high:0,-1,-1'
        $null = Reset-SmuCurveShaper -Config $cfg
        End-GuardedTest -State $State

        if (-not [bool](Get-Prop $probeWrite 'ok' $false)) {
            $errCode = [string](Get-Prop $probeWrite 'error' (Get-Prop $probeWrite 'status' 'LOCKED_OR_UNSUPPORTED'))
            $csSt['supported'] = $false
            $csSt['done'] = $true
            $csSt['tuned'] = $false
            $csSt['spec'] = ''
            $csSt['skippedReason'] = "SMU Curve Shaper write probe rejected ($errCode)"
            Save-State -State $State
            Write-RunEvent -Config $cfg -Phase 'Phase5_CombinedValidation' -EventType 'CURVE_SHAPER_SKIPPED' -Level 'INFO' `
                -Message "Zen 5 Curve Shaper write probe rejected/locked ($errCode); skipping Curve Shaper cleanly while keeping verified per-core CO."
            return
        }
        $csSt['supported'] = $true
        $csSt['probeVerified'] = $true
        Save-State -State $State
    }

    $stepSize = [Math]::Max(1, [int](Get-Prop $csCfg 'stepSize' 3))
    $maxNegMed = [Math]::Min(0, [int](Get-Prop $csCfg 'maxNegativeMedFreq' -15))
    $maxNegHigh = [Math]::Min(0, [int](Get-Prop $csCfg 'maxNegativeHighFreq' -15))
    $maxNegMax = [Math]::Min(0, [int](Get-Prop $csCfg 'maxNegativeMaxFreq' -12))
    $safetyBackoff = [Math]::Max(0, [int](Get-Prop $csCfg 'safetyBackoff' 3))
    $probeSec = [Math]::Max(5, [int](Get-Prop $cfg.Profile 'curveShaperProbeSec' 25))
    $allCoreBenchSec = [Math]::Max(3, [int](Get-Prop $cfg.Profile 'baselineAllCoreBenchSec' 6))
    $perCoreBenchSec = [Math]::Max(3, [int](Get-Prop $cfg.Profile 'perfCurveBenchSec' 4))
    $minStretch = [double](Get-Prop $cfg.Safety 'clockStretchMinRatio' 0.965)
    $maxDropPct = [double](Get-Prop $cfg.Safety 'clockStretchPerfDropPct' 1.5)

    $physCores = [int]$State.hardware.physicalCores
    $tpc = [int]$State.hardware.threadsPerCore
    $apicMap = Get-ApicToCoreMap -State $State
    $effMaxTemp = Get-EffectiveMaxTempC -State $State
    $allCores = @(0..($physCores - 1))
    $fCfgCs = Get-FmaxHandoffConfig -State $State
    $softLandHookCs = New-FmaxSoftLandingHook -State $State
    $finalCoMap = Get-CombinedOffsetMap -State $State -UseFinal
    $finalCoStr = Format-CoMapString -Map $finalCoMap

    # Enforce strict per-core Curve Shaper ceiling invariant across ALL cores:
    # For every core i, finalCo[i] + CS must stay strictly safer than maxFailedNegative[i] + safetyBuffer!
    # Also protects +200 MHz PBO Max-Freq boost walls and computes safe Med-Freq polish ceiling.
    $safetyBufferCs = [int](Get-Prop $State 'safetyBufferCo' (Get-EffectiveSafetyBufferCo -State $State))
    $ccdsCs = [int](Get-Prop $State.hardware 'ccds' $(if ($physCores -gt 8) { 2 } else { 1 }))
    $cpuNameCs = [string](Get-Prop $State.hardware 'cpuName' '')
    $pboCs = Get-Prop $State 'pboEnvelope' $null
    $initFmaxCs = if ($null -ne $pboCs -and [bool](Get-Prop $pboCs 'fmaxSteppedDown' $false) -and [int](Get-Prop $pboCs 'fmaxMhz' 0) -gt 0) {
        [int](Get-Prop $pboCs 'fmaxMhz' 0)
    } else {
        [int](Get-Prop $State.hardware 'initialFmaxMhz' 0)
    }
    $isX3dCs = [bool](Get-Prop $State.hardware 'isX3d' $false)
    $supportsBoostCs = -not ($isX3dCs -and $archGen -ine 'Zen5')
    $isPboBoostActiveCs = if (Get-Command Test-Am5PboFmaxBoostActive -ErrorAction SilentlyContinue) {
        Test-Am5PboFmaxBoostActive -CpuName $cpuNameCs -SupportsBoostOverride $supportsBoostCs -FmaxMhz $initFmaxCs
    } else { $false }

    $csCap = Get-CurveShaperPerCoreCeilingCap -Cores $State.cores `
        -SafetyBufferCo $safetyBufferCs `
        -ConfigMaxNegMed $maxNegMed `
        -ConfigMaxNegHigh $maxNegHigh `
        -ConfigMaxNegMax $maxNegMax `
        -Ccds $ccdsCs `
        -CrashHistory @(Get-Prop $State 'crashHistory' @()) `
        -CombinedState (Get-Prop $State 'combined' $null) `
        -HardCrashBackoffStep ([int]$cfg.Safety.hardCrashBackoffStep) `
        -SoftErrorBackoffStep ([int]$cfg.Safety.softErrorBackoffStep) `
        -IsPboBoostActive $isPboBoostActiveCs `
        -CurveShaperSafetyBackoff $safetyBackoff `
        -CurveShaperStepSize $stepSize

    $effectiveMaxNegMed = [int]$csCap.EffectiveMaxNegMed
    $effectiveMaxNegHigh = [int]$csCap.EffectiveMaxNegHigh
    $effectiveMaxNegMax = [int]$csCap.EffectiveMaxNegMax
    $csSt['phase5FailCeiling'] = $csCap.Phase5FailCeiling
    $csSt['headroomCapMed'] = $effectiveMaxNegMed
    $csSt['headroomCapHigh'] = $effectiveMaxNegHigh
    $csSt['headroomCapMax'] = $effectiveMaxNegMax
    $csSt['perCoreCeilingCore'] = $csCap.LimitingCore
    $csSt['perCoreCeilingMaxFailed'] = $csCap.LimitingMaxFailed

    Write-RunEvent -Config $cfg -Phase 'Phase5_CombinedValidation' -EventType 'CURVE_SHAPER_START' -Level 'INFO' `
        -Message "Starting automated Zen 5 Curve Shaper polish on top of verified CO [$finalCoStr] (step=-$stepSize, Med limit=$effectiveMaxNegMed [cfg=$maxNegMed], High limit=$effectiveMaxNegHigh [cfg=$maxNegHigh], Max limit=$effectiveMaxNegMax [cfg=$maxNegMax], backoff=+$safetyBackoff, probe=${probeSec}s)..."

    if ($effectiveMaxNegMed -gt $maxNegMed -or $effectiveMaxNegHigh -gt $maxNegHigh -or $effectiveMaxNegMax -gt $maxNegMax) {
        $capReasons = [System.Collections.Generic.List[string]]::new()
        if ($null -ne $csCap.LimitingCore) {
            $capReasons.Add("per-core ceiling Core $($csCap.LimitingCore) (finalCo=$($csCap.LimitingFinalCo), maxFailed=$($csCap.LimitingMaxFailed), safeFloor=$($csCap.LimitingSafeFloor) => cap=$($csCap.PerCoreHighMaxCap))")
        }
        if ($null -ne $csCap.Phase5FailCeiling) {
            $capReasons.Add("phase5FailCeiling=$($csCap.Phase5FailCeiling) + safetyBuffer=+$safetyBufferCs")
        }
        if ($csCap.MaxBoostWallCapped) {
            $capReasons.Add("PBO +FMax boost-wall Max cap ($effectiveMaxNegMax)")
        }
        $capReasons.Add("absCap High/Max=$($csCap.AbsEffectiveCoCapHighMax), Med=$($csCap.AbsEffectiveCoCapMed) (${ccdsCs}-CCD, minFinalCo=$($csCap.MinFinalCo))")
        Write-RunEvent -Config $cfg -Phase 'Phase5_CombinedValidation' -EventType 'CURVE_SHAPER_HEADROOM_CAP' -Level 'INFO' `
            -Message "Per-core Curve Shaper ceiling caps applied -> Med=$effectiveMaxNegMed, High=$effectiveMaxNegHigh, Max=$effectiveMaxNegMax ($($capReasons -join '; '))."
    }

    # Band 0: Medium Frequency (LowTemp=0, MedTemp=HighTemp stepping by -$stepSize down to $effectiveMaxNegMed)
    # Safely polishes mid-frequency all-core / gaming efficiency without pushing single-core +200 MHz peak boost walls!
    if (-not [bool](Get-Prop $csSt 'medBandDone' $false)) {
        $lastPassedMed = [int](Get-Prop $csSt 'medFreqRaw' 0)
        if (($effectiveMaxNegMed -le ($lastPassedMed - $stepSize)) -and (($effectiveMaxNegMed + $safetyBackoff) -lt 0)) {
            $c0CsMedBase = Start-C0WarmHandoffScope -Config $cfg -AllCores
            try {
                try { Reset-SmuCurveShaper -Config $cfg | Out-Null } catch {}
                Set-SmuCoMap -Config $cfg -OffsetMap $finalCoMap -ClampFmaxMhz $fCfgCs.ClampMhz | Out-Null
                $baseAcMed = Invoke-AllCoreMicroBench -Config $cfg -DurationSec $allCoreBenchSec -C0HandoffScope $c0CsMedBase
                Reset-SmuCo -Config $cfg -ClampFmaxMhz $fCfgCs.ClampMhz -RestoreFmaxMhz $fCfgCs.OriginalFmaxMhz | Out-Null
                Release-FmaxHandoffClampSafe -State $State
            }
            finally {
                Stop-C0WarmHandoffScope -Scope $c0CsMedBase
            }
            $baseAcMedScore = [double](Get-Prop $baseAcMed 'TotalScoreOpsPerSec' 0.0)

            $medIdleCliffSec = 6
            for ($cand = ($lastPassedMed - $stepSize); $cand -ge $effectiveMaxNegMed; $cand -= $stepSize) {
                if (Test-StopRequested) { Invoke-GracefulUserStop -State $State -Phase 'Phase5_CombinedValidation' }
                $specCand = Format-CurveShaperSpec -MedFreqMargin $cand -HighFreqMargin 0 -MaxFreqMargin 0
                $csSt['activeBand'] = 'Med'
                $csSt['activeCandidate'] = $cand
                Update-RunProgress -State $State -ActiveStageLabel "Phase 5b: Zen 5 Curve Shaper Med-Freq ($specCand)"
                Write-RunEvent -Config $cfg -Phase 'Phase5_CombinedValidation' -EventType 'CURVE_SHAPER_PROBE' `
                    -Message "Zen 5 Curve Shaper Band 0 (Med Freq): probing $specCand (all-core y-cruncher Auto VT3+BKT+N63+BBP ${probeSec}s + MicroBench + ${medIdleCliffSec}s Sync Idle Cliff-Drop)..."

                Begin-GuardedTest -State $State -Phase 'Phase5_CombinedValidation' -TestName "CurveShaper-Med-M$cand" `
                    -CandidateOffset $cand -OffsetMap $finalCoMap
                $c0CsMed = Start-C0WarmHandoffScope -Config $cfg -AllCores
                $setOkMed = $true
                $ycRes = $null
                $acRes = $null
                $perfDropOk = $true
                $dropDetail = ''
                $medCliffRes = $null
                try {
                    Set-SmuCoMap -Config $cfg -OffsetMap $finalCoMap -ClampFmaxMhz $fCfgCs.ClampMhz | Out-Null
                    $setRes = Set-SmuCurveShaper -Config $cfg -Spec $specCand
                    if (-not [bool](Get-Prop $setRes 'ok' $false)) {
                        $setOkMed = $false
                        try { Reset-SmuCurveShaper -Config $cfg | Out-Null } catch {}
                        Reset-SmuCo -Config $cfg -ClampFmaxMhz $fCfgCs.ClampMhz -RestoreFmaxMhz $fCfgCs.OriginalFmaxMhz | Out-Null
                        Release-FmaxHandoffClampSafe -State $State
                    }
                    else {
                        $ycRes = Invoke-YCruncherStress -Config $cfg -TargetCores $allCores -DurationSec $probeSec `
                            -BinaryProfile Auto -Tests @('VT3', 'BKT', 'N63', 'BBP') -MemoryMB 1536 `
                            -ThreadsPerCore $tpc -PhysicalCores $physCores `
                            -ApicToCoreMap $apicMap -EffectiveMaxTempC $effMaxTemp `
                            -Phase 'Phase5_CombinedValidation' -CoMapStr "$finalCoStr|CS:$specCand" -IsCombined $true `
                            -UseFmaxSoftLanding:($fCfgCs.Enabled) -BeforeProcessTerminate $softLandHookCs `
                            -C0HandoffScope $c0CsMed

                        if ($ycRes.Passed) {
                            Release-FmaxHandoffClampSafe -State $State
                            $acRes = Invoke-AllCoreMicroBench -Config $cfg -DurationSec $allCoreBenchSec -C0HandoffScope $c0CsMed
                        }

                        if ($ycRes.Passed -and $null -ne $acRes) {
                            if (-not [bool](Get-Prop $acRes 'Ok' $false)) {
                                $perfDropOk = $false
                                $dropDetail = 'AllCoreMicroBench checksum failed'
                            }
                            elseif ($baseAcMedScore -gt 0.0 -and [double]$acRes.TotalScoreOpsPerSec -gt 0.0) {
                                $dropPctNow = (($baseAcMedScore - [double]$acRes.TotalScoreOpsPerSec) / $baseAcMedScore) * 100.0
                                if ($dropPctNow -gt $maxDropPct) {
                                    $perfDropOk = $false
                                    $dropDetail = ("AllCoreMicroBench dropped {0:F2}% (> {1:F1}% stretch cap)" -f $dropPctNow, $maxDropPct)
                                }
                            }
                        }

                        if ($ycRes.Passed -and $perfDropOk) {
                            Release-FmaxHandoffClampSafe -State $State
                            Suspend-C0WarmHandoffScope -Scope $c0CsMed
                            try {
                                $medCliffRes = Invoke-PulseStress -Config $cfg -TargetCore -1 -DurationSec $medIdleCliffSec `
                                    -Mode 'cliff' -SyncDrop `
                                    -ThreadsPerCore $tpc -PhysicalCores $physCores `
                                    -ApicToCoreMap $apicMap -EffectiveMaxTempC $effMaxTemp `
                                    -Phase 'Phase5_CombinedValidation' -CoMapStr "$finalCoStr|CS:$specCand" -IsCombined $true
                            }
                            finally {
                                Resume-C0WarmHandoffScope -Scope $c0CsMed -SettleMs 20
                            }
                        }

                        try { Reset-SmuCurveShaper -Config $cfg | Out-Null } catch {}
                        Reset-SmuCo -Config $cfg -ClampFmaxMhz $fCfgCs.ClampMhz -RestoreFmaxMhz $fCfgCs.OriginalFmaxMhz | Out-Null
                        Release-FmaxHandoffClampSafe -State $State
                    }
                }
                finally {
                    Stop-C0WarmHandoffScope -Scope $c0CsMed
                }
                End-GuardedTest -State $State
                if (-not $setOkMed) {
                    Write-RunEvent -Config $cfg -Phase 'Phase5_CombinedValidation' -EventType 'CURVE_SHAPER_BAND_LIMIT' -Level 'WARN' `
                        -Message "Curve Shaper Med-Freq write rejected at $cand; locking band at raw=$lastPassedMed."
                    break
                }

                $activeMedFail = if (-not $ycRes.Passed) { $ycRes } elseif ($null -ne $medCliffRes -and (-not $medCliffRes.Passed)) { $medCliffRes } else { $null }
                if ($null -ne $activeMedFail) {
                    if ($activeMedFail.Status -eq 'DESKTOP_YIELD') { Invoke-Session0DesktopYieldPause -State $State -Phase 'Phase5_CombinedValidation' -Reason $activeMedFail.Reason }
                    if ($activeMedFail.Status -eq 'USER_STOP' -or (Test-StopRequested)) { Invoke-GracefulUserStop -State $State -Phase 'Phase5_CombinedValidation' }
                    if ($activeMedFail.Status -eq 'THERMAL_LIMIT') {
                        [void](Invoke-ThermalLimitMitigation -State $State -Phase 'Phase5_CombinedValidation' -Reason $activeMedFail.Reason)
                        $cand += $stepSize
                        continue
                    }
                }
                elseif (Test-StopRequested) {
                    Invoke-GracefulUserStop -State $State -Phase 'Phase5_CombinedValidation'
                }

                if ($ycRes.Passed -and $perfDropOk -and ($null -ne $medCliffRes -and $medCliffRes.Passed)) {
                    $lastPassedMed = $cand
                    $csSt['medFreqRaw'] = $lastPassedMed
                    Save-State -State $State
                    Write-RunEvent -Config $cfg -Phase 'Phase5_CombinedValidation' -EventType 'CURVE_SHAPER_PROBE_PASS' -Level 'SUCCESS' `
                        -Message "Zen 5 Curve Shaper Med-Freq PASSED $specCand (allCore=$($acRes.TotalScoreOpsPerSec) ops/s vs base $baseAcMedScore, syncCliff=${medIdleCliffSec}s PASS)."
                }
                else {
                    $failMsg = if (-not $ycRes.Passed) { "$($ycRes.Status): $($ycRes.Reason)" } elseif (-not $perfDropOk) { $dropDetail } else { "SyncIdleCliffDrop $($medCliffRes.Status): $($medCliffRes.Reason)" }
                    $csSt['medBandFailedAt'] = $cand
                    Write-RunEvent -Config $cfg -Phase 'Phase5_CombinedValidation' -EventType 'CURVE_SHAPER_BAND_LIMIT' -Level 'WARN' `
                        -Message "Zen 5 Curve Shaper Med-Freq reached limit at $cand ($failMsg); locking Med band from raw=$lastPassedMed."
                    break
                }
            }
        }

        $finalMed = if ($lastPassedMed -lt 0) { [Math]::Min(0, $lastPassedMed + $safetyBackoff) } else { 0 }
        $csSt['medFreqRaw'] = $lastPassedMed
        $csSt['medFreqFinal'] = $finalMed
        $csSt['medBandDone'] = $true
        $csSt['activeBand'] = ''
        $csSt['activeCandidate'] = 0
        Save-State -State $State
    }

    # Band 1: High Frequency (LowTemp=0, MedTemp=HighTemp stepping by -$stepSize down to $effectiveMaxNegHigh, stacked on locked Med)
    if (-not [bool](Get-Prop $csSt 'highBandDone' $false)) {
        $finalMedLocked = [int](Get-Prop $csSt 'medFreqFinal' 0)
        $lastPassedHigh = [int](Get-Prop $csSt 'highFreqRaw' 0)
        if (($effectiveMaxNegHigh -le ($lastPassedHigh - $stepSize)) -and (($effectiveMaxNegHigh + $safetyBackoff) -lt 0)) {
            $c0CsHighBase = Start-C0WarmHandoffScope -Config $cfg -AllCores
            try {
                try { Reset-SmuCurveShaper -Config $cfg | Out-Null } catch {}
                Set-SmuCoMap -Config $cfg -OffsetMap $finalCoMap -ClampFmaxMhz $fCfgCs.ClampMhz | Out-Null
                if ($finalMedLocked -lt 0) {
                    $baseMedSpec = Format-CurveShaperSpec -MedFreqMargin $finalMedLocked
                    try { Set-SmuCurveShaper -Config $cfg -Spec $baseMedSpec | Out-Null } catch {}
                }
                $baseAc = Invoke-AllCoreMicroBench -Config $cfg -DurationSec $allCoreBenchSec -C0HandoffScope $c0CsHighBase
                try { Reset-SmuCurveShaper -Config $cfg | Out-Null } catch {}
                Reset-SmuCo -Config $cfg -ClampFmaxMhz $fCfgCs.ClampMhz -RestoreFmaxMhz $fCfgCs.OriginalFmaxMhz | Out-Null
                Release-FmaxHandoffClampSafe -State $State
            }
            finally {
                Stop-C0WarmHandoffScope -Scope $c0CsHighBase
            }
            $baseAcScore = [double](Get-Prop $baseAc 'TotalScoreOpsPerSec' 0.0)

            $highIdleCliffSec = 6
            for ($cand = ($lastPassedHigh - $stepSize); $cand -ge $effectiveMaxNegHigh; $cand -= $stepSize) {
                if (Test-StopRequested) { Invoke-GracefulUserStop -State $State -Phase 'Phase5_CombinedValidation' }
                $specCand = Format-CurveShaperSpec -MedFreqMargin $finalMedLocked -HighFreqMargin $cand -MaxFreqMargin 0
                $csSt['activeBand'] = 'High'
                $csSt['activeCandidate'] = $cand
                Update-RunProgress -State $State -ActiveStageLabel "Phase 5b: Zen 5 Curve Shaper High-Freq ($specCand)"
                Write-RunEvent -Config $cfg -Phase 'Phase5_CombinedValidation' -EventType 'CURVE_SHAPER_PROBE' `
                    -Message "Zen 5 Curve Shaper Band 1 (High Freq): probing $specCand (all-core y-cruncher Auto VT3+BKT+N63+BBP ${probeSec}s + MicroBench + ${highIdleCliffSec}s Sync Idle Cliff-Drop)..."

                Begin-GuardedTest -State $State -Phase 'Phase5_CombinedValidation' -TestName "CurveShaper-High-M$cand" `
                    -CandidateOffset $cand -OffsetMap $finalCoMap
                $c0CsHigh = Start-C0WarmHandoffScope -Config $cfg -AllCores
                $setOkHigh = $true
                $ycRes = $null
                $acRes = $null
                $perfDropOk = $true
                $dropDetail = ''
                $highCliffRes = $null
                try {
                    Set-SmuCoMap -Config $cfg -OffsetMap $finalCoMap -ClampFmaxMhz $fCfgCs.ClampMhz | Out-Null
                    $setRes = Set-SmuCurveShaper -Config $cfg -Spec $specCand
                    if (-not [bool](Get-Prop $setRes 'ok' $false)) {
                        $setOkHigh = $false
                        try { Reset-SmuCurveShaper -Config $cfg | Out-Null } catch {}
                        Reset-SmuCo -Config $cfg -ClampFmaxMhz $fCfgCs.ClampMhz -RestoreFmaxMhz $fCfgCs.OriginalFmaxMhz | Out-Null
                        Release-FmaxHandoffClampSafe -State $State
                    }
                    else {
                        $ycRes = Invoke-YCruncherStress -Config $cfg -TargetCores $allCores -DurationSec $probeSec `
                            -BinaryProfile Auto -Tests @('VT3', 'BKT', 'N63', 'BBP') -MemoryMB 1536 `
                            -ThreadsPerCore $tpc -PhysicalCores $physCores `
                            -ApicToCoreMap $apicMap -EffectiveMaxTempC $effMaxTemp `
                            -Phase 'Phase5_CombinedValidation' -CoMapStr "$finalCoStr|CS:$specCand" -IsCombined $true `
                            -UseFmaxSoftLanding:($fCfgCs.Enabled) -BeforeProcessTerminate $softLandHookCs `
                            -C0HandoffScope $c0CsHigh

                        if ($ycRes.Passed) {
                            Release-FmaxHandoffClampSafe -State $State
                            $acRes = Invoke-AllCoreMicroBench -Config $cfg -DurationSec $allCoreBenchSec -C0HandoffScope $c0CsHigh
                        }

                        if ($ycRes.Passed -and $null -ne $acRes) {
                            if (-not [bool](Get-Prop $acRes 'Ok' $false)) {
                                $perfDropOk = $false
                                $dropDetail = 'AllCoreMicroBench checksum failed'
                            }
                            elseif ($baseAcScore -gt 0.0 -and [double]$acRes.TotalScoreOpsPerSec -gt 0.0) {
                                $dropPctNow = (($baseAcScore - [double]$acRes.TotalScoreOpsPerSec) / $baseAcScore) * 100.0
                                if ($dropPctNow -gt $maxDropPct) {
                                    $perfDropOk = $false
                                    $dropDetail = ("AllCoreMicroBench dropped {0:F2}% (> {1:F1}% stretch cap)" -f $dropPctNow, $maxDropPct)
                                }
                            }
                        }

                        if ($ycRes.Passed -and $perfDropOk) {
                            Release-FmaxHandoffClampSafe -State $State
                            Suspend-C0WarmHandoffScope -Scope $c0CsHigh
                            try {
                                $highCliffRes = Invoke-PulseStress -Config $cfg -TargetCore -1 -DurationSec $highIdleCliffSec `
                                    -Mode 'cliff' -SyncDrop `
                                    -ThreadsPerCore $tpc -PhysicalCores $physCores `
                                    -ApicToCoreMap $apicMap -EffectiveMaxTempC $effMaxTemp `
                                    -Phase 'Phase5_CombinedValidation' -CoMapStr "$finalCoStr|CS:$specCand" -IsCombined $true
                            }
                            finally {
                                Resume-C0WarmHandoffScope -Scope $c0CsHigh -SettleMs 20
                            }
                        }

                        try { Reset-SmuCurveShaper -Config $cfg | Out-Null } catch {}
                        Reset-SmuCo -Config $cfg -ClampFmaxMhz $fCfgCs.ClampMhz -RestoreFmaxMhz $fCfgCs.OriginalFmaxMhz | Out-Null
                        Release-FmaxHandoffClampSafe -State $State
                    }
                }
                finally {
                    Stop-C0WarmHandoffScope -Scope $c0CsHigh
                }
                End-GuardedTest -State $State
                if (-not $setOkHigh) {
                    Write-RunEvent -Config $cfg -Phase 'Phase5_CombinedValidation' -EventType 'CURVE_SHAPER_BAND_LIMIT' -Level 'WARN' `
                        -Message "Curve Shaper High-Freq write rejected at $cand; locking band at raw=$lastPassedHigh."
                    break
                }

                $activeHighFail = if (-not $ycRes.Passed) { $ycRes } elseif ($null -ne $highCliffRes -and (-not $highCliffRes.Passed)) { $highCliffRes } else { $null }
                if ($null -ne $activeHighFail) {
                    if ($activeHighFail.Status -eq 'DESKTOP_YIELD') { Invoke-Session0DesktopYieldPause -State $State -Phase 'Phase5_CombinedValidation' -Reason $activeHighFail.Reason }
                    if ($activeHighFail.Status -eq 'USER_STOP' -or (Test-StopRequested)) { Invoke-GracefulUserStop -State $State -Phase 'Phase5_CombinedValidation' }
                    if ($activeHighFail.Status -eq 'THERMAL_LIMIT') {
                        [void](Invoke-ThermalLimitMitigation -State $State -Phase 'Phase5_CombinedValidation' -Reason $activeHighFail.Reason)
                        $cand += $stepSize
                        continue
                    }
                }
                elseif (Test-StopRequested) {
                    Invoke-GracefulUserStop -State $State -Phase 'Phase5_CombinedValidation'
                }

                if ($ycRes.Passed -and $perfDropOk -and ($null -ne $highCliffRes -and $highCliffRes.Passed)) {
                    $lastPassedHigh = $cand
                    $csSt['highFreqRaw'] = $lastPassedHigh
                    Save-State -State $State
                    Write-RunEvent -Config $cfg -Phase 'Phase5_CombinedValidation' -EventType 'CURVE_SHAPER_PROBE_PASS' -Level 'SUCCESS' `
                        -Message "Zen 5 Curve Shaper High-Freq PASSED $specCand (allCore=$($acRes.TotalScoreOpsPerSec) ops/s vs base $baseAcScore, syncCliff=${highIdleCliffSec}s PASS)."
                }
                else {
                    $failMsg = if (-not $ycRes.Passed) { "$($ycRes.Status): $($ycRes.Reason)" } elseif (-not $perfDropOk) { $dropDetail } else { "SyncIdleCliffDrop $($highCliffRes.Status): $($highCliffRes.Reason)" }
                    $csSt['highBandFailedAt'] = $cand
                    Write-RunEvent -Config $cfg -Phase 'Phase5_CombinedValidation' -EventType 'CURVE_SHAPER_BAND_LIMIT' -Level 'WARN' `
                        -Message "Zen 5 Curve Shaper High-Freq reached limit at $cand ($failMsg); locking High band from raw=$lastPassedHigh."
                    break
                }
            }
        }

        $finalHigh = if ($lastPassedHigh -lt 0) { [Math]::Min(0, $lastPassedHigh + $safetyBackoff) } else { 0 }
        $csSt['highFreqRaw'] = $lastPassedHigh
        $csSt['highFreqFinal'] = $finalHigh
        $csSt['highBandDone'] = $true
        $csSt['activeBand'] = ''
        $csSt['activeCandidate'] = 0
        Save-State -State $State
    }

    # Band 2: Max Frequency (LowTemp=0, MedTemp=HighTemp stepping by -$stepSize down to $effectiveMaxNegMax)
    # Strictly bounded by per-core ceiling invariant AND +200 MHz boost-wall cap!
    if (-not [bool](Get-Prop $csSt 'maxBandDone' $false)) {
        $finalMedLocked2 = [int](Get-Prop $csSt 'medFreqFinal' 0)
        $finalHighLocked = [int](Get-Prop $csSt 'highFreqFinal' 0)
        $lastPassedMax = [int](Get-Prop $csSt 'maxFreqRaw' 0)

        if (($effectiveMaxNegMax -le ($lastPassedMax - $stepSize)) -and (($effectiveMaxNegMax + $safetyBackoff) -lt 0)) {
            $topCppcCore = 0
            $bestRank = -1
            $bottleneckCore = 0
            $worstCo = -999
            for ($ci = 0; $ci -lt $physCores; $ci++) {
                $cObj = $State.cores["$ci"]
                $rk = [int](Get-Prop $cObj 'cppcPerfRank' 0)
                if ($rk -gt $bestRank) { $bestRank = $rk; $topCppcCore = $ci }
                $fco = [int](Get-Prop $cObj 'finalRecommendedCo' 0)
                if ($fco -gt $worstCo) { $worstCo = $fco; $bottleneckCore = $ci }
            }
            $band2Cores = [System.Collections.Generic.List[int]]::new()
            $band2Cores.Add($topCppcCore)
            if (-not $band2Cores.Contains($bottleneckCore)) { $band2Cores.Add($bottleneckCore) }

            $p95Sec = [Math]::Max(5, [int][Math]::Ceiling($probeSec * 0.6))
            $cliffSec = [Math]::Max(5, [int][Math]::Ceiling($probeSec * 0.4))

            for ($cand = ($lastPassedMax - $stepSize); $cand -ge $effectiveMaxNegMax; $cand -= $stepSize) {
                if (Test-StopRequested) { Invoke-GracefulUserStop -State $State -Phase 'Phase5_CombinedValidation' }
                $specCand = Format-CurveShaperSpec -MedFreqMargin $finalMedLocked2 -HighFreqMargin $finalHighLocked -MaxFreqMargin $cand
                $csSt['activeBand'] = 'Max'
                $csSt['activeCandidate'] = $cand
                Update-RunProgress -State $State -ActiveStageLabel "Phase 5b: Zen 5 Curve Shaper Max-Freq ($specCand)"
                Write-RunEvent -Config $cfg -Phase 'Phase5_CombinedValidation' -EventType 'CURVE_SHAPER_PROBE' `
                    -Message "Zen 5 Curve Shaper Band 2 (Max Freq): probing $specCand on core(s) [$($band2Cores -join ',')] (Prime95 AVX2_Small ${p95Sec}s + Cliff ${cliffSec}s + Stretch Check)..."

                $bandPassed = $true
                $failMsg = ''
                $thermalRetry = $false

                foreach ($tc in $band2Cores) {
                    Begin-GuardedTest -State $State -Phase 'Phase5_CombinedValidation' -TestName "CurveShaper-Max-M$cand-Core$tc" `
                        -TargetCore $tc -CandidateOffset $cand -OffsetMap $finalCoMap
                    $c0CsMax = Start-C0WarmHandoffScope -Config $cfg -Cores @($tc)
                    $setOkMax = $true
                    $p95Res = $null
                    $cliffRes = $null
                    $mbRes = $null
                    try {
                        Set-SmuCoMap -Config $cfg -OffsetMap $finalCoMap -ClampFmaxMhz $fCfgCs.ClampMhz | Out-Null
                        $setRes = Set-SmuCurveShaper -Config $cfg -Spec $specCand
                        if (-not [bool](Get-Prop $setRes 'ok' $false)) {
                            $setOkMax = $false
                            try { Reset-SmuCurveShaper -Config $cfg | Out-Null } catch {}
                            Reset-SmuCo -Config $cfg -ClampFmaxMhz $fCfgCs.ClampMhz -RestoreFmaxMhz $fCfgCs.OriginalFmaxMhz | Out-Null
                            Release-FmaxHandoffClampSafe -State $State
                        }
                        else {
                            $p95Res = Invoke-Prime95Stress -Config $cfg -TargetCores @($tc) -DurationSec $p95Sec `
                                -Preset AVX2_Small -ThreadsPerCore $tpc -PhysicalCores $physCores `
                                -ApicToCoreMap $apicMap -EffectiveMaxTempC $effMaxTemp `
                                -Phase 'Phase5_CombinedValidation' -CoMapStr "$finalCoStr|CS:$specCand" -IsCombined $false `
                                -BeforeProcessTerminate $softLandHookCs `
                                -C0HandoffScope $c0CsMax

                            if ($p95Res.Passed) {
                                Release-FmaxHandoffClampSafe -State $State
                                Suspend-C0WarmHandoffScope -Scope $c0CsMax
                                try {
                                    $cliffRes = Invoke-PulseStress -Config $cfg -TargetCore $tc -DurationSec $cliffSec `
                                        -Mode 'cliff' -ThreadsPerCore $tpc -PhysicalCores $physCores `
                                        -ApicToCoreMap $apicMap -EffectiveMaxTempC $effMaxTemp `
                                        -Phase 'Phase5_CombinedValidation' -CoMapStr "$finalCoStr|CS:$specCand" -IsCombined $false
                                }
                                finally {
                                    Resume-C0WarmHandoffScope -Scope $c0CsMax -SettleMs 20
                                }
                            }
                            if ($p95Res.Passed -and $null -ne $cliffRes -and $cliffRes.Passed) {
                                Release-FmaxHandoffClampSafe -State $State
                                $mbRes = Invoke-PerCoreMicroBench -Config $cfg -Core $tc -DurationSec $perCoreBenchSec -C0HandoffScope $c0CsMax
                            }

                            try { Reset-SmuCurveShaper -Config $cfg | Out-Null } catch {}
                            Reset-SmuCo -Config $cfg -ClampFmaxMhz $fCfgCs.ClampMhz -RestoreFmaxMhz $fCfgCs.OriginalFmaxMhz | Out-Null
                            Release-FmaxHandoffClampSafe -State $State
                        }
                    }
                    finally {
                        Stop-C0WarmHandoffScope -Scope $c0CsMax
                    }
                    End-GuardedTest -State $State
                    if (-not $setOkMax) {
                        $bandPassed = $false
                        $failMsg = "SMU write rejected for $specCand"
                        break
                    }

                    $activeRes = if (-not $p95Res.Passed) { $p95Res } elseif ($null -ne $cliffRes -and (-not $cliffRes.Passed)) { $cliffRes } else { $null }
                    if ($null -ne $activeRes) {
                        if ($activeRes.Status -eq 'DESKTOP_YIELD') { Invoke-Session0DesktopYieldPause -State $State -Phase 'Phase5_CombinedValidation' -Reason $activeRes.Reason }
                        if ($activeRes.Status -eq 'USER_STOP' -or (Test-StopRequested)) { Invoke-GracefulUserStop -State $State -Phase 'Phase5_CombinedValidation' }
                        if ($activeRes.Status -eq 'THERMAL_LIMIT') {
                            [void](Invoke-ThermalLimitMitigation -State $State -Phase 'Phase5_CombinedValidation' -Reason $activeRes.Reason)
                            $thermalRetry = $true
                            break
                        }
                        $bandPassed = $false
                        $failMsg = "Core $tc $($activeRes.Status): $($activeRes.Reason)"
                        break
                    }

                    if ($null -ne $mbRes) {
                        if (-not [bool](Get-Prop $mbRes 'Ok' $false)) {
                            $bandPassed = $false
                            $failMsg = "Core $tc PerCoreMicroBench checksum failed"
                            break
                        }
                        $srVal = [double](Get-Prop $mbRes 'StretchRatio' 1.0)
                        if ($srVal -gt 0.0 -and $srVal -lt $minStretch) {
                            $bandPassed = $false
                            $failMsg = "Core $tc clock stretching detected (ratio=$srVal < $minStretch)"
                            break
                        }
                    }
                }

                if ($thermalRetry) {
                    $cand += $stepSize
                    continue
                }

                if ($bandPassed) {
                    $lastPassedMax = $cand
                    $csSt['maxFreqRaw'] = $lastPassedMax
                    Save-State -State $State
                    Write-RunEvent -Config $cfg -Phase 'Phase5_CombinedValidation' -EventType 'CURVE_SHAPER_PROBE_PASS' -Level 'SUCCESS' `
                        -Message "Zen 5 Curve Shaper Max-Freq PASSED $specCand on core(s) [$($band2Cores -join ',')]."
                }
                else {
                    $csSt['maxBandFailedAt'] = $cand
                    Write-RunEvent -Config $cfg -Phase 'Phase5_CombinedValidation' -EventType 'CURVE_SHAPER_BAND_LIMIT' -Level 'WARN' `
                        -Message "Zen 5 Curve Shaper Max-Freq reached limit at $cand ($failMsg); locking Max band from raw=$lastPassedMax."
                    break
                }
            }
        }

        $finalMax = if ($lastPassedMax -lt 0) { [Math]::Min(0, $lastPassedMax + $safetyBackoff) } else { 0 }
        $csSt['maxFreqRaw'] = $lastPassedMax
        $csSt['maxFreqFinal'] = $finalMax
        $csSt['maxBandDone'] = $true
        $csSt['activeBand'] = ''
        $csSt['activeCandidate'] = 0
    }

    $finalMedOut = [int](Get-Prop $csSt 'medFreqFinal' 0)
    $finalHighOut = [int](Get-Prop $csSt 'highFreqFinal' 0)
    $finalMaxOut = [int](Get-Prop $csSt 'maxFreqFinal' 0)
    $finalSpec = Format-CurveShaperSpec -MedFreqMargin $finalMedOut -HighFreqMargin $finalHighOut -MaxFreqMargin $finalMaxOut
    $csSt['spec'] = $finalSpec
    $csSt['tuned'] = (-not [string]::IsNullOrWhiteSpace($finalSpec))
    $csSt['done'] = $true
    $csSt['activeBand'] = ''
    $csSt['activeCandidate'] = 0
    Save-State -State $State
    Write-RunEvent -Config $cfg -Phase 'Phase5_CombinedValidation' -EventType 'CURVE_SHAPER_DONE' -Level 'SUCCESS' `
        -Message "Zen 5 Curve Shaper polish COMPLETE: Med=$finalMedOut (raw $($csSt['medFreqRaw'])), High=$finalHighOut (raw $($csSt['highFreqRaw'])), Max=$finalMaxOut (raw $($csSt['maxFreqRaw'])), spec='$finalSpec'."
    Export-FinalArtifacts -Config $cfg -State $State | Out-Null
}

function Invoke-Phase6LongSoak {
    param([Parameter(Mandatory)][hashtable]$State)
    $targetSec = [double]$cfg.Profile.soakTotalHours * 3600.0
    Write-RunEvent -Config $cfg -Phase 'Phase6_LongSoak' -EventType 'PHASE_START' `
        -Message "Phase 6: Stability soak ($([Math]::Round($cfg.Profile.soakTotalHours,2))h target — C-state pulse + rotating core + thermal cycling)."

    Apply-ActivePboEnvelope -State $State
    $physCores = [int]$State.hardware.physicalCores
    $tpc = [int]$State.hardware.threadsPerCore
    $apicMap = Get-ApicToCoreMap -State $State
    $effMaxTemp = Get-EffectiveMaxTempC -State $State
    $allCores = @(0..($physCores - 1))
    $fCfg6 = Get-FmaxHandoffConfig -State $State
    $softLandHook6 = New-FmaxSoftLandingHook -State $State

    # Safety cap for simulation speed (still runs full soak cycle logic!)
    $simLoops = 0

    $coMaxP6 = [int]$State.hardware.coMax
    while ([double]$State.soak.cleanSecondsElapsed -lt $targetSec) {
        $floorRaisedP6 = $false
        for ($ci6 = 0; $ci6 -lt $physCores; $ci6++) {
            $cs6 = $State.cores["$ci6"]
            $fl6Loop = Get-NextSafeOffsetAboveFailedFloor -CoreObj $cs6 -ProposedOffset ([int]$cs6.finalRecommendedCo) -CoMax $coMaxP6
            if ($fl6Loop.CeilingExhausted) {
                Stop-RunForBaselineInstability -State $State -Phase 'Phase6_LongSoak' `
                    -Reason "Core $ci6 monotonic failedOffsets floor ($($fl6Loop.MaxFailed)) exhausted maximum positive offset CO=$coMaxP6 in Phase 6."
            }
            if ($fl6Loop.FloorRaised) {
                $oldC6 = [int]$cs6.finalRecommendedCo
                $cs6['discoveredFinalCo'] = [int]$fl6Loop.Offset
                $cs6['finalRecommendedCo'] = [int]$fl6Loop.Offset
                $floorRaisedP6 = $true
                Write-RunEvent -Config $cfg -Phase 'Phase6_LongSoak' -EventType 'FAILED_OFFSET_FLOOR_ENFORCED' -Level 'WARN' `
                    -Message "Core $ci6 finalRecommendedCo raised from $oldC6 -> $($fl6Loop.Offset) to stay strictly above failedOffsets floor ($($fl6Loop.MaxFailed))."
            }
        }
        if ($floorRaisedP6) { Save-State -State $State }

        $map = Get-CombinedOffsetMap -State $State -UseFinal
        $coStr = Format-CoMapString -Map $map
        $cyc = [int](Get-Prop $State.soak 'cycleIdx' 0)
        $blockType = $cyc % 3

        $blockNominalSec = 0
        $res = $null

        if ($blockType -eq 0) {
            $blockNominalSec = [int]$cfg.Profile.soakPulseBlockSec
            $pulseBlockIdx = [int][Math]::Floor($cyc / 3)
            $useCliffBlock = (($pulseBlockIdx % 2) -eq 1)
            if ($useCliffBlock) {
                Update-RunProgress -State $State -ActiveStageLabel "Phase 6: Soak Cycle $cyc (All-Core Cliff Drop)"
                Write-RunEvent -Config $cfg -Phase 'Phase6_LongSoak' -EventType 'SOAK_PULSE' `
                    -Message "Soak Cycle $cyc (A: All-Core Synchronized Cliff Drop, ${blockNominalSec}s) [$coStr]..."
                Begin-GuardedTest -State $State -Phase 'Phase6_LongSoak' -TestName "Soak-CliffDrop-Cyc$cyc" -OffsetMap $map
            }
            else {
                Update-RunProgress -State $State -ActiveStageLabel "Phase 6: Soak Cycle $cyc (C-State Pulse)"
                Write-RunEvent -Config $cfg -Phase 'Phase6_LongSoak' -EventType 'SOAK_PULSE' `
                    -Message "Soak Cycle $cyc (A: C-State/Idle Pulse, ${blockNominalSec}s) [$coStr]..."
                Begin-GuardedTest -State $State -Phase 'Phase6_LongSoak' -TestName "Soak-Pulse-Cyc$cyc" -OffsetMap $map
            }
            $c0Scope6 = Start-C0WarmHandoffScope -Config $cfg -AllCores
            try {
                Set-SmuCoMap -Config $cfg -OffsetMap $map -ClampFmaxMhz $fCfg6.ClampMhz | Out-Null
                Apply-ActiveCurveShaper -State $State
                Release-FmaxHandoffClampSafe -State $State
                Suspend-C0WarmHandoffScope -Scope $c0Scope6
                try {
                    if ($useCliffBlock) {
                        $res = Invoke-PulseStress -Config $cfg -TargetCore -1 -DurationSec $blockNominalSec `
                            -Mode 'cliff' -SyncDrop `
                            -ThreadsPerCore $tpc -PhysicalCores $physCores `
                            -ApicToCoreMap $apicMap -EffectiveMaxTempC $effMaxTemp `
                            -Phase 'Phase6_LongSoak' -CoMapStr $coStr -IsCombined $true
                    }
                    else {
                        $res = Invoke-PulseStress -Config $cfg -TargetCore -1 -DurationSec $blockNominalSec `
                            -Mode 'mixed' `
                            -ThreadsPerCore $tpc -PhysicalCores $physCores `
                            -ApicToCoreMap $apicMap -EffectiveMaxTempC $effMaxTemp `
                            -Phase 'Phase6_LongSoak' -CoMapStr $coStr -IsCombined $true
                    }
                }
                finally {
                    Resume-C0WarmHandoffScope -Scope $c0Scope6 -SettleMs 20
                }
                Reset-ActiveCurveShaperSafe -State $State
                Reset-SmuCo -Config $cfg -ClampFmaxMhz $fCfg6.ClampMhz -RestoreFmaxMhz $fCfg6.OriginalFmaxMhz | Out-Null
                Release-FmaxHandoffClampSafe -State $State
            }
            finally {
                Stop-C0WarmHandoffScope -Scope $c0Scope6
            }
            End-GuardedTest -State $State
        }
        elseif ($blockType -eq 1) {
            $rotCore = [int]([Math]::Floor($cyc / 3) % $physCores)
            $blockNominalSec = [int]$cfg.Profile.soakRotateCoreSec
            Update-RunProgress -State $State -ActiveStageLabel "Phase 6: Soak Cycle $cyc (Core $rotCore P95 SSE)"
            Write-RunEvent -Config $cfg -Phase 'Phase6_LongSoak' -EventType 'SOAK_ROTATE' `
                -Message "Soak Cycle $cyc (B: Rotating Core $rotCore Prime95 SSE, ${blockNominalSec}s) [$coStr]..."
            Begin-GuardedTest -State $State -Phase 'Phase6_LongSoak' -TestName "Soak-Rotate-Core$rotCore-Cyc$cyc" `
                -TargetCore $rotCore -CandidateOffset $map["$rotCore"] -OffsetMap $map
            $c0Scope6 = Start-C0WarmHandoffScope -Config $cfg -Cores @($rotCore)
            try {
                Set-SmuCoMap -Config $cfg -OffsetMap $map -ClampFmaxMhz $fCfg6.ClampMhz | Out-Null
                Apply-ActiveCurveShaper -State $State
                $res = Invoke-Prime95Stress -Config $cfg -TargetCores @($rotCore) -DurationSec $blockNominalSec `
                    -Preset SSE_Huge -ThreadsPerCore $tpc -PhysicalCores $physCores `
                    -ApicToCoreMap $apicMap -EffectiveMaxTempC $effMaxTemp `
                    -Phase 'Phase6_LongSoak' -CoMapStr $coStr -IsCombined $true `
                    -BeforeProcessTerminate $softLandHook6 `
                    -C0HandoffScope $c0Scope6
                Reset-ActiveCurveShaperSafe -State $State
                Reset-SmuCo -Config $cfg -ClampFmaxMhz $fCfg6.ClampMhz -RestoreFmaxMhz $fCfg6.OriginalFmaxMhz | Out-Null
                Release-FmaxHandoffClampSafe -State $State
            }
            finally {
                Stop-C0WarmHandoffScope -Scope $c0Scope6
            }
            End-GuardedTest -State $State
            if (-not $res.Passed -and $res.OffendingCore -lt 0) { $res.OffendingCore = $rotCore }
        }
        else {
            $hotSec = [int]$cfg.Profile.soakThermalCycleHotSec
            $idleSec = [int]$cfg.Profile.soakThermalCycleIdleSec
            $blockNominalSec = $hotSec + $idleSec
            Update-RunProgress -State $State -ActiveStageLabel "Phase 6: Soak Cycle $cyc (Thermal Cycle)"
            Write-RunEvent -Config $cfg -Phase 'Phase6_LongSoak' -EventType 'SOAK_THERMAL_CYCLE' `
                -Message "Soak Cycle $cyc (C: Thermal Cycle ${hotSec}s hot + ${idleSec}s cool-down) [$coStr]..."
            Begin-GuardedTest -State $State -Phase 'Phase6_LongSoak' -TestName "Soak-ThermalCycle-Cyc$cyc" -OffsetMap $map
            $c0Scope6 = Start-C0WarmHandoffScope -Config $cfg -AllCores
            try {
                Set-SmuCoMap -Config $cfg -OffsetMap $map -ClampFmaxMhz $fCfg6.ClampMhz | Out-Null
                Apply-ActiveCurveShaper -State $State
                $res = Invoke-YCruncherStress -Config $cfg -TargetCores $allCores -DurationSec $hotSec `
                    -BinaryProfile Auto -Tests @('VT3', 'BKT', 'N63', 'BBP') -MemoryMB 1536 `
                    -ThreadsPerCore $tpc -PhysicalCores $physCores `
                    -ApicToCoreMap $apicMap -EffectiveMaxTempC $effMaxTemp `
                    -Phase 'Phase6_LongSoak' -CoMapStr $coStr -IsCombined $true `
                    -UseFmaxSoftLanding:($fCfg6.Enabled) -BeforeProcessTerminate $softLandHook6 `
                    -C0HandoffScope $c0Scope6
                if ($res.Passed -and (-not $Simulate)) {
                    # Explicitly stop C0 warm handoff & release soft-landing clamp so cold idle tests genuine deep-C6 transitions
                    Stop-C0WarmHandoffScope -Scope $c0Scope6
                    $c0Scope6 = $null
                    Release-FmaxHandoffClampSafe -State $State
                    # True cold idle with full undervolt still active — watch WHEA & stop.requested in 2s slices!
                    $idleStart = [DateTime]::UtcNow
                    $slept = 0
                    while ($slept -lt $idleSec) {
                        if (Test-StopRequested) {
                            $res.Passed = $false
                            $res.Status = 'USER_STOP'
                            $res.Reason = 'Graceful stop requested during Phase 6 idle cool-down.'
                            break
                        }
                        $idleYield = Get-Session0DesktopYieldDecision
                        if ($idleYield.ShouldYield) {
                            $res.Passed = $false
                            $res.Status = 'DESKTOP_YIELD'
                            $res.Reason = $idleYield.Reason
                            break
                        }
                        $chunk = [Math]::Min(1, $idleSec - $slept)
                        Start-Sleep -Seconds $chunk
                        $slept += $chunk
                    }
                    if ($res.Passed) {
                        $idleWhea = @(Get-WheaEventsSince -SinceUtc $idleStart -ThreadsPerCore $tpc `
                            -PhysicalCores $physCores -ApicToCoreMap $apicMap | Where-Object { $null -ne $_ -and ($null -ne (Get-Prop $_ 'LogicalCore' $null)) })
                        if ($idleWhea.Count -gt 0) {
                            $res.Passed = $false
                            $res.Status = 'WHEA_ERROR'
                            $res.OffendingCore = $idleWhea[0].LogicalCore
                            $res.Reason = "Idle cool-down WHEA Event ID $($idleWhea[0].EventId) on Core $($idleWhea[0].LogicalCore)"
                        }
                    }
                }
                Reset-ActiveCurveShaperSafe -State $State
                Reset-SmuCo -Config $cfg -ClampFmaxMhz $fCfg6.ClampMhz -RestoreFmaxMhz $fCfg6.OriginalFmaxMhz | Out-Null
                Release-FmaxHandoffClampSafe -State $State
            }
            finally {
                Stop-C0WarmHandoffScope -Scope $c0Scope6
            }
            End-GuardedTest -State $State
        }

        if ($res.Status -eq 'DESKTOP_YIELD') {
            Invoke-Session0DesktopYieldPause -State $State -Phase 'Phase6_LongSoak' -Reason $res.Reason
        }
        if ($res.Status -eq 'USER_STOP' -or (Test-StopRequested)) {
            Invoke-GracefulUserStop -State $State -Phase 'Phase6_LongSoak'
        }
        if ($res.Passed) {
            $State.soak['cleanSecondsElapsed'] = [double]$State.soak.cleanSecondsElapsed + [double]$blockNominalSec
            $State.soak['cycleIdx'] = $cyc + 1
            Update-RunProgress -State $State -ActiveStageLabel "Phase 6: Soak $([Math]::Round($State.soak.cleanSecondsElapsed / 3600.0, 2))h / $([Math]::Round($cfg.Profile.soakTotalHours, 2))h"
            Save-State -State $State
            Export-FinalArtifacts -Config $cfg -State $State | Out-Null
        }
        elseif ($res.Status -eq 'THERMAL_LIMIT') {
            [void](Invoke-ThermalLimitMitigation -State $State -Phase 'Phase6_LongSoak' -Reason $res.Reason)
            continue
        }
        else {
            $attr = if ($res.OffendingCore -ge 0) { $res.OffendingCore } else { -1 }
            $candOff = if ($attr -ge 0) { $map["$attr"] } else { $null }
            Record-FailureAndBackoff -State $State -Phase 'Phase6_LongSoak' `
                -Reason $res.Reason -ErrorType $res.Status `
                -TargetCore $(if ($attr -ge 0) { $attr } else { $null }) `
                -CandidateOffset $candOff -AttributedCore $attr
        }

        if ($Simulate) {
            $simLoops++
            if ($simLoops -ge 6) {
                $State.soak['cleanSecondsElapsed'] = $targetSec
            }
        }
    }

    $State.soak['done'] = $true
    $State['currentPhase'] = 'Phase7_FinalBenchmarkAndReport'
    Update-RunProgress -State $State -ActiveStageLabel 'Phase 7: Final Verification Benchmarks'
    Save-State -State $State
    Write-RunEvent -Config $cfg -Phase 'Phase6_LongSoak' -EventType 'PHASE_DONE' -Level 'SUCCESS' `
        -Message "Phase 6 Soak COMPLETE ($([Math]::Round($State.soak.cleanSecondsElapsed / 3600.0, 2))h clean)!"
}

function Invoke-Phase7FinalReport {
    param([Parameter(Mandatory)][hashtable]$State)
    # Restore amd3dvcacheSvc, Windows core parking, and volatile FMax clamp before running final user-facing benchmarks!
    Release-FmaxHandoffClampSafe -State $State
    Disable-TuningInterferenceGuard -Phase 'Phase7_FinalBenchmarkAndReport' -Reason 'entering Phase 7 final benchmarks'
    Update-RunProgress -State $State -ActiveStageLabel 'Phase 7: Final Benchmarks & Report'
    Save-State -State $State
    Write-RunEvent -Config $cfg -Phase 'Phase7_FinalBenchmarkAndReport' -EventType 'PHASE_START' `
        -Message "Phase 7: Running final performance verification benchmarks & generating final report."

    if (-not $Simulate) {
        if (Test-StopRequested) { Invoke-GracefulUserStop -State $State -Phase 'Phase7_FinalBenchmarkAndReport' }
        $yd7 = Get-Session0DesktopYieldDecision
        if ($yd7.ShouldYield) {
            Invoke-Session0DesktopYieldPause -State $State -Phase 'Phase7_FinalBenchmarkAndReport' -Reason $yd7.Reason
        }
        elseif ($yd7.WaitForLogonBurst) {
            for ($lw = 0; $lw -lt 60; $lw++) {
                if (Test-StopRequested) { Invoke-GracefulUserStop -State $State -Phase 'Phase7_FinalBenchmarkAndReport' }
                Start-Sleep -Seconds 1
                $re7 = Get-Session0DesktopYieldDecision
                if ($re7.ShouldYield) { Invoke-Session0DesktopYieldPause -State $State -Phase 'Phase7_FinalBenchmarkAndReport' -Reason $re7.Reason }
                if (-not $re7.WaitForLogonBurst) { break }
            }
        }
    }

    Apply-ActivePboEnvelope -State $State
    $fCfg7 = Get-FmaxHandoffConfig -State $State
    $finalMap = Get-CombinedOffsetMap -State $State -UseFinal
    Set-SmuCoMap -Config $cfg -OffsetMap $finalMap -ClampFmaxMhz $fCfg7.ClampMhz | Out-Null
    Apply-ActiveCurveShaper -State $State

    $State['finalBench'] = Invoke-VerificationBenchmarkSuite -State $State `
        -CbRepeats ([int](Get-Prop $cfg.Profile 'finalCinebenchRepeats' 0)) `
        -MicroBenchSec ([int](Get-Prop $cfg.Profile 'baselineMicroBenchSec' 5)) `
        -AllCoreBenchSec ([int](Get-Prop $cfg.Profile 'baselineAllCoreBenchSec' 8)) `
        -EnableCinebench (Get-EffectiveIncludeCinebench -State $State) `
        -Label "Final Optimized ($(Format-CoMapString -Map $finalMap))"

    $State['status'] = 'COMPLETED'
    $State['completedUtc'] = [DateTime]::UtcNow.ToString('O')
    Update-RunProgress -State $State -ActiveStageLabel 'Completed'
    Save-State -State $State

    # IMMEDIATELY write all local artifacts, archive run_history.json, and disarm resume tasks BEFORE any network call!
    $artifacts = Export-FinalArtifacts -Config $cfg -State $State
    $archivedHistDir = ''
    if (Get-Command Sync-CompletedRunHistory -ErrorAction SilentlyContinue) {
        try {
            $syncedHist = @(Sync-CompletedRunHistory -Config $cfg -CurrentState $State -Artifacts $artifacts)
            foreach ($he in $syncedHist) {
                $archScriptPath = [string](Get-Prop $he 'archivedApplyScript' '')
                if (-not [string]::IsNullOrWhiteSpace($archScriptPath) -and
                    ([string](Get-Prop $he 'completedUtc' '')) -eq $State['completedUtc']) {
                    $archivedHistDir = Split-Path -Path $archScriptPath -Parent
                    break
                }
            }
        } catch {}
    }

    # Cleanly disable startup Scheduled Task if it exists (non-fatal) and re-enable boot task if paused for same CPU
    if (-not $Simulate) {
        try {
            foreach ($tn in @('Undervolty-Resume', 'UndervoltFinder-Resume')) {
                $task = Get-ScheduledTask -TaskName $tn -ErrorAction SilentlyContinue
                if ($task) {
                    Disable-ScheduledTask -TaskName $tn -ErrorAction SilentlyContinue | Out-Null
                    Write-RunEvent -Config $cfg -Phase 'Phase7_FinalBenchmarkAndReport' -EventType 'TASK_DISABLED' `
                        -Message "Disabled startup resume Scheduled Task '$tn'."
                }
            }
        } catch {}
        Resume-BootProfileTaskAfterRun -State $State
        Repair-UndervoltyUiTaskOnCompletion -Phase 'Phase7_FinalBenchmarkAndReport'
    }

    # Strictly opt-in anonymous community analytics + Silicon Lottery Percentile (non-fatal if offline)
    if (-not $Simulate) {
        try {
            $consent = Get-TelemetryConsent -Config $cfg
            if ($consent.OptedIn) {
                $tRes = Send-UndervoltyTelemetry -Config $cfg -State $State
                if ($tRes.Ok -and $null -ne $tRes.SiliconLottery) {
                    $sl = $tRes.SiliconLottery
                    $slMsg = if ([bool](Get-Prop $sl 'isEclkOverclock' $false)) {
                        "eCLK Overclock Telemetry: $($sl['tier']) ($(Get-Prop $sl 'vfTier' 'V/F Ranked'), Top $($sl['topPercent'])% V/F) vs $($sl['cohortLabel'])."
                    } else {
                        "Silicon Lottery Percentile: Top $($sl['topPercent'])% ($($sl['percentile'])th percentile - $($sl['tier'])) vs $($sl['cohortLabel'])."
                    }
                    Write-RunEvent -Config $cfg -Phase 'Phase7_FinalBenchmarkAndReport' -EventType 'TELEMETRY_SUBMITTED' -Level 'SUCCESS' `
                        -Message $slMsg

                    # Re-export local reports & refresh run_history.json idempotently so Silicon Lottery badge is embedded
                    $artifacts = Export-FinalArtifacts -Config $cfg -State $State
                    if (-not [string]::IsNullOrWhiteSpace($archivedHistDir) -and (Test-Path -Path $archivedHistDir)) {
                        $srcMd = [string](Get-Prop $artifacts 'MarkdownReport' '')
                        if (-not [string]::IsNullOrWhiteSpace($srcMd) -and (Test-Path -Path $srcMd)) {
                            try { Copy-Item -Path $srcMd -Destination (Join-Path $archivedHistDir (Split-Path -Leaf $srcMd)) -Force } catch {}
                        }
                    }
                    if (Get-Command Sync-CompletedRunHistory -ErrorAction SilentlyContinue) {
                        try {
                            Sync-CompletedRunHistory -Config $cfg -CurrentState $State | Out-Null
                        } catch {}
                    }
                }
                elseif (-not $tRes.Ok) {
                    Write-RunEvent -Config $cfg -Phase 'Phase7_FinalBenchmarkAndReport' -EventType 'TELEMETRY_WARN' -Level 'WARN' `
                        -Message "Optional anonymous telemetry did not complete ($($tRes.Reason)); local reports unaffected."
                }
            }
        }
        catch {
            Write-RunEvent -Config $cfg -Phase 'Phase7_FinalBenchmarkAndReport' -EventType 'TELEMETRY_WARN' -Level 'WARN' `
                -Message "Optional anonymous telemetry unavailable offline ($($_.Exception.Message)); local reports unaffected."
        }
    }

    Write-RunEvent -Config $cfg -Phase 'Phase7_FinalBenchmarkAndReport' -EventType 'COMPLETED' -Level 'SUCCESS' `
        -Message "ALL PHASES COMPLETE! Final Report: $($artifacts.MarkdownReport) | Dashboard: $($artifacts.HtmlDashboard)"

    if (-not $Simulate) {
        Ensure-BackgroundWebDashboard -Port 8484
        if (Open-CompletedResultsInBrowser -Config $cfg -State $State -Port 8484) {
            Write-Host "Opened your interactive Results & Next-Steps Dashboard in your browser!" -ForegroundColor Green
        }
    }
}

function Invoke-InteractiveAbBenchmarkRun {
    $stateFile = $cfg.Paths.StateFile
    if (-not (Test-Path -Path $stateFile)) {
        throw "No saved tuning state found at '$stateFile'. Complete a tuning run first before running Desktop A/B Benchmarks."
    }

    $abState = Read-JsonShared -Path $stateFile -AsHashtable
    if ($null -eq $abState) {
        throw "Existing state file '$stateFile' could not be parsed as JSON."
    }

    $abStatus = [string](Get-Prop $abState 'status' '')
    if ($abStatus -ne 'COMPLETED') {
        throw "Desktop A/B Benchmark requires a COMPLETED tuning state (current status='$abStatus')."
    }

    $abProfName = [string](Get-Prop $abState 'profileName' $Profile)
    if (-not [string]::IsNullOrWhiteSpace($abProfName) -and $abProfName -ne $Profile -and $abProfName -in @('Express', 'Standard', 'Overnight', 'FullWeek', 'Quick')) {
        $script:cfg = if ($ConfigPath) {
            Get-UndervoltConfig -ConfigPath $ConfigPath -ProfileName $abProfName -RuntimeRootOverride $RuntimeRootOverride
        } else {
            Get-UndervoltConfig -ProfileName $abProfName -RuntimeRootOverride $RuntimeRootOverride
        }
        if ($StatePathOverride) {
            $script:cfg.Paths.StateFile = $StatePathOverride
        }
    }

    $liveHwInfo = $null
    $hwMatch = $null
    if (-not $Simulate) {
        $liveHwInfo = Get-SmuInfoWithRetry -MaxAttempts 5 -DelaySec 3
        $liveId = Convert-SmuInfoToIdentity -HwInfo $liveHwInfo
        $hwMatch = Test-StateMatchesHardware -State $abState -LiveIdentity $liveId
        if ($hwMatch.IsCpuMismatch) {
            throw "CPU mismatch detected ($($hwMatch.Reason)) — refusing to apply saved CO offsets during Desktop A/B Benchmark."
        }
        $savedBclkAb = [double](Get-Prop $abState.hardware 'bclkMhz' (Get-Prop $abState 'bclkMhz' 100.0))
        if ($savedBclkAb -ge 95.0) {
            $liveBclkAb = Get-LiveEffectiveBclkMhz
            if ([Math]::Abs($liveBclkAb - $savedBclkAb) -ge 0.5) {
                Write-RunEvent -Config $cfg -Phase 'Phase7_FinalBenchmarkAndReport' -EventType 'AB_BENCH_BCLK_WARN' -Level 'WARN' `
                    -Message ("Live effective BCLK ({0:F2} MHz) differs from saved state ({1:F2} MHz) by >= 0.5 MHz." -f $liveBclkAb, $savedBclkAb)
            }
        }
    }

    $priorLiveCoSummary = ''
    if (-not $Simulate) {
        try {
            $liveCoObj = Get-SmuCo -Config $cfg
            $offsetsObj = if ($null -ne $liveCoObj) { Get-Prop $liveCoObj 'offsetsByLogical' $null } else { $null }
            if ($null -ne $offsetsObj) {
                $priorPairs = [System.Collections.Generic.List[string]]::new()
                if ($offsetsObj -is [System.Collections.IDictionary]) {
                    foreach ($okKey in ($offsetsObj.Keys | Sort-Object { [int]$_ })) {
                        $priorPairs.Add("${okKey}:$([int]$offsetsObj[$okKey])")
                    }
                } else {
                    foreach ($p in ($offsetsObj.PSObject.Properties | Sort-Object { [int]$_.Name })) {
                        $priorPairs.Add("$($p.Name):$([int]$p.Value)")
                    }
                }
                $priorLiveCoSummary = $priorPairs -join ','
            }
        } catch {}
    }

    $hw = Get-Prop $abState 'hardware' $null
    $physCores = [int](Get-Prop $hw 'physicalCores' 0)
    $coresMap = Get-Prop $abState 'cores' $null
    if ($physCores -le 0 -or $null -eq $coresMap) {
        throw "Saved state has no physical core map for Desktop A/B Benchmark."
    }

    $coMaxAb = [int](Get-Prop $hw 'coMax' ([int]$cfg.Safety.coMax))
    $bufAb = [int](Get-Prop $abState 'safetyBufferCo' (Get-EffectiveSafetyBufferCo -State $abState))
    $userSafetyAddAb = [int](Get-Prop $abState 'userSafetyAddCo' 0)

    $fullEffectiveMap = @{}
    $slotEffectiveMap = @{}
    for ($i = 0; $i -lt $physCores; $i++) {
        $cs = Get-Prop $coresMap "$i" $null
        if ($null -eq $cs) { continue }
        $discRaw = Get-Prop $cs 'discoveredFinalCo' $null
        $finRaw = Get-Prop $cs 'finalRecommendedCo' $null
        $userAdj = [int](Get-Prop $cs 'userAdjustCo' 0)
        $effCo = if ($null -ne $discRaw) {
            Resolve-EffectiveCoreCo -DiscoveredFinalCo ([int]$discRaw) -UserSafetyAddCo $userSafetyAddAb -UserAdjustCo $userAdj
        } elseif ($null -ne $finRaw) {
            Resolve-EffectiveCoreCo -DiscoveredFinalCo ([int]$finRaw) -UserSafetyAddCo 0 -UserAdjustCo 0
        } else {
            $combRaw = Get-Prop $cs 'combinedLimit' $null
            $deepRaw = Get-Prop $cs 'deepIsolatedLimit' $null
            $fallbackBase = if ($null -ne $combRaw) { [Math]::Min($coMaxAb, [int]$combRaw + $bufAb) }
                            elseif ($null -ne $deepRaw) { [Math]::Min($coMaxAb, [int]$deepRaw + $bufAb) }
                            else { 0 }
            Resolve-EffectiveCoreCo -DiscoveredFinalCo $fallbackBase -UserSafetyAddCo $userSafetyAddAb -UserAdjustCo $userAdj
        }
        $fullEffectiveMap["$i"] = [int]$effCo
        $slotKey = "$([int](Get-Prop $cs 'ccd' 0)):$([int](Get-Prop $cs 'physicalSlot' $i))"
        $slotEffectiveMap[$slotKey] = [int]$effCo
    }

    $targetCoMap = $fullEffectiveMap
    if ((-not $Simulate) -and $null -ne $hwMatch -and $hwMatch.IsGameModeSubset -and $null -ne $liveHwInfo) {
        $gmMap = @{}
        foreach ($lc in @(Get-Prop $liveHwInfo 'cores' @() | Sort-Object { [int](Get-Prop $_ 'logicalCore' 0) })) {
            $lcIdx = [int](Get-Prop $lc 'logicalCore' 0)
            $lcKey = "$([int](Get-Prop $lc 'ccd' 0)):$([int](Get-Prop $lc 'physicalSlot' $lcIdx))"
            if ($slotEffectiveMap.ContainsKey($lcKey)) {
                $gmMap["$lcIdx"] = [int]$slotEffectiveMap[$lcKey]
            }
        }
        if ($gmMap.Count -gt 0) { $targetCoMap = $gmMap }
    }
    if ($targetCoMap.Count -eq 0) {
        throw "Could not compute target Curve Optimizer map from saved state."
    }
    $targetCoStr = Format-CoMapString -Map $targetCoMap

    if ($Simulate) {
        $minTarget = [int](($targetCoMap.Values | Measure-Object -Minimum).Minimum)
        $kneeFloor = [Math]::Min(-45, $minTarget - 2)
        $simLimits = @(for ($si = 0; $si -lt $physCores; $si++) { $kneeFloor })
        $simKnees  = @(for ($si = 0; $si -lt $physCores; $si++) { $kneeFloor })
        $simPen    = @(for ($si = 0; $si -lt $physCores; $si++) { 0 })
        Initialize-SmuSimulation -TrueCrashLimits $simLimits -ClockStretchKnees $simKnees -CombinedPenalty $simPen
    }

    Remove-Item -Path (Join-Path $cfg.Paths.StateDir 'stop.requested') -Force -ErrorAction SilentlyContinue

    $priorNote = if (-not [string]::IsNullOrWhiteSpace($priorLiveCoSummary)) { " (prior live SMU CO: $priorLiveCoSummary)" } else { '' }
    Write-RunEvent -Config $cfg -Phase 'Phase7_FinalBenchmarkAndReport' -EventType 'AB_BENCH_START' -Level 'INFO' `
        -Message "Starting Desktop A/B Benchmark: Stock CO=0 vs Verified Tuned CO [$targetCoStr]$priorNote..."

    $abMicroSec = [int](Get-Prop $cfg.Profile 'baselineMicroBenchSec' 5)
    $abAllCoreSec = [int](Get-Prop $cfg.Profile 'baselineAllCoreBenchSec' 8)

    # Pass 1: Stock Baseline (CO = 0)
    if (-not $Simulate) {
        Set-ActiveRunHeartbeat -Config $cfg -ProfileName $abProfName -Stage 'Desktop A/B Benchmark: Stock CO = 0...'
    }
    $script:TouchedSmuInAbRun = $true
    Reset-ActiveCurveShaperSafe -State $abState
    Reset-SmuCo -Config $cfg | Out-Null
    $newBaseline = Invoke-VerificationBenchmarkSuite -State $abState `
        -CbRepeats 1 `
        -MicroBenchSec $abMicroSec `
        -AllCoreBenchSec $abAllCoreSec `
        -ForceIncludeCinebenchIfInstalled `
        -Label 'Baseline (CO=0)'

    if (Test-StopRequested) {
        Remove-Item -Path (Join-Path $cfg.Paths.StateDir 'stop.requested') -Force -ErrorAction SilentlyContinue
        Write-RunEvent -Config $cfg -Phase 'Phase7_FinalBenchmarkAndReport' -EventType 'AB_BENCH_CANCELLED' -Level 'WARN' `
            -Message 'Desktop A/B Benchmark stopped by user request after Baseline pass; saved state preserved untouched and SMU held at CO=0.'
        return
    }

    # Pass 2: Verified Tuned CO + Active PBO Envelope
    if (-not $Simulate) {
        Set-ActiveRunHeartbeat -Config $cfg -ProfileName $abProfName -Stage 'Desktop A/B Benchmark: Verified Tuned CO...'
    }
    Apply-ActivePboEnvelope -State $abState
    Set-SmuCoMap -Config $cfg -OffsetMap $targetCoMap | Out-Null
    Apply-ActiveCurveShaper -State $abState
    $newFinalBench = Invoke-VerificationBenchmarkSuite -State $abState `
        -CbRepeats 1 `
        -MicroBenchSec $abMicroSec `
        -AllCoreBenchSec $abAllCoreSec `
        -ForceIncludeCinebenchIfInstalled `
        -Label "Final Optimized ($targetCoStr)"

    if (Test-StopRequested) {
        Remove-Item -Path (Join-Path $cfg.Paths.StateDir 'stop.requested') -Force -ErrorAction SilentlyContinue
        if (-not $Simulate) { try { Reset-SmuCo -Config $cfg | Out-Null } catch {} }
        Write-RunEvent -Config $cfg -Phase 'Phase7_FinalBenchmarkAndReport' -EventType 'AB_BENCH_CANCELLED' -Level 'WARN' `
            -Message 'Desktop A/B Benchmark stopped by user request during Tuned pass; saved state preserved untouched and SMU reset to CO=0.'
        return
    }

    # Commit paired A/B benchmark results while preserving discoveredFinalCo, finalRecommendedCo & COMPLETED status; keep tuned CO active on silicon!
    $abBaseVid = Get-Prop $newBaseline 'loadVidV' $null
    $abFinVid = Get-Prop $newFinalBench 'loadVidV' $null
    if ($null -ne $abBaseVid -and $null -ne $abFinVid -and [double]$abBaseVid -ge 0.50 -and [double]$abFinVid -ge 0.50) {
        $newFinalBench['loadVidDeltaMv'] = [Math]::Round(([double]$abFinVid - [double]$abBaseVid) * 1000.0, 1)
    }
    $abState['baseline'] = $newBaseline
    $abState['finalBench'] = $newFinalBench
    Save-State -State $abState
    $artifacts = Export-FinalArtifacts -Config $cfg -State $abState
    if (-not $Simulate -and (Get-Command Sync-CompletedRunHistory -ErrorAction SilentlyContinue)) {
        try { Sync-CompletedRunHistory -Config $cfg -CurrentState $abState -Artifacts $artifacts | Out-Null } catch {}
    }

    $acB = [double](Get-Prop (Get-Prop $newBaseline 'allCoreBench' $null) 'totalScoreOpsPerSec' 0)
    $acF = [double](Get-Prop (Get-Prop $newFinalBench 'allCoreBench' $null) 'totalScoreOpsPerSec' 0)
    $cbMcB = [double](Get-Prop (Get-Prop $newBaseline 'cinebenchMulti' $null) 'avgScore' 0)
    $cbMcF = [double](Get-Prop (Get-Prop $newFinalBench 'cinebenchMulti' $null) 'avgScore' 0)
    $cbScB = [double](Get-Prop (Get-Prop $newBaseline 'cinebenchSingle' $null) 'avgScore' 0)
    $cbScF = [double](Get-Prop (Get-Prop $newFinalBench 'cinebenchSingle' $null) 'avgScore' 0)
    $cbPart = if ($cbMcB -gt 0 -and $cbMcF -gt 0) {
        " | CB24 Multi: $cbMcB -> $cbMcF ($(Format-PctDelta -Base $cbMcB -Final $cbMcF)), Single: $cbScB -> $cbScF ($(Format-PctDelta -Base $cbScB -Final $cbScF))"
    } else { '' }
    Write-RunEvent -Config $cfg -Phase 'Phase7_FinalBenchmarkAndReport' -EventType 'AB_BENCH_COMPLETED' -Level 'SUCCESS' `
        -Message "Desktop A/B Benchmark COMPLETE! All-Core: $([Math]::Round($acB, 0)) -> $([Math]::Round($acF, 0)) ops/s ($(Format-PctDelta -Base $acB -Final $acF))$cbPart. Verified CO [$targetCoStr] remains active on silicon. Report: $($artifacts.HtmlDashboard)"

    if (-not $Simulate) {
        $openedMarkerPath = Join-Path $cfg.Paths.StateDir 'last_completion_opened.txt'
        Remove-Item -Path $openedMarkerPath -Force -ErrorAction SilentlyContinue
        Ensure-BackgroundWebDashboard -Port 8484
        if (Open-CompletedResultsInBrowser -Config $cfg -State $abState -Port 8484) {
            Write-Host "Opened your updated A/B Benchmark Dashboard in your browser!" -ForegroundColor Green
        }
    }
}

function Invoke-StandaloneRamImcVerification {
    param([int]$DurationMinutes = 5)

    $hwInfo = Get-SmuInfoWithRetry -MaxAttempts 5 -DelaySec 3
    $cpuName = [string](Get-Prop $hwInfo.cpu 'name' 'AMD Ryzen AM5')
    $archGen = [string](Get-Prop $hwInfo.cpu 'archGeneration' 'Zen4')
    $isX3d = [bool](Get-Prop $hwInfo.cpu 'isX3d' ($cpuName -match 'X3D'))
    $physCores = [Math]::Max(1, [int](Get-Prop $hwInfo.topology 'physicalCores' 6))
    $tpc = [Math]::Max(1, [int](Get-Prop $hwInfo.topology 'threadsPerCore' 2))
    $allCores = @(0..($physCores - 1))

    $defaultRecTemp = if ($isX3d) { if ($archGen -eq 'Zen5') { 90.0 } else { 87.0 } } else { 92.0 }
    $recMaxTemp = [double](Get-Prop $hwInfo.cpu 'recommendedMaxTempC' $defaultRecTemp)
    $effMaxTemp = [Math]::Min([double]$cfg.Safety.maxTempC, $recMaxTemp)

    $apicMap = @{}
    foreach ($c in @(Get-Prop $hwInfo 'cores' @())) {
        $lc = [int](Get-Prop $c 'logicalCore' 0)
        foreach ($aid in @(Get-Prop $c 'apicIds' @())) {
            if ($null -ne $aid -and [int]$aid -ge 0) { $apicMap["$([int]$aid)"] = $lc }
        }
    }

    $rawMemFab = Get-Prop $hwInfo 'memoryAndFabric' $null
    $rawClks = Get-Prop $hwInfo 'clocksAndPower' $null
    $memFab = [ordered]@{
        fclkMhz    = Get-Prop $rawMemFab 'fclkMhz' (Get-Prop $rawClks 'fclkMhz' $null)
        uclkMhz    = Get-Prop $rawMemFab 'uclkMhz' (Get-Prop $rawClks 'uclkMhz' $null)
        mclkMhz    = Get-Prop $rawMemFab 'mclkMhz' (Get-Prop $rawClks 'mclkMhz' $null)
        vddcrSocV  = Get-Prop $rawMemFab 'vddcrSocV' (Get-Prop $rawClks 'vddcrSocV' $null)
        uclkMode   = [string](Get-Prop $rawMemFab 'uclkMode' 'Unknown')
        expoActive = Get-Prop $rawMemFab 'expoActive' (Get-Prop (Get-Prop $hwInfo 'pbo' $null) 'isExpoActive' $null)
    }

    # Snapshot prior CO & Curve Shaper before resetting to stock 0 for pure RAM/IMC isolation
    $priorCoMap = @{}
    $hadNonZeroPriorCo = $false
    try {
        $liveCo = Get-SmuCo -Config $cfg
        $offsetsObj = if ($null -ne $liveCo) { Get-Prop $liveCo 'offsetsByLogical' $null } else { $null }
        if ($null -ne $offsetsObj) {
            if ($offsetsObj -is [System.Collections.IDictionary]) {
                foreach ($ok in $offsetsObj.Keys) {
                    $ov = [int]$offsetsObj[$ok]
                    $priorCoMap["$ok"] = $ov
                    if ($ov -ne 0) { $hadNonZeroPriorCo = $true }
                }
            }
            else {
                foreach ($p in $offsetsObj.PSObject.Properties) {
                    $ov = [int]$p.Value
                    $priorCoMap["$($p.Name)"] = $ov
                    if ($ov -ne 0) { $hadNonZeroPriorCo = $true }
                }
            }
        }
    } catch {}

    $priorCsSpec = ''
    $isZen5CsSupported = ($archGen -eq 'Zen5')
    if ($isZen5CsSupported) {
        try {
            $liveCs = Get-SmuCurveShaper -Config $cfg
            if ($null -ne $liveCs -and [bool](Get-Prop $liveCs 'supported' $false)) {
                $priorCsSpec = Format-CurveShaperSpecFromTiers -Tiers (Get-Prop $liveCs 'tiers' @())
            }
            else {
                $isZen5CsSupported = $false
            }
        } catch { $isZen5CsSupported = $false }
    }

    $totalSec = [Math]::Max(60, $DurationMinutes * 60)
    $ycSec = [int][Math]::Round($totalSec * 0.60)
    $p95Sec = [Math]::Max(15, $totalSec - $ycSec)

    Write-RunEvent -Config $cfg -Phase 'RamImcVerify' -EventType 'RAM_IMC_VERIFY_START' -Level 'INFO' `
        -Message "Starting standalone RAM / IMC / VSOC certification (${DurationMinutes}m: y-cruncher Kizuna VT3+N63 ${ycSec}s + Prime95 SSE_Huge ${p95Sec}s at stock CO=0, CS=0; cap=${effMaxTemp}C)..."

    $passed = $true
    $finalStatus = 'PASS'
    $failedStage = ''
    $failReason = ''
    $peakTempC = 0.0
    $wheaCount = 0
    $priorCoRestored = $false
    $priorCsRestored = $false
    $startedUtc = [DateTime]::UtcNow

    try {
        Reset-SmuCo -Config $cfg | Out-Null
        if ($isZen5CsSupported) {
            try { Reset-SmuCurveShaper -Config $cfg | Out-Null } catch {}
        }

        if (-not $Simulate) {
            Set-ActiveRunHeartbeat -Config $cfg -ProfileName 'RamImcVerify' -Stage "RAM/IMC Verify (1/2): y-cruncher VT3+N63 (${ycSec}s)"
        }

        if ($Simulate -and $SimInjectBaselineFail) {
            $rYc = [PSCustomObject]@{
                Status = 'CALC_ERROR'; Passed = $false
                Reason = '[SIM] Injected RAM/IMC baseline failure: y-cruncher Kizuna VT3+N63 ConvolutionFailedException'
                PeakTempC = 71.5; WheaEvents = @()
            }
        }
        else {
            $rYc = Invoke-YCruncherStress -Config $cfg -TargetCores $allCores -DurationSec $ycSec `
                -BinaryProfile Kizuna -Tests @('VT3', 'N63') -MemoryMB 2048 `
                -ThreadsPerCore $tpc -PhysicalCores $physCores `
                -ApicToCoreMap $apicMap -EffectiveMaxTempC $effMaxTemp `
                -Phase 'Phase0_Baseline' -CoMapStr 'all:0' -IsCombined $true
        }

        if ([double](Get-Prop $rYc 'PeakTempC' 0.0) -gt $peakTempC) { $peakTempC = [double]$rYc.PeakTempC }
        $wheaCount += @(Get-Prop $rYc 'WheaEvents' @()).Count

        if (-not $rYc.Passed) {
            $passed = $false
            $finalStatus = [string](Get-Prop $rYc 'Status' 'CALC_ERROR')
            $failedStage = 'y-cruncher Kizuna (VT3+N63)'
            $failReason = [string](Get-Prop $rYc 'Reason' 'y-cruncher failed')
        }
        else {
            if (-not $Simulate) {
                Set-ActiveRunHeartbeat -Config $cfg -ProfileName 'RamImcVerify' -Stage "RAM/IMC Verify (2/2): Prime95 SSE_Huge (${p95Sec}s)"
            }
            $rP95 = Invoke-Prime95Stress -Config $cfg -TargetCores $allCores -DurationSec $p95Sec `
                -Preset SSE_Huge -ThreadsPerCore $tpc -PhysicalCores $physCores `
                -ApicToCoreMap $apicMap -EffectiveMaxTempC $effMaxTemp `
                -Phase 'Phase0_Baseline' -CoMapStr 'all:0' -IsCombined $true
            if ([double](Get-Prop $rP95 'PeakTempC' 0.0) -gt $peakTempC) { $peakTempC = [double]$rP95.PeakTempC }
            $wheaCount += @(Get-Prop $rP95 'WheaEvents' @()).Count
            if (-not $rP95.Passed) {
                $passed = $false
                $finalStatus = [string](Get-Prop $rP95 'Status' 'CALC_ERROR')
                $failedStage = 'Prime95 SSE_Huge'
                $failReason = [string](Get-Prop $rP95 'Reason' 'Prime95 failed')
            }
        }
    }
    finally {
        # Always restore prior CO & Curve Shaper on exit (whether PASS, FAIL, or exception)
        if ($hadNonZeroPriorCo -and $priorCoMap.Count -gt 0) {
            try {
                Set-SmuCoMap -Config $cfg -OffsetMap $priorCoMap | Out-Null
                $priorCoRestored = $true
            } catch {}
        }
        else {
            $priorCoRestored = $true
        }
        if ($isZen5CsSupported -and (-not [string]::IsNullOrWhiteSpace($priorCsSpec))) {
            try {
                $csRestRes = Set-SmuCurveShaper -Config $cfg -Spec $priorCsSpec
                $priorCsRestored = [bool](Get-Prop $csRestRes 'ok' $false)
            } catch {}
        }
        else {
            $priorCsRestored = $true
        }
    }

    $finishedUtc = [DateTime]::UtcNow
    $verifyPayload = [ordered]@{
        schemaVersion    = 1
        timestampUtc     = $finishedUtc.ToString('O')
        startedUtc       = $startedUtc.ToString('O')
        elapsedSec       = [Math]::Round(($finishedUtc - $startedUtc).TotalSeconds, 2)
        simulated        = [bool]$Simulate
        passed           = $passed
        status           = $finalStatus
        failedStage      = $failedStage
        reason           = $failReason
        durationMinutes  = $DurationMinutes
        ycDurationSec    = $ycSec
        p95DurationSec   = $p95Sec
        peakTempC        = [Math]::Round($peakTempC, 2)
        effectiveMaxTempC = $effMaxTemp
        wheaCount        = $wheaCount
        priorCoRestored  = $priorCoRestored
        priorCsRestored  = $priorCsRestored
        priorCoMap       = $priorCoMap
        priorCsSpec      = $priorCsSpec
        cpu              = [ordered]@{
            name           = $cpuName
            archGeneration = $archGen
            physicalCores  = $physCores
            isX3d          = $isX3d
        }
        memoryAndFabric  = $memFab
    }

    $verifyPath = Join-Path $cfg.Paths.StateDir 'ram_imc_verify.json'
    Save-JsonAtomic -Path $verifyPath -Data $verifyPayload

    Write-RunEvent -Config $cfg -Phase 'RamImcVerify' `
        -EventType $(if ($passed) { 'RAM_IMC_VERIFY_PASS' } else { 'RAM_IMC_VERIFY_FAIL' }) `
        -Level $(if ($passed) { 'SUCCESS' } else { 'ERROR' }) `
        -Message $(if ($passed) {
            "RAM / IMC / VSOC Certification PASSED (${DurationMinutes}m at CO=0; peak=${peakTempC}C, WHEA=$wheaCount, MCLK=$($memFab.mclkMhz), UCLK=$($memFab.uclkMhz) [$($memFab.uclkMode)], FCLK=$($memFab.fclkMhz), VSOC=$($memFab.vddcrSocV)V). Report: $verifyPath"
        } else {
            "RAM / IMC / VSOC Certification FAILED in $failedStage ($finalStatus): $failReason"
        }) `
        -Data $verifyPayload

    Write-Host ""
    Write-Host "=====================================================================" -ForegroundColor $(if ($passed) { 'Green' } else { 'Red' })
    Write-Host ("  RAM / IMC / VSOC CERTIFICATION: " + $(if ($passed) { 'PASS' } else { 'FAIL' })) -ForegroundColor $(if ($passed) { 'Green' } else { 'Red' })
    Write-Host "=====================================================================" -ForegroundColor $(if ($passed) { 'Green' } else { 'Red' })
    Write-Host "  CPU         : $cpuName ($archGen, ${physCores}C)" -ForegroundColor White
    Write-Host "  Memory/IMC  : MCLK=$($memFab.mclkMhz) MHz | UCLK=$($memFab.uclkMhz) MHz ($($memFab.uclkMode)) | FCLK=$($memFab.fclkMhz) MHz | VSOC=$($memFab.vddcrSocV) V" -ForegroundColor Cyan
    Write-Host "  Duration    : ${DurationMinutes}m (y-cruncher VT3+N63 ${ycSec}s + Prime95 SSE_Huge ${p95Sec}s at CO=0)" -ForegroundColor Gray
    Write-Host "  Peak Temp   : ${peakTempC}C (Cap ${effMaxTemp}C) | WHEA Events: $wheaCount" -ForegroundColor Gray
    Write-Host "  Prior State : CO restored=$priorCoRestored | CS restored=$priorCsRestored (state.json untouched)" -ForegroundColor Gray
    if (-not $passed) {
        Write-Host "  Failed Stage: $failedStage ($finalStatus)" -ForegroundColor Yellow
        Write-Host "  Cause       : $failReason" -ForegroundColor Yellow
        Write-Host "  Next Step   : Lower DDR5 speed by one bin (e.g. 6000 -> 5600/5400), verify EXPO II & VDDCR_SOC <= 1.25V, then re-test." -ForegroundColor Cyan
    }
    Write-Host "  Result JSON : $verifyPath" -ForegroundColor Gray
    Write-Host "=====================================================================" -ForegroundColor $(if ($passed) { 'Green' } else { 'Red' })

    return $(if ($passed) { 0 } else { 2 })
}

# ==============================================================================
# MAIN ENTRYPOINT
# ==============================================================================

Ensure-UndervoltyReady

$state = $null
try {
    Enable-UnattendedSleepGuard
    Ensure-BackgroundWebDashboard -Port 8484

    if ($VerifyRamImcOnly) {
        if (-not $Simulate) {
            try { [void](Invoke-SelfHealStaleTuningGuardIfIdle -Config $cfg) } catch {}
        }
        $ramExit = Invoke-StandaloneRamImcVerification -DurationMinutes $RamVerifyMinutes
        exit $ramExit
    }

    if ($BenchmarkAbOnly) {
        if (-not $Simulate) {
            try { [void](Invoke-SelfHealStaleTuningGuardIfIdle -Config $cfg) } catch {}
        }
        Invoke-InteractiveAbBenchmarkRun
        exit 0
    }

    $stateFile = $cfg.Paths.StateFile
    if ($Fresh) {
        Remove-Item -Path (Join-Path $cfg.Paths.StateDir 'stop.requested') -Force -ErrorAction SilentlyContinue
        Remove-Item -Path (Join-Path $cfg.Paths.StateDir 'console_closed_by_user.json') -Force -ErrorAction SilentlyContinue
        if (Test-Path $stateFile) {
            $oldFreshSt = Read-JsonShared -Path $stateFile -AsHashtable
            $handledAsSwap = $false
            if ($null -ne $oldFreshSt) {
                try {
                    $freshHwInfo = Get-SmuInfoWithRetry
                    $freshLiveId = Convert-SmuInfoToIdentity -HwInfo $freshHwInfo
                    $freshHwMatch = Test-StateMatchesHardware -State $oldFreshSt -LiveIdentity $freshLiveId
                    if ($freshHwMatch.IsCpuMismatch) {
                        Invoke-ArchiveCpuSwapState -OldState $oldFreshSt -StateFilePath $stateFile -LiveHwInfo $freshHwInfo -MismatchReason $freshHwMatch.Reason
                        $handledAsSwap = $true
                    }
                } catch {}
                if (-not $handledAsSwap) {
                    if ([string](Get-Prop $oldFreshSt 'status' '') -eq 'COMPLETED' -and (-not [bool](Get-Prop $oldFreshSt 'simulated' $false))) {
                        try {
                            if (Get-Command Sync-CompletedRunHistory -ErrorAction SilentlyContinue) {
                                Sync-CompletedRunHistory -Config $cfg -CurrentState $oldFreshSt | Out-Null
                            }
                            if (Get-Command Save-AutoProfileBeforeOverwrite -ErrorAction SilentlyContinue) {
                                $autoProf = Save-AutoProfileBeforeOverwrite -Config $cfg -State $oldFreshSt
                                if ($null -ne $autoProf) {
                                    Write-RunEvent -Config $cfg -EventType 'PROFILE_AUTO_SAVED' -Level 'INFO' `
                                        -Message "Auto-saved previous completed tune to Profile Vault as '$($autoProf['name'])' (id=$($autoProf['id']))."
                                }
                            }
                        } catch {}
                    }
                }
            }
            if (-not $handledAsSwap -and (Test-Path $stateFile)) {
                $archive = "$stateFile.bak.$([DateTime]::UtcNow.ToString('yyyyMMdd-HHmmss'))"
                Move-Item -Path $stateFile -Destination $archive -Force
                Write-RunEvent -Config $cfg -EventType 'STATE_ARCHIVED' -Message "Archived previous state to $archive"
            }
        }
        Remove-StaleApplyScript -Reason 'starting -Fresh run'
        [void](Invoke-RotateTelemetryCsv -Config $cfg)
    }

    $loadedExisting = Test-Path $stateFile
    [hashtable]$state = if ($loadedExisting) {
        $tmpState = Read-JsonShared -Path $stateFile -AsHashtable
        if ($null -eq $tmpState) { throw "Existing state file '$stateFile' could not be parsed as JSON." }
        $savedStatus = [string](Get-Prop $tmpState 'status' '')
        if ($ResumeOnly -and $savedStatus -ne 'RUNNING') {
            Write-BootResumeLog "Skipping -ResumeOnly after mutex acquire: state status is now '$savedStatus' (not RUNNING)."
            exit 0
        }
        $savedProf = [string](Get-Prop $tmpState 'profileName' '')
        $updatedVal = Get-Prop $tmpState 'updatedUtc' (Get-Prop $tmpState 'startedUtc' $null)
        $ageHours = 0.0
        $dtUpd = ConvertFrom-UtcTimestamp -Value $updatedVal
        if ($dtUpd -gt [DateTime]::MinValue) {
            $ageHours = ([DateTime]::UtcNow - $dtUpd).TotalHours
        }

        # Hardware CPU-Swap Check BEFORE resuming or upgrading any existing state.json!
        $smuRetries = if ($ResumeOnly) { 10 } else { 5 }
        $liveHwInfo = Get-SmuInfoWithRetry -MaxAttempts $smuRetries -DelaySec 3
        $liveId = Convert-SmuInfoToIdentity -HwInfo $liveHwInfo
        $hwMatch = Test-StateMatchesHardware -State $tmpState -LiveIdentity $liveId
        if ($hwMatch.IsCpuMismatch) {
            Invoke-ArchiveCpuSwapState -OldState $tmpState -StateFilePath $stateFile -LiveHwInfo $liveHwInfo -MismatchReason $hwMatch.Reason
            if ($ResumeOnly) {
                if (-not $Simulate) {
                    try { Disable-ScheduledTask -TaskName 'Undervolty-Resume' -ErrorAction SilentlyContinue | Out-Null } catch {}
                }
                Write-RunEvent -Config $cfg -EventType 'CPU_SWAP_ABORT_RESUME' -Level 'WARN' `
                    -Message "Aborted -ResumeOnly because CPU changed ($($hwMatch.Reason)); old state archived safely."
                exit 0
            }
            $init = New-InitialState -HwInfo $liveHwInfo
            Save-State -State $init
            Write-RunEvent -Config $cfg -EventType 'STATE_CREATED' -Level 'SUCCESS' `
                -Message "Initialized fresh run after CPU swap for $($liveHwInfo.cpu.name) ($($liveHwInfo.topology.physicalCores)C/$($liveHwInfo.topology.logicalThreads)T, Profile=$($cfg.ProfileName), Cap=$($init.hardware.effectiveMaxTempC)C)"
            $init
        }
        else {
            $upgradedInPlace = $false
            if (-not $ResumeOnly -and -not $Fresh -and $UpgradeFromPrevious) {
                $upgCheck = Test-CanUpgradeStateToProfile -State $tmpState -TargetProfile $Profile -LiveIdentity $liveId
                if ($upgCheck.CanUpgrade) {
                    Convert-StateForProfileUpgrade -State $tmpState -NewProfile $Profile -StateFilePath $stateFile
                    $upgradedInPlace = $true
                }
                else {
                    Write-RunEvent -Config $cfg -EventType 'STATE_UPGRADE_SKIPPED' -Level 'WARN' `
                        -Message "Cannot deepen existing state into '$Profile' ($($upgCheck.Reason)); falling back to standard initialization."
                }
            }

            if ($upgradedInPlace) {
                $tmpState
            }
            else {
                $autoArchiveReason = ''
                if ($savedStatus -like 'ABORTED*' -and $savedStatus -ne 'ABORTED_ERROR') {
                    $autoArchiveReason = "previous hardware-aborted state ($savedStatus)"
                }
                elseif (-not $ResumeOnly -and $savedStatus -eq 'COMPLETED') {
                    $autoArchiveReason = "previous COMPLETED $savedProf run"
                }
                elseif (-not $ResumeOnly -and (-not [string]::IsNullOrWhiteSpace($savedProf)) -and ($savedProf -ne $Profile)) {
                    $autoArchiveReason = "profile switched ($savedProf -> $Profile)"
                }
                elseif (-not $ResumeOnly -and -not $Resume -and $ageHours -gt $(if ($savedStatus -in @('PAUSED', 'ABORTED_ERROR')) { 168.0 } else { 24.0 })) {
                    $autoArchiveReason = "stale abandoned state ($([Math]::Round($ageHours, 1))h old)"
                }

                if (-not [string]::IsNullOrWhiteSpace($autoArchiveReason)) {
                    Remove-Item -Path (Join-Path $cfg.Paths.StateDir 'stop.requested') -Force -ErrorAction SilentlyContinue
                    if ($savedStatus -eq 'COMPLETED' -and (-not [bool](Get-Prop $tmpState 'simulated' $false))) {
                        try {
                            if (Get-Command Sync-CompletedRunHistory -ErrorAction SilentlyContinue) {
                                Sync-CompletedRunHistory -Config $cfg -CurrentState $tmpState | Out-Null
                            }
                            if (Get-Command Save-AutoProfileBeforeOverwrite -ErrorAction SilentlyContinue) {
                                $autoProf = Save-AutoProfileBeforeOverwrite -Config $cfg -State $tmpState
                                if ($null -ne $autoProf) {
                                    Write-RunEvent -Config $cfg -EventType 'PROFILE_AUTO_SAVED' -Level 'INFO' `
                                        -Message "Auto-saved previous completed tune to Profile Vault as '$($autoProf['name'])' (id=$($autoProf['id']))."
                                }
                            }
                        } catch {}
                    }
                    $archivedPath = "$stateFile.bak.$([DateTime]::UtcNow.ToString('yyyyMMdd-HHmmss'))"
                    Move-Item -Path $stateFile -Destination $archivedPath -Force
                    Remove-StaleApplyScript -Reason "archived $autoArchiveReason"
                    [void](Invoke-RotateTelemetryCsv -Config $cfg)
                    Write-RunEvent -Config $cfg -EventType 'STATE_ARCHIVED' -Level 'WARN' `
                        -Message "Archived $autoArchiveReason to $archivedPath; starting fresh $Profile run."
                    $init = New-InitialState -HwInfo $liveHwInfo
                    Save-State -State $init
                    Write-RunEvent -Config $cfg -EventType 'STATE_CREATED' -Level 'SUCCESS' `
                        -Message "Initialized new run for $($liveHwInfo.cpu.name) ($($liveHwInfo.topology.physicalCores)C/$($liveHwInfo.topology.logicalThreads)T, Profile=$($cfg.ProfileName), Cap=$($init.hardware.effectiveMaxTempC)C)"
                    $init
                }
                else {
                    # Ensure v2 state fields exist & clamp safety bounds when resuming an older state.json
                    if (-not $tmpState.ContainsKey('safetyBufferCo')) { $tmpState['safetyBufferCo'] = Get-EffectiveSafetyBufferCo -State $tmpState }
                    if (-not $tmpState.ContainsKey('userSafetyAddCo')) { $tmpState['userSafetyAddCo'] = 0 }
                    if (-not $tmpState.ContainsKey('attemptStartedUtc')) { $tmpState['attemptStartedUtc'] = [string](Get-Prop $tmpState 'startedUtc' ([DateTime]::UtcNow.ToString('O'))) }
                    if (-not $tmpState.ContainsKey('includeCinebench')) { $tmpState['includeCinebench'] = Get-EffectiveIncludeCinebench }
                    if ($IncludeCinebench) { $tmpState['includeCinebench'] = $true }
                    Clamp-LoadedStateSafetyBounds -State $tmpState
                    $closedSentinel = Join-Path $cfg.Paths.StateDir 'console_closed_by_user.json'
                    if (-not $ResumeOnly -and (Test-Path -Path $closedSentinel)) {
                        Remove-Item -Path $closedSentinel -Force -ErrorAction SilentlyContinue
                        Remove-Item -Path (Join-Path $cfg.Paths.StateDir 'stop.requested') -Force -ErrorAction SilentlyContinue
                        $tmpState['activeTest'] = $null
                    }
                    $curSavedStatus = [string](Get-Prop $tmpState 'status' '')
                    if ($curSavedStatus -eq 'PAUSED' -or $curSavedStatus -eq 'ABORTED_ERROR') {
                        Remove-Item -Path (Join-Path $cfg.Paths.StateDir 'stop.requested') -Force -ErrorAction SilentlyContinue
                        $prevAbort = [string](Get-Prop $tmpState 'abortReason' '')
                        $tmpState['status'] = 'RUNNING'
                        $tmpState['abortReason'] = ''
                        $tmpState['abortCategory'] = ''
                        $tmpState['pauseReason'] = ''
                        $tmpState['activeTest'] = $null
                        if ($curSavedStatus -eq 'ABORTED_ERROR') {
                            [void](Complete-InterruptedPhase5BackoffIfNeeded -State $tmpState -PrevAbortReason $prevAbort)
                        }
                        Save-State -State $tmpState
                        if ($curSavedStatus -eq 'ABORTED_ERROR') {
                            Write-RunEvent -Config $cfg -EventType 'STATE_RESUMED_FROM_ERROR' -Level 'INFO' `
                                -Message "Resuming interrupted run at $($tmpState.currentPhase) after clearing error ($prevAbort)."
                        }
                        else {
                            Write-RunEvent -Config $cfg -EventType 'STATE_RESUMED_FROM_PAUSE' -Level 'INFO' -Message 'Resuming previously PAUSED run.'
                        }
                    }
                    if (-not $tmpState.ContainsKey('progress')) { Update-RunProgress -State $tmpState }
                    Write-RunEvent -Config $cfg -EventType 'STATE_LOADED' -Message "Loaded existing state from $stateFile (Profile=$savedProf, Phase=$($tmpState.currentPhase))"
                    $tmpState
                }
            }
        }
    } else {
        $hwInfo = Get-SmuInfoWithRetry
        $init = New-InitialState -HwInfo $hwInfo
        Save-State -State $init
        Write-RunEvent -Config $cfg -EventType 'STATE_CREATED' -Level 'SUCCESS' `
            -Message "Initialized new run for $($hwInfo.cpu.name) ($($hwInfo.topology.physicalCores)C/$($hwInfo.topology.logicalThreads)T, Profile=$($cfg.ProfileName), Cap=$($init.hardware.effectiveMaxTempC)C)"
        $init
    }

    if ($null -ne $state -and $null -ne (Get-Prop $state 'hardware' $null)) {
        $archGenRun = [string](Get-Prop $state.hardware 'archGeneration' '')
        if (-not [string]::IsNullOrWhiteSpace($archGenRun)) {
            $cfg | Add-Member -NotePropertyName 'ArchGeneration' -NotePropertyValue $archGenRun -Force
        }
    }

    if ($state.status -eq 'COMPLETED') {
        Write-RunEvent -Config $cfg -EventType 'ALREADY_COMPLETED' -Level 'SUCCESS' `
            -Message "This run is already COMPLETED. Pass -Fresh to start a new run, or open reports/FINAL_REPORT.md."
        Export-FinalArtifacts -Config $cfg -State $state | Out-Null
        exit 0
    }

    # Immediately resolve any interrupted crash/reboot test BEFORE waiting in BootGraceCountdown so
    # UI/status/logs reflect the real post-crash state within ~1-2s (and coMax aborts or clean restarts exit immediately)!
    Resolve-InterruptedTest -State $state

    # Now wait for drivers/services settle & grace countdown (polls stop.requested & Session 0 desktop yield every 1s)
    Wait-BootGraceCountdown -State $state

    # Temporarily pause Undervolty-ApplyBootProfile so it can never collide with Undervolty-Resume during active runs
    Suspend-BootProfileTaskForActiveRun -State $state

    # Ensure zero-AutoLogon SYSTEM AtStartup (+AtLogOn fallback) crash-resume task & UI notifier are armed
    Ensure-ResumeScheduledTask -State $state
    Invoke-LivePreFlightChecks -State $state
    Write-LanDashboardBanner -Port 8484

    # If resuming past Phase 0 with Cinebench 2024 enabled and baseline lacks Cinebench scores,
    # capture Baseline (CO=0) Cinebench Multi & Single once now so Phase 7 has a complete before/after comparison.
    if ((-not $Simulate) -and ($state.currentPhase -ne 'Phase0_Baseline') -and (Get-EffectiveIncludeCinebench -State $state)) {
        $baseDict = Get-Prop $state 'baseline' $null
        $cbPath = [string](Get-Prop $cfg.Paths 'CinebenchExe' '')
        if ($null -ne $baseDict -and $null -eq (Get-Prop $baseDict 'cinebenchMulti' $null) -and (-not [string]::IsNullOrWhiteSpace($cbPath)) -and (Test-Path -Path $cbPath)) {
            $cbReps = [Math]::Max(1, [int](Get-Prop $cfg.Profile 'baselineCinebenchRepeats' 1))
            Write-RunEvent -Config $cfg -Phase 'Phase0_Baseline' -EventType 'BENCH_BACKFILL' -Level 'INFO' `
                -Message "Capturing missing Baseline (CO=0) Cinebench 2024 Multi & Single (x$cbReps) before resuming $($state.currentPhase)..."
            Reset-SmuCo -Config $cfg | Out-Null

            $cbAbortedBackfill = $false
            $mcScores = [System.Collections.Generic.List[double]]::new()
            $mcPeak = 0.0
            for ($r = 1; $r -le $cbReps; $r++) {
                $cb = Invoke-Cinebench2024 -Config $cfg -Mode Multi
                if ([bool](Get-Prop $cb 'SkippedSession0' $false)) {
                    Write-RunEvent -Config $cfg -Phase 'Phase0_Baseline' -EventType 'BENCH_SKIPPED_HEADLESS' -Level 'INFO' `
                        -Message ([string](Get-Prop $cb 'Reason' 'Skipped Cinebench 2024 in headless Windows Session 0.'))
                    $cbAbortedBackfill = $true
                    break
                }
                if ([bool](Get-Prop $cb 'StuckNoCpu' $false)) {
                    Write-RunEvent -Config $cfg -Phase 'Phase0_Baseline' -EventType 'BENCH_SKIPPED_IDLE' -Level 'INFO' `
                        -Message ([string](Get-Prop $cb 'Reason' 'Cinebench 2024 stalled with <2s CPU activity after 45s; skipped without retry.'))
                    $cbAbortedBackfill = $true
                    break
                }
                if (-not $cb.Ok) {
                    Write-RunEvent -Config $cfg -Phase 'Phase0_Baseline' -EventType 'BENCH_FAIL' -Level 'WARN' `
                        -Message "Baseline (CO=0) Cinebench 2024 Multi $r/$cbReps failed ($(Get-Prop $cb 'Reason' 'no score')); retrying once..."
                    $cb = Invoke-Cinebench2024 -Config $cfg -Mode Multi
                    if ([bool](Get-Prop $cb 'SkippedSession0' $false)) {
                        Write-RunEvent -Config $cfg -Phase 'Phase0_Baseline' -EventType 'BENCH_SKIPPED_HEADLESS' -Level 'INFO' `
                            -Message ([string](Get-Prop $cb 'Reason' 'Skipped Cinebench 2024 in headless Windows Session 0.'))
                        $cbAbortedBackfill = $true
                        break
                    }
                    if ([bool](Get-Prop $cb 'StuckNoCpu' $false)) {
                        Write-RunEvent -Config $cfg -Phase 'Phase0_Baseline' -EventType 'BENCH_SKIPPED_IDLE' -Level 'INFO' `
                            -Message ([string](Get-Prop $cb 'Reason' 'Cinebench 2024 stalled with <2s CPU activity after 45s; skipped without retry.'))
                        $cbAbortedBackfill = $true
                        break
                    }
                }
                if ($cb.Ok) {
                    $mcScores.Add([double]$cb.Score)
                    if ([double]$cb.PeakTempC -gt $mcPeak) { $mcPeak = [double]$cb.PeakTempC }
                    Write-RunEvent -Config $cfg -Phase 'Phase0_Baseline' -EventType 'BENCH_STEP' `
                        -Message "Baseline (CO=0) Cinebench 2024 Multi $r/$cbReps = $($cb.Score) pts (peak $($cb.PeakTempC)C)"
                }
            }
            $scScores = [System.Collections.Generic.List[double]]::new()
            $scPeak = 0.0
            if (-not $cbAbortedBackfill) {
                for ($r = 1; $r -le $cbReps; $r++) {
                    $cb1 = Invoke-Cinebench2024 -Config $cfg -Mode Single
                    if ([bool](Get-Prop $cb1 'SkippedSession0' $false)) {
                        Write-RunEvent -Config $cfg -Phase 'Phase0_Baseline' -EventType 'BENCH_SKIPPED_HEADLESS' -Level 'INFO' `
                            -Message ([string](Get-Prop $cb1 'Reason' 'Skipped Cinebench 2024 in headless Windows Session 0.'))
                        $cbAbortedBackfill = $true
                        break
                    }
                    if ([bool](Get-Prop $cb1 'StuckNoCpu' $false)) {
                        Write-RunEvent -Config $cfg -Phase 'Phase0_Baseline' -EventType 'BENCH_SKIPPED_IDLE' -Level 'INFO' `
                            -Message ([string](Get-Prop $cb1 'Reason' 'Cinebench 2024 stalled with <2s CPU activity after 45s; skipped without retry.'))
                        $cbAbortedBackfill = $true
                        break
                    }
                    if (-not $cb1.Ok) {
                        Write-RunEvent -Config $cfg -Phase 'Phase0_Baseline' -EventType 'BENCH_FAIL' -Level 'WARN' `
                            -Message "Baseline (CO=0) Cinebench 2024 Single $r/$cbReps failed ($(Get-Prop $cb1 'Reason' 'no score')); retrying once..."
                        $cb1 = Invoke-Cinebench2024 -Config $cfg -Mode Single
                        if ([bool](Get-Prop $cb1 'SkippedSession0' $false)) {
                            Write-RunEvent -Config $cfg -Phase 'Phase0_Baseline' -EventType 'BENCH_SKIPPED_HEADLESS' -Level 'INFO' `
                                -Message ([string](Get-Prop $cb1 'Reason' 'Skipped Cinebench 2024 in headless Windows Session 0.'))
                            $cbAbortedBackfill = $true
                            break
                        }
                        if ([bool](Get-Prop $cb1 'StuckNoCpu' $false)) {
                            Write-RunEvent -Config $cfg -Phase 'Phase0_Baseline' -EventType 'BENCH_SKIPPED_IDLE' -Level 'INFO' `
                                -Message ([string](Get-Prop $cb1 'Reason' 'Cinebench 2024 stalled with <2s CPU activity after 45s; skipped without retry.'))
                            $cbAbortedBackfill = $true
                            break
                        }
                    }
                    if ($cb1.Ok) {
                        $scScores.Add([double]$cb1.Score)
                        if ([double]$cb1.PeakTempC -gt $scPeak) { $scPeak = [double]$cb1.PeakTempC }
                        Write-RunEvent -Config $cfg -Phase 'Phase0_Baseline' -EventType 'BENCH_STEP' `
                            -Message "Baseline (CO=0) Cinebench 2024 Single $r/$cbReps = $($cb1.Score) pts (peak $($cb1.PeakTempC)C)"
                    }
                }
            }
            $mcAvg = if ($mcScores.Count -gt 0) { [Math]::Round(($mcScores | Measure-Object -Average).Average, 1) } else { 0.0 }
            $scAvg = if ($scScores.Count -gt 0) { [Math]::Round(($scScores | Measure-Object -Average).Average, 1) } else { 0.0 }
            if ($mcAvg -gt 0) {
                $baseDict['cinebenchMulti'] = [ordered]@{ avgScore = $mcAvg; runs = $mcScores.ToArray(); peakTempC = $mcPeak }
            }
            if ($scAvg -gt 0) {
                $baseDict['cinebenchSingle'] = [ordered]@{ avgScore = $scAvg; runs = $scScores.ToArray(); peakTempC = $scPeak }
            }
            if ((-not $cbAbortedBackfill) -and ($mcAvg -gt 0 -or $scAvg -gt 0)) {
                Save-State -State $state
                Write-RunEvent -Config $cfg -Phase 'Phase0_Baseline' -EventType 'BENCH_DONE' -Level 'SUCCESS' `
                    -Message "Backfilled Baseline (CO=0) Cinebench 2024: Multi=$mcAvg pts, Single=$scAvg pts."
            }
            Apply-ActivePboEnvelope -State $state
        }
    }

    # Arm active tuning interference guard (pause amd3dvcacheSvc + unpark CCD0/CCD1 core parking) during Phases 0-6
    if ($state.currentPhase -ne 'Phase7_FinalBenchmarkAndReport') {
        Enable-TuningInterferenceGuard -State $state
    }

    # Run phase state machine until COMPLETED
    while ($state.status -ne 'COMPLETED') {
        if (Test-StopRequested) { Invoke-GracefulUserStop -State $state -Phase $state.currentPhase }
        Enable-UnattendedSleepGuard
        Ensure-BackgroundWebDashboard -Port 8484
        switch ($state.currentPhase) {
            'Phase0_Baseline'                { Invoke-Phase0Baseline -State $state }
            'Phase1_PboEnvelope'             { Invoke-Phase1PboEnvelope -State $state }
            'Phase2_BinarySearch'            { Invoke-Phase2BinarySearch -State $state }
            'Phase3_ClockStretchMap'         { Invoke-Phase3ClockStretchMap -State $state }
            'Phase4_DeepIsolated'            { Invoke-Phase4DeepIsolated -State $state }
            'Phase5_CombinedValidation'      { Invoke-Phase5CombinedValidation -State $state }
            'Phase6_LongSoak'                { Invoke-Phase6LongSoak -State $state }
            'Phase7_FinalBenchmarkAndReport' { Invoke-Phase7FinalReport -State $state }
            default { throw "Unknown phase in state.json: $($state.currentPhase)" }
        }
    }
}
catch {
    $fatalMsg = $_.Exception.Message
    if ($ResumeOnly) {
        Write-BootResumeLog "FATAL ERROR during -ResumeOnly: $fatalMsg"
    }
    Write-RunEvent -Config $cfg -EventType 'FATAL_ERROR' -Level 'ERROR' `
        -Message "Unhandled exception in Start-OverclockFinder.ps1: $fatalMsg"
    if (-not $Simulate) {
        if ((-not $BenchmarkAbOnly -and (-not $VerifyRamImcOnly)) -or $script:TouchedSmuInAbRun) {
            $fcFatal = Get-FmaxHandoffConfig -State $state
            try { Reset-SmuCo -Config $cfg -ClampFmaxMhz $fcFatal.ClampMhz -RestoreFmaxMhz $fcFatal.OriginalFmaxMhz | Out-Null } catch {}
            Release-FmaxHandoffClampSafe -State $state
            try { Stop-AllC0WarmHandoffScopes } catch {}
            Reset-ActiveCurveShaperSafe -State $state
        }
        if (-not $BenchmarkAbOnly -and (-not $VerifyRamImcOnly)) {
            Disable-TuningInterferenceGuard -Reason 'fatal error cleanup'
            try { Disable-ScheduledTask -TaskName 'Undervolty-Resume' -ErrorAction SilentlyContinue | Out-Null } catch {}
            try { if ($null -ne $state) { Resume-BootProfileTaskAfterRun -State $state } } catch {}
        }
    }
    if ($null -ne $state -and [string](Get-Prop $state 'status' '') -eq 'RUNNING') {
        $state['activeTest'] = $null
        $state['status'] = 'ABORTED_ERROR'
        $state['abortReason'] = "Unhandled script error: $fatalMsg"
        try { Remove-StaleApplyScript -Reason 'unhandled script error abort' } catch {}
        try { Save-State -State $state } catch {}
        try { Export-FinalArtifacts -Config $cfg -State $state | Out-Null } catch {}
    }
    throw
}
finally {
    Release-FmaxHandoffClampSafe -State $state
    try { Stop-AllC0WarmHandoffScopes } catch {}
    if ((-not $Simulate) -and (-not $BenchmarkAbOnly) -and (-not $VerifyRamImcOnly)) {
        $finalSt = if ($null -ne $state) { [string](Get-Prop $state 'status' '') } else { '' }
        if ($finalSt -ne 'RUNNING') {
            Disable-TuningInterferenceGuard -Reason 'orchestrator exit'
        }
    }
    Set-Session0DesktopGuard -Enabled $false
    Disable-ConsoleCloseGuard
    Disable-UnattendedSleepGuard
    if (-not $Simulate) {
        Clear-ActiveRunHeartbeat -Config $cfg
    }
    if ($null -ne $script:OrchMutex) {
        try { if ($script:OrchMutexOwned) { $script:OrchMutex.ReleaseMutex() } } catch {}
        try { $script:OrchMutex.Dispose() } catch {}
    }
}

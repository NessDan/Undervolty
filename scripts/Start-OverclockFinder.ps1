#Requires -Version 7.0
<#
.SYNOPSIS
    Automated 7-day AMD Ryzen Per-Core Overclock & Undervolt Finder (PBO2 + Per-Core CO + Boost/Limits).

.DESCRIPTION
    Crash-resilient 7-phase optimization state machine:
      Phase 0 - Hardware Characterization & Baseline Benchmarks (CO=0)
      Phase 1 - PBO Power/Current/Boost (PPT/TDC/EDC/FMax) Envelope Sweep
      Phase 2 - Isolated Per-Core Binary Search (Fast Rough Stability Frontier)
      Phase 3 - Per-Core Clock-Stretching & Peak-Performance Knee Mapping
      Phase 4 - Deep Isolated Per-Core Multi-Workload Gauntlet (1-Unit Precision)
      Phase 5 - Combined All-Core Interaction & Partial-Load Sweep
      Phase 6 - Long Multi-Day Soak (Thermal Cycling + C-State/Idle Pulse + Rotating Heavy)
      Phase 7 - Final Benchmark Verification, HTML Dashboard & BIOS Guide

.EXAMPLE
    .\scripts\Start-OverclockFinder.ps1 -Profile FullWeek
    .\scripts\Start-OverclockFinder.ps1 -Profile Quick -SkipBootGrace
    .\scripts\Start-OverclockFinder.ps1 -Profile Quick -Fresh -Simulate
#>
[CmdletBinding()]
param(
    [ValidateSet('Quick', 'Overnight', 'FullWeek')]
    [string]$Profile = 'FullWeek',
    [string]$ConfigPath = '',
    [switch]$Fresh,
    [switch]$SkipBootGrace,
    [switch]$Simulate,
    [string]$SimInjectRebootPhase = '',
    [switch]$SimInjectBaselineFail,
    [switch]$SimInjectPhase4CeilingFail,
    [string]$StatePathOverride = '',
    [string]$RuntimeRootOverride = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'lib\Config.ps1')
. (Join-Path $PSScriptRoot 'lib\SmuBridge.ps1')
. (Join-Path $PSScriptRoot 'lib\Watchdog.ps1')
. (Join-Path $PSScriptRoot 'lib\StressRunners.ps1')
. (Join-Path $PSScriptRoot 'lib\ReportGenerator.ps1')

$cfg = if ($ConfigPath) {
    Get-UndervoltConfig -ConfigPath $ConfigPath -ProfileName $Profile
} else {
    Get-UndervoltConfig -ProfileName $Profile
}
if ($RuntimeRootOverride) {
    $cfg.Paths.StateDir     = Join-Path $RuntimeRootOverride 'state'
    $cfg.Paths.StateFile    = Join-Path $RuntimeRootOverride 'state\state.json'
    $cfg.Paths.LogsDir      = Join-Path $RuntimeRootOverride 'logs'
    $cfg.Paths.EventsLog    = Join-Path $RuntimeRootOverride 'logs\events.jsonl'
    $cfg.Paths.TelemetryCsv = Join-Path $RuntimeRootOverride 'logs\telemetry.csv'
    $cfg.Paths.WorkDir      = Join-Path $RuntimeRootOverride 'work'
    $cfg.Paths.ReportsDir   = Join-Path $RuntimeRootOverride 'reports'
}
if ($StatePathOverride) {
    $cfg.Paths.StateFile = $StatePathOverride
}
Initialize-WorkingDirectories -Config $cfg

if ($Simulate) {
    if (-not (Test-SmuSimulationActive)) {
        Initialize-SmuSimulation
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
}

# --- Helpers ---

function Enable-UnattendedSleepGuard {
    if ($Simulate) { return }
    try {
        if (-not ('UndervoltFinder.NativePower' -as [type])) {
            Add-Type -TypeDefinition @"
using System.Runtime.InteropServices;
namespace UndervoltFinder {
    public static class NativePower {
        [DllImport("kernel32.dll")]
        public static extern uint SetThreadExecutionState(uint esFlags);
    }
}
"@ -ErrorAction Stop
        }
        # ES_CONTINUOUS (0x80000000) | ES_SYSTEM_REQUIRED (0x00000001) | ES_AWAYMODE_REQUIRED (0x00000040)
        [void][UndervoltFinder.NativePower]::SetThreadExecutionState([uint32]0x80000041)
    } catch {}
    try {
        & powercfg /change standby-timeout-ac 0 2>&1 | Out-Null
        & powercfg /change hibernate-timeout-ac 0 2>&1 | Out-Null
    } catch {}
}

function Disable-UnattendedSleepGuard {
    if ($Simulate) { return }
    try {
        if ('UndervoltFinder.NativePower' -as [type]) {
            [void][UndervoltFinder.NativePower]::SetThreadExecutionState([uint32]0x80000000)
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

function Ensure-ResumeScheduledTask {
    if ($Simulate) { return }
    try {
        $pwshPath = (Get-Command pwsh).Source
        $scriptFull = (Resolve-Path $PSCommandPath).Path
        $currentUser = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
        $taskAction = New-ScheduledTaskAction -Execute $pwshPath `
            -Argument "-NoProfile -ExecutionPolicy Bypass -NoExit -File `"$scriptFull`" -Profile $Profile" `
            -WorkingDirectory $cfg.RepoRoot
        $taskTrigger = New-ScheduledTaskTrigger -AtLogOn -User $currentUser
        $taskPrincipal = New-ScheduledTaskPrincipal -UserId $currentUser -LogonType Interactive -RunLevel Highest
        $taskSettings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
            -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 0 -MultipleInstances IgnoreNew

        Register-ScheduledTask -TaskName 'UndervoltFinder-Resume' -Action $taskAction `
            -Trigger $taskTrigger -Principal $taskPrincipal -Settings $taskSettings -Force | Out-Null

        Write-RunEvent -Config $cfg -EventType 'RESUME_TASK_VERIFIED' -Level 'INFO' `
            -Message "Crash-resume Scheduled Task 'UndervoltFinder-Resume' armed for $currentUser ($scriptFull, Profile=$Profile)."
    }
    catch {
        Write-RunEvent -Config $cfg -EventType 'RESUME_TASK_WARN' -Level 'WARN' `
            -Message "Could not auto-register UndervoltFinder-Resume Scheduled Task: $($_.Exception.Message)"
    }
}

function Invoke-LivePreFlightChecks {
    param([Parameter(Mandatory)][hashtable]$State)
    if ($Simulate) { return }

    # 1. Check AutoLogon status so unattended crash recovery isn't silently unarmed
    try {
        $wl = Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon' -ErrorAction SilentlyContinue
        $auto = [string](Get-Prop $wl 'AutoAdminLogon' '')
        $defUser = [string](Get-Prop $wl 'DefaultUserName' '')
        if ($auto -ne '1' -or [string]::IsNullOrWhiteSpace($defUser)) {
            Write-Host ""
            Write-Host "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!" -ForegroundColor Yellow
            Write-Host "  WARNING: Windows AutoLogon is DISABLED (AutoAdminLogon='$auto')" -ForegroundColor Yellow
            Write-Host "  If a hard crash occurs, Windows will pause at the login screen" -ForegroundColor Yellow
            Write-Host "  until you sign in. Run Option 2 in Run-UndervoltFinder.bat!" -ForegroundColor Yellow
            Write-Host "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!" -ForegroundColor Yellow
            Write-RunEvent -Config $cfg -EventType 'AUTOLOGON_DISABLED' -Level 'WARN' `
                -Message "Windows AutoLogon is currently disabled (AutoAdminLogon='$auto'); crash recovery requires Option 2."
        }
        elseif (($defUser -ne $env:USERNAME) -and ($defUser -notlike "*\$($env:USERNAME)")) {
            Write-RunEvent -Config $cfg -EventType 'AUTOLOGON_USER_MISMATCH' -Level 'WARN' `
                -Message "AutoLogon DefaultUserName is '$defUser' while active user is '$env:USERNAME'; verify target account."
        }
    } catch {}

    # 2. Check live BIOS FMax vs saved state FMax (detects Clear CMOS or BIOS profile reset on resume)
    try {
        $liveHw = Get-SmuInfoWithRetry
        $liveFmax = [int](Get-Prop $liveHw.pbo 'fmaxMhz' 0)
        $savedFmax = [int](Get-Prop $State.hardware 'initialFmaxMhz' 0)
        if ($liveFmax -gt 0 -and $savedFmax -gt 0 -and [Math]::Abs($liveFmax - $savedFmax) -ge 50) {
            Write-RunEvent -Config $cfg -EventType 'BIOS_DRIFT_WARNING' -Level 'WARN' `
                -Message "Live BIOS FMax ($liveFmax MHz) differs from saved state ($savedFmax MHz) — likely Clear CMOS or BIOS reset! Re-apply BIOS PBO settings or restart with -Fresh."
        }
    }
    catch {
        Write-RunEvent -Config $cfg -EventType 'PREFLIGHT_HW_WARN' -Level 'WARN' `
            -Message "Live hardware pre-flight check warning: $($_.Exception.Message)"
    }
}

function Format-CoMapString {
    param([hashtable]$Map)
    return (($Map.Keys | Sort-Object { [int]$_ } | ForEach-Object { "${_}:$($Map[$_])" }) -join ',')
}

function Save-State {
    param([Parameter(Mandatory)][hashtable]$State)
    $State['updatedUtc'] = [DateTime]::UtcNow.ToString('O')
    Save-JsonAtomic -Path $cfg.Paths.StateFile -Data $State
}

function New-InitialState {
    param([Parameter(Mandatory)]$HwInfo)
    $physCores = [int]$HwInfo.topology.physicalCores
    $coresDict = [ordered]@{}
    foreach ($c in $HwInfo.cores) {
        $idx = "$($c.logicalCore)"
        $coresDict[$idx] = [ordered]@{
            logicalCore        = [int]$c.logicalCore
            physicalSlot       = [int]$c.physicalSlot
            ccd                = [int]$c.ccd
            ccx                = [int]$c.ccx
            cppcPerfRank       = [int]$c.cppcPerfRank
            # Phase 2 binary search bounds
            bsFailBound        = ([int]$cfg.Safety.coMin - 1)
            bsPassBound        = [int]$cfg.Safety.coMax
            bsInitialized      = $false
            bsDone             = $false
            roughLimit         = $null
            # Phase 3 clock stretching map
            perfCurveDone      = $false
            perfCurve          = @()
            perfKnee           = $null
            # Phase 4 deep isolated gauntlet
            deepCandidate      = $null
            deepStageIdx       = 0
            deepDone           = $false
            deepIsolatedLimit  = $null
            # Phase 5 combined
            combinedCandidate  = $null
            combinedLimit      = $null
            # Phase 6/7 final
            finalRecommendedCo = $null
            # Counters & anti-bootloop tracking
            hardCrashes        = 0
            softErrors         = 0
            consecutiveCrashes = 0
            failedOffsets      = @()
        }
    }

    return [ordered]@{
        schemaVersion = 1
        status        = 'RUNNING'
        profileName   = $cfg.ProfileName
        simulated     = [bool]$Simulate
        startedUtc    = [DateTime]::UtcNow.ToString('O')
        updatedUtc    = [DateTime]::UtcNow.ToString('O')
        currentPhase  = 'Phase0_Baseline'
        hardware      = [ordered]@{
            cpuName        = $HwInfo.cpu.name
            codeName       = $HwInfo.cpu.codeName
            cpuid          = $HwInfo.cpu.cpuid
            smuVersion     = $HwInfo.cpu.smuVersion
            smuType        = $HwInfo.cpu.smuType
            mbName         = $HwInfo.cpu.mbName
            biosVersion    = $HwInfo.cpu.biosVersion
            agesaVersion   = $HwInfo.cpu.agesaVersion
            physicalCores  = $physCores
            logicalThreads = [int]$HwInfo.topology.logicalThreads
            threadsPerCore = [int]$HwInfo.topology.threadsPerCore
            initialFmaxMhz = [int]$HwInfo.pbo.fmaxMhz
            coMin          = [Math]::Max([int]$cfg.Safety.coMin, [int]$HwInfo.pbo.coMin)
            coMax          = [Math]::Min([int]$cfg.Safety.coMax, [int]$HwInfo.pbo.coMax)
        }
        baseline      = $null
        pboSweepRuns  = @()
        pboEnvelope   = $null
        cores         = $coresDict
        combined      = [ordered]@{
            stageIdx     = 0
            rotateCoreIdx = 0
            rounds       = 0
            done         = $false
        }
        soak          = [ordered]@{
            cleanSecondsElapsed = 0.0
            cycleIdx            = 0
            adjustments         = 0
            done                = $false
        }
        finalBench    = $null
        activeTest    = $null
        crashHistory  = @()
        rebootInjected = $false
    }
}

function Apply-ActivePboEnvelope {
    param([Parameter(Mandatory)][hashtable]$State)
    $pbo = $State.pboEnvelope
    if ($null -eq $pbo) { return }
    $null = Set-SmuPbo -Config $cfg `
        -Ppt $pbo.ppt -Tdc $pbo.tdc -Edc $pbo.edc `
        -Tctl ([int]$cfg.Safety.maxTempC) `
        -Fmax $pbo.fmaxMhz -Scalar $pbo.scalar
}

function Begin-GuardedTest {
    param(
        [Parameter(Mandatory)][hashtable]$State,
        [Parameter(Mandatory)][string]$Phase,
        [Parameter(Mandatory)][string]$TestName,
        [Nullable[int]]$TargetCore = $null,
        [Nullable[int]]$CandidateOffset = $null,
        [hashtable]$OffsetMap = $null
    )
    $bootUtc = Get-SystemBootTimeUtc
    $State['activeTest'] = [ordered]@{
        phase           = $Phase
        testName        = $TestName
        targetCore      = $TargetCore
        candidateOffset = $CandidateOffset
        offsetMap       = $OffsetMap
        startedUtc      = [DateTime]::UtcNow.ToString('O')
        bootTimeUtc     = $bootUtc.ToString('O')
        simulatedReboot = $false
    }
    Save-State -State $State

    # Optional simulated mid-test hard-reboot injection for automated crash-recovery tests
    if ($Simulate -and $SimInjectRebootPhase -and ($SimInjectRebootPhase -eq $Phase) -and (-not $State.rebootInjected)) {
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
        [Parameter(Mandatory)][hashtable]$CoreObj,
        [int]$Offset
    )
    $list = [System.Collections.Generic.List[int]]::new()
    foreach ($x in @($CoreObj.failedOffsets)) { $list.Add([int]$x) }
    if (-not $list.Contains($Offset)) { $list.Add($Offset) }
    $CoreObj['failedOffsets'] = $list.ToArray()
}

function Stop-RunForBaselineInstability {
    param(
        [Parameter(Mandatory)][hashtable]$State,
        [Parameter(Mandatory)][string]$Phase,
        [Parameter(Mandatory)][string]$Reason
    )
    try { Reset-SmuCo -Config $cfg | Out-Null } catch {}
    $State['activeTest'] = $null
    $State['status'] = 'ABORTED_BASELINE_UNSTABLE'
    $State['abortReason'] = $Reason
    $State['completedUtc'] = [DateTime]::UtcNow.ToString('O')
    Save-State -State $State
    try { Export-FinalArtifacts -Config $cfg -State $State | Out-Null } catch {}

    if (-not $Simulate) {
        try {
            $task = Get-ScheduledTask -TaskName 'UndervoltFinder-Resume' -ErrorAction SilentlyContinue
            if ($task) {
                Disable-ScheduledTask -TaskName 'UndervoltFinder-Resume' -ErrorAction SilentlyContinue | Out-Null
            }
        } catch {}
    }

    Write-RunEvent -Config $cfg -Phase $Phase -EventType 'BASELINE_UNSTABLE_ABORT' -Level 'ERROR' `
        -Message "ABORTED — Baseline hardware/RAM unstable (cannot be fixed by Curve Optimizer): $Reason"

    Write-Host ""
    Write-Host "=====================================================================" -ForegroundColor Red
    Write-Host "  ABORTED: BASELINE / RAM / EXPO INSTABILITY DETECTED" -ForegroundColor Red
    Write-Host "=====================================================================" -ForegroundColor Red
    Write-Host "  Cause: $Reason" -ForegroundColor Yellow
    Write-Host ""
    Write-Host "  Why Curve Optimizer stopped:" -ForegroundColor White
    Write-Host "  Errors at stock CO=0 or max positive offset CO=+$($State.hardware.coMax) mean something" -ForegroundColor Gray
    Write-Host "  OUTSIDE per-core CO is unstable — almost always DDR5 EXPO / RAM / IMC" -ForegroundColor Gray
    Write-Host "  (e.g. Dual-Rank 2x32GB at 6000 MT/s) or excessive Boost Clock Override." -ForegroundColor Gray
    Write-Host ""
    Write-Host "  Recommended BIOS Fixes (Ai Tweaker):" -ForegroundColor Cyan
    Write-Host "    1. Drop Memory Frequency from DDR5-6000 -> DDR5-5600 (or DDR5-5200)," -ForegroundColor White
    Write-Host "       OR switch Ai Overclock Tuner from EXPO I -> EXPO II (check VSOC ~1.20-1.25V)." -ForegroundColor White
    Write-Host "    2. If RAM is already at JEDEC 4800, lower Max CPU Boost Clock Override (+)." -ForegroundColor White
    Write-Host "    3. Then restart using Option 0 (Start FRESH Full 7-Day Run)." -ForegroundColor White
    Write-Host "=====================================================================" -ForegroundColor Red
    exit 2
}

function Record-FailureAndBackoff {
    param(
        [Parameter(Mandatory)][hashtable]$State,
        [Parameter(Mandatory)][string]$Phase,
        [Parameter(Mandatory)][string]$Reason,
        [string]$ErrorType = 'HARD_CRASH',
        [Nullable[int]]$TargetCore = $null,
        [Nullable[int]]$CandidateOffset = $null,
        [int]$AttributedCore = -1
    )
    $isHard = ($ErrorType -eq 'HARD_CRASH')
    $step = if ($isHard) { [int]$cfg.Safety.hardCrashBackoffStep } else { [int]$cfg.Safety.softErrorBackoffStep }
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
    foreach ($h in @($State.crashHistory)) { $hist.Add($h) }
    $hist.Add($crashEntry)
    $State['crashHistory'] = $hist.ToArray()

    Write-RunEvent -Config $cfg -Phase $Phase -EventType $ErrorType -Level 'ERROR' `
        -Message "Failure detected (Core=$(if ($coreIdx -ge 0) { $coreIdx } else { 'All' }), CO=$CandidateOffset): $Reason" `
        -Data $crashEntry

    if ($coreIdx -ge 0) {
        $cs = $State.cores["$coreIdx"]
        if ($isHard) {
            $cs['hardCrashes'] = [int]$cs.hardCrashes + 1
            $cs['consecutiveCrashes'] = [int]$cs.consecutiveCrashes + 1
        } else {
            $cs['softErrors'] = [int]$cs.softErrors + 1
        }
        if ($null -ne $CandidateOffset) {
            Add-FailedOffsetRecord -CoreObj $cs -Offset ([int]$CandidateOffset)
        }

        # Anti-bootloop guard
        if ([int]$cs.consecutiveCrashes -ge [int]$cfg.Safety.maxConsecutiveCrashesPerCore) {
            Write-RunEvent -Config $cfg -Phase $Phase -EventType 'ANTI_BOOTLOOP' -Level 'WARN' `
                -Message "Core $coreIdx reached $($cs.consecutiveCrashes) consecutive crashes; clamping safely to CO=0."
            $cs['bsFailBound'] = -1
            $cs['bsPassBound'] = 0
            $cs['roughLimit'] = 0
            $cs['deepCandidate'] = 0
            $cs['combinedCandidate'] = 0
            $cs['consecutiveCrashes'] = 0
        }
    }

    # Apply phase-specific state transitions
    switch ($Phase) {
        'Phase0_Baseline' {
            Stop-RunForBaselineInstability -State $State -Phase $Phase `
                -Reason "Failed during Phase 0 Baseline at stock CO=0: $Reason"
        }
        'Phase1_PboEnvelope' {
            # Mark last candidate failed by recording high penalty in pboSweepRuns
            $runs = [System.Collections.Generic.List[object]]::new()
            foreach ($r in @($State.pboSweepRuns)) { $runs.Add($r) }
            $runs.Add([ordered]@{ name = $Reason; ok = $false; failed = $true })
            $State['pboSweepRuns'] = $runs.ToArray()
        }
        'Phase2_BinarySearch' {
            if ($coreIdx -ge 0 -and $null -ne $CandidateOffset) {
                $cs = $State.cores["$coreIdx"]
                $off = [int]$CandidateOffset
                if ($off -ge $coMax) {
                    Stop-RunForBaselineInstability -State $State -Phase $Phase `
                        -Reason "Core $coreIdx failed isolated Phase 2 probe even at maximum positive offset CO=$coMax ($Reason)"
                }
                if ($off -gt [int]$cs.bsFailBound) { $cs['bsFailBound'] = $off }
                # If we crashed at or above our supposed pass bound, push passBound up too
                if ($off -ge [int]$cs.bsPassBound) {
                    $cs['bsPassBound'] = [Math]::Min($coMax, $off + $step)
                }
            }
        }
        'Phase3_ClockStretchMap' {
            if ($coreIdx -ge 0 -and $null -ne $CandidateOffset) {
                $cs = $State.cores["$coreIdx"]
                $safeFloor = [Math]::Min($coMax, [int]$CandidateOffset + $step)
                $cs['roughLimit'] = [Math]::Max([int]$cs.roughLimit, $safeFloor)
                $cs['perfKnee'] = $cs.roughLimit
                $cs['perfCurveDone'] = $true
            }
        }
        'Phase4_DeepIsolated' {
            if ($coreIdx -ge 0) {
                $cs = $State.cores["$coreIdx"]
                $cur = [int]$cs.deepCandidate
                if ($cur -ge $coMax) {
                    Stop-RunForBaselineInstability -State $State -Phase $Phase `
                        -Reason "Core $coreIdx failed Phase 4 Deep Gauntlet even at maximum positive offset CO=$coMax ($Reason)"
                }
                $next = [Math]::Min($coMax, $cur + $step)
                $cs['deepCandidate'] = $next
                $cs['deepStageIdx'] = 0
                Write-RunEvent -Config $cfg -Phase $Phase -EventType 'CORE_BACKOFF' -Level 'WARN' `
                    -Message "Core $coreIdx backed off by +$step -> new deepCandidate = $next (restarting core gauntlet)."
            }
        }
        'Phase5_CombinedValidation' {
            if ($coreIdx -ge 0) {
                $cs = $State.cores["$coreIdx"]
                $cur = [int]$cs.combinedCandidate
                if ($cur -ge $coMax) {
                    Stop-RunForBaselineInstability -State $State -Phase $Phase `
                        -Reason "Core $coreIdx failed Phase 5 Combined Validation even at maximum positive offset CO=$coMax ($Reason)"
                }
                $next = [Math]::Min($coMax, $cur + $step)
                $cs['combinedCandidate'] = $next
                Write-RunEvent -Config $cfg -Phase $Phase -EventType 'COMBINED_BACKOFF' -Level 'WARN' `
                    -Message "Attributed combined failure to Core $coreIdx -> backed off to $next."
            }
            else {
                # Unattributed all-core crash/error: back off up to 2 most aggressive cores still below coMax
                $eligible = @(0..($physCores - 1) | Where-Object { [int]$State.cores["$_"].combinedCandidate -lt $coMax } | Sort-Object { [int]$State.cores["$_"].combinedCandidate })
                if ($eligible.Count -eq 0) {
                    Stop-RunForBaselineInstability -State $State -Phase $Phase `
                        -Reason "All cores reached maximum positive offset CO=$coMax and Phase 5 Combined Validation still failed ($Reason)"
                }
                $toAdjust = @($eligible | Select-Object -First ([Math]::Min(2, $eligible.Count)))
                foreach ($c in $toAdjust) {
                    $cs = $State.cores["$c"]
                    $next = [Math]::Min($coMax, [int]$cs.combinedCandidate + $step)
                    $cs['combinedCandidate'] = $next
                }
                Write-RunEvent -Config $cfg -Phase $Phase -EventType 'COMBINED_BACKOFF_UNATTRIBUTED' -Level 'WARN' `
                    -Message "Unattributed combined failure -> backed off most aggressive cores ($($toAdjust -join ',')) by +$step."
            }
            $State.combined['stageIdx'] = 0
            $State.combined['rotateCoreIdx'] = 0
            $State.combined['rounds'] = [int]$State.combined.rounds + 1
        }
        'Phase6_LongSoak' {
            if ($coreIdx -ge 0) {
                $cs = $State.cores["$coreIdx"]
                $cur = [int]$cs.finalRecommendedCo
                if ($cur -ge $coMax) {
                    Stop-RunForBaselineInstability -State $State -Phase $Phase `
                        -Reason "Core $coreIdx failed Phase 6 Long Soak even at maximum positive offset CO=$coMax ($Reason)"
                }
                $next = [Math]::Min($coMax, $cur + [Math]::Max(1, $step))
                $cs['finalRecommendedCo'] = $next
                Write-RunEvent -Config $cfg -Phase $Phase -EventType 'SOAK_BACKOFF' -Level 'WARN' `
                    -Message "Soak failure on Core $coreIdx -> adjusted finalRecommendedCo to $next."
            }
            else {
                $eligible = @(0..($physCores - 1) | Where-Object { [int]$State.cores["$_"].finalRecommendedCo -lt $coMax } | Sort-Object { [int]$State.cores["$_"].finalRecommendedCo })
                if ($eligible.Count -eq 0) {
                    Stop-RunForBaselineInstability -State $State -Phase $Phase `
                        -Reason "All cores reached maximum positive offset CO=$coMax and Phase 6 Long Soak still failed ($Reason)"
                }
                $c = $eligible[0]
                $cs = $State.cores["$c"]
                $next = [Math]::Min($coMax, [int]$cs.finalRecommendedCo + [Math]::Max(1, $step))
                $cs['finalRecommendedCo'] = $next
                Write-RunEvent -Config $cfg -Phase $Phase -EventType 'SOAK_BACKOFF_UNATTRIBUTED' -Level 'WARN' `
                    -Message "Unattributed soak failure -> adjusted most aggressive Core $c to $next."
            }
            $State.soak['adjustments'] = [int]$State.soak.adjustments + 1
            # Require at least 25% of soak target cleanly after a soak adjustment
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

function Resolve-InterruptedTest {
    param([Parameter(Mandatory)][hashtable]$State)
    $act = $State.activeTest
    if ($null -eq $act) { return }

    $currentBootUtc = Get-SystemBootTimeUtc
    $prevBootUtc = [DateTime]::Parse($act.bootTimeUtc).ToUniversalTime()
    $startedUtc = [DateTime]::Parse($act.startedUtc).ToUniversalTime()
    $wasReboot = ([bool]$act.simulatedReboot) -or ($currentBootUtc -gt $prevBootUtc.AddSeconds(5))

    if ($wasReboot) {
        Write-RunEvent -Config $cfg -Phase $act.phase -EventType 'REBOOT_RECOVERY' -Level 'WARN' `
            -Message "Unexpected reboot detected during $($act.testName) (started $($act.startedUtc))! Gathering crash & WHEA forensics..."
        try { Reset-SmuCo -Config $cfg | Out-Null } catch {}

        $forensics = if ($Simulate) {
            [PSCustomObject]@{ AttributedCore = ($act.targetCore ?? -1); HasWhea = $true; BugChecks = @(); UnexpectedShutdowns = @() }
        } else {
            Get-CrashForensicsSince -SinceUtc $startedUtc `
                -ThreadsPerCore ([int]$State.hardware.threadsPerCore) `
                -PhysicalCores ([int]$State.hardware.physicalCores)
        }

        $reason = "Hard reboot/crash during $($act.testName)"
        if ($forensics.HasWhea) { $reason += " (WHEA logged, attributedCore=$($forensics.AttributedCore))" }
        if (@($forensics.BugChecks).Count -gt 0) { $reason += " (BugCheck: $($forensics.BugChecks[0].Message))" }

        Record-FailureAndBackoff -State $State -Phase $act.phase -Reason $reason -ErrorType 'HARD_CRASH' `
            -TargetCore $act.targetCore -CandidateOffset $act.candidateOffset -AttributedCore $forensics.AttributedCore
    }
    else {
        Write-RunEvent -Config $cfg -Phase $act.phase -EventType 'RESUME_INTERRUPTED' -Level 'INFO' `
            -Message "Previous script session was interrupted without a system reboot during $($act.testName); retrying cleanly."
    }

    End-GuardedTest -State $State
}

function Wait-BootGraceCountdown {
    if ($SkipBootGrace -or $Simulate) { return }
    $settle = [int]$cfg.Safety.bootSettleWaitSec
    $grace = [int]$cfg.Safety.bootGraceCountdownSec
    Write-Host ""
    Write-Host "=================================================================" -ForegroundColor Cyan
    Write-Host "  AMD Ryzen Undervolt-Finder — Unattended Overclock Orchestrator" -ForegroundColor Cyan
    Write-Host "=================================================================" -ForegroundColor Cyan
    Write-Host "Waiting ${settle}s for drivers/services to settle..." -ForegroundColor Gray
    Start-Sleep -Seconds $settle

    Write-Host "Press [Q] or [Ctrl+C] within ${grace}s to PAUSE/ABORT before resuming tests..." -ForegroundColor Yellow
    for ($s = $grace; $s -gt 0; $s--) {
        if (-not [Console]::IsInputRedirected) {
            try {
                if ([Console]::KeyAvailable) {
                    $key = [Console]::ReadKey($true)
                    if ($key.Key -eq 'Q' -or $key.Key -eq 'Escape') {
                        Write-Host "Paused by user request. Run scripts/Start-OverclockFinder.ps1 when ready to resume." -ForegroundColor Yellow
                        exit 0
                    }
                }
            } catch {}
        }
        Write-Host -NoNewline "`rResuming in ${s}s...  " -ForegroundColor Yellow
        Start-Sleep -Seconds 1
    }
    Write-Host "`rStarting/Resuming now!          " -ForegroundColor Green
}

# ==============================================================================
# PHASE IMPLEMENTATIONS
# ==============================================================================

function Invoke-BenchmarkSuite {
    param(
        [Parameter(Mandatory)][hashtable]$State,
        [int]$CbRepeats = 2,
        [int]$MicroBenchSec = 8,
        [string]$Label = 'Baseline'
    )
    $physCores = [int]$State.hardware.physicalCores
    Write-RunEvent -Config $cfg -Phase $State.currentPhase -EventType 'BENCH_START' `
        -Message "Running $Label benchmark suite (Cinebench x$CbRepeats, y-cruncher MC/1T, per-core MicroBench)..."

    # 1. Cinebench 2024 Multi-Core
    $mcScores = [System.Collections.Generic.List[double]]::new()
    $mcPeak = 0.0
    for ($r = 1; $r -le $CbRepeats; $r++) {
        $cb = Invoke-Cinebench2024 -Config $cfg -Mode Multi
        if (-not $cb.Ok) {
            Write-RunEvent -Config $cfg -Phase $State.currentPhase -EventType 'BENCH_FAIL' -Level 'WARN' `
                -Message "$Label Cinebench 2024 Multi $r/$CbRepeats failed ($(Get-Prop $cb 'Reason' 'no score')); retrying once..."
            $cb = Invoke-Cinebench2024 -Config $cfg -Mode Multi
        }
        if ($cb.Ok) {
            $mcScores.Add([double]$cb.Score)
            if ($cb.PeakTempC -gt $mcPeak) { $mcPeak = [double]$cb.PeakTempC }
            Write-RunEvent -Config $cfg -Phase $State.currentPhase -EventType 'BENCH_STEP' `
                -Message "$Label Cinebench 2024 Multi $r/$CbRepeats = $($cb.Score) pts (peak $($cb.PeakTempC)C)"
        }
        else {
            Write-RunEvent -Config $cfg -Phase $State.currentPhase -EventType 'BENCH_FAIL' -Level 'WARN' `
                -Message "$Label Cinebench 2024 Multi $r/$CbRepeats retry failed ($(Get-Prop $cb 'Reason' 'no score')); skipping pass."
        }
    }
    $mcAvg = if ($mcScores.Count -gt 0) { [Math]::Round(($mcScores | Measure-Object -Average).Average, 1) } else { 0.0 }

    # 2. Cinebench 2024 Single-Core
    $scScores = [System.Collections.Generic.List[double]]::new()
    $scPeak = 0.0
    for ($r = 1; $r -le $CbRepeats; $r++) {
        $cb1 = Invoke-Cinebench2024 -Config $cfg -Mode Single
        if (-not $cb1.Ok) {
            Write-RunEvent -Config $cfg -Phase $State.currentPhase -EventType 'BENCH_FAIL' -Level 'WARN' `
                -Message "$Label Cinebench 2024 Single $r/$CbRepeats failed ($(Get-Prop $cb1 'Reason' 'no score')); retrying once..."
            $cb1 = Invoke-Cinebench2024 -Config $cfg -Mode Single
        }
        if ($cb1.Ok) {
            $scScores.Add([double]$cb1.Score)
            if ($cb1.PeakTempC -gt $scPeak) { $scPeak = [double]$cb1.PeakTempC }
            Write-RunEvent -Config $cfg -Phase $State.currentPhase -EventType 'BENCH_STEP' `
                -Message "$Label Cinebench 2024 Single $r/$CbRepeats = $($cb1.Score) pts (peak $($cb1.PeakTempC)C)"
        }
        else {
            Write-RunEvent -Config $cfg -Phase $State.currentPhase -EventType 'BENCH_FAIL' -Level 'WARN' `
                -Message "$Label Cinebench 2024 Single $r/$CbRepeats retry failed ($(Get-Prop $cb1 'Reason' 'no score')); skipping pass."
        }
    }
    $scAvg = if ($scScores.Count -gt 0) { [Math]::Round(($scScores | Measure-Object -Average).Average, 1) } else { 0.0 }

    # 3. y-cruncher Multi (250m sustained ~7s) & Single (50m ~5s)
    $ycMc = Invoke-YCruncherBench -Config $cfg -Digits 250m
    $ycSc = Invoke-YCruncherBench -Config $cfg -Digits 50m -SingleCore -Core 0

    # 4. Per-Core MicroBench + Effective Clock / Stretch telemetry
    $perCore = [ordered]@{}
    for ($c = 0; $c -lt $physCores; $c++) {
        $mb = Invoke-PerCoreMicroBench -Config $cfg -Core $c -DurationSec $MicroBenchSec
        $perCore["$c"] = [ordered]@{
            scoreOpsPerSec = $mb.ScoreOpsPerSec
            reportedMhz    = $mb.ReportedMhz
            effectiveMhz   = $mb.EffectiveMhz
            stretchRatio   = $mb.StretchRatio
            tctlC          = $mb.TctlC
        }
    }

    Write-RunEvent -Config $cfg -Phase $State.currentPhase -EventType 'BENCH_DONE' -Level 'SUCCESS' `
        -Message "$Label results: CB24 Multi=$mcAvg pts, Single=$scAvg pts | yC-250m=$($ycMc.ComputeTimeSec)s, yC-50m-1T=$($ycSc.ComputeTimeSec)s"

    return [ordered]@{
        timestampUtc    = [DateTime]::UtcNow.ToString('O')
        cinebenchMulti  = [ordered]@{ avgScore = $mcAvg; runs = $mcScores.ToArray(); peakTempC = $mcPeak }
        cinebenchSingle = [ordered]@{ avgScore = $scAvg; runs = $scScores.ToArray(); peakTempC = $scPeak }
        ycruncherMulti  = [ordered]@{ computeTimeSec = ($ycMc.ComputeTimeSec ?? 0); peakTempC = ($ycMc.PeakTempC ?? 0) }
        ycruncherSingle = [ordered]@{ computeTimeSec = ($ycSc.ComputeTimeSec ?? 0); peakTempC = ($ycSc.PeakTempC ?? 0) }
        perCoreBench    = $perCore
    }
}

function Invoke-Phase0Baseline {
    param([Parameter(Mandatory)][hashtable]$State)
    Write-RunEvent -Config $cfg -Phase 'Phase0_Baseline' -EventType 'PHASE_START' `
        -Message "Phase 0: Resetting CO to 0, verifying stock RAM/IMC stability, and establishing baseline performance."
    Reset-SmuCo -Config $cfg | Out-Null

    # Stock CO=0 RAM & IMC Stability Gate (catches unstable DDR5 EXPO / IMC / FMax in ~2-3 min before Cinebench!)
    $ycGateSec = [int](Get-Prop $cfg.Profile 'baselineRamGateYcruncherSec' 60)
    $p95GateSec = [int](Get-Prop $cfg.Profile 'baselineRamGatePrime95Sec' 60)
    $physCores = [int]$State.hardware.physicalCores
    $tpc = [int]$State.hardware.threadsPerCore
    $allCores = @(0..($physCores - 1))

    Write-RunEvent -Config $cfg -Phase 'Phase0_Baseline' -EventType 'PHASE0_RAM_GATE' `
        -Message "Running stock CO=0 RAM & IMC stability gate (y-cruncher VT3/N63 ${ycGateSec}s + Prime95 4096K+ Huge FFT ${p95GateSec}s)..."

    if ($Simulate -and $SimInjectBaselineFail) {
        Stop-RunForBaselineInstability -State $State -Phase 'Phase0_Baseline' `
            -Reason '[SIM] Stock CO=0 RAM/IMC gate failed: ConvolutionFailedException / Prime95 4096K rounding error'
    }

    Begin-GuardedTest -State $State -Phase 'Phase0_Baseline' -TestName 'Baseline-RamGate-yCruncher-CO0' -CandidateOffset 0
    $g1 = Invoke-YCruncherStress -Config $cfg -TargetCores $allCores -DurationSec $ycGateSec `
        -BinaryProfile Kizuna -Tests @('BKT', 'N63', 'VT3') -MemoryMB 2048 `
        -ThreadsPerCore $tpc -PhysicalCores $physCores -Phase 'Phase0_Baseline' -CoMapStr 'all:0' -IsCombined $true
    End-GuardedTest -State $State
    if (-not $g1.Passed) {
        Stop-RunForBaselineInstability -State $State -Phase 'Phase0_Baseline' `
            -Reason "Stock CO=0 y-cruncher RAM/IMC gate failed ($($g1.Status)): $($g1.Reason)"
    }

    Begin-GuardedTest -State $State -Phase 'Phase0_Baseline' -TestName 'Baseline-RamGate-Prime95-CO0' -CandidateOffset 0
    $g2 = Invoke-Prime95Stress -Config $cfg -TargetCores $allCores -DurationSec $p95GateSec `
        -Preset SSE_Huge -ThreadsPerCore $tpc -PhysicalCores $physCores `
        -Phase 'Phase0_Baseline' -CoMapStr 'all:0' -IsCombined $true
    End-GuardedTest -State $State
    if (-not $g2.Passed) {
        Stop-RunForBaselineInstability -State $State -Phase 'Phase0_Baseline' `
            -Reason "Stock CO=0 Prime95 4096K+ Huge FFT RAM/IMC gate failed ($($g2.Status)): $($g2.Reason)"
    }

    Write-RunEvent -Config $cfg -Phase 'Phase0_Baseline' -EventType 'PHASE0_RAM_GATE_PASS' -Level 'SUCCESS' `
        -Message "Stock CO=0 RAM & IMC stability gate PASSED (yC peak=$($g1.PeakTempC)C, P95 peak=$($g2.PeakTempC)C)."

    $State['baseline'] = Invoke-BenchmarkSuite -State $State `
        -CbRepeats ([int]$cfg.Profile.baselineCinebenchRepeats) `
        -MicroBenchSec ([int]$cfg.Profile.baselineMicroBenchSec) `
        -Label 'Baseline (CO=0)'

    $State['currentPhase'] = if ($cfg.PboSweep.enabled) { 'Phase1_PboEnvelope' } else { 'Phase2_BinarySearch' }
    Save-State -State $State
    Export-FinalArtifacts -Config $cfg -State $State | Out-Null
}

function Invoke-Phase1PboEnvelope {
    param([Parameter(Mandatory)][hashtable]$State)
    Write-RunEvent -Config $cfg -Phase 'Phase1_PboEnvelope' -EventType 'PHASE_START' `
        -Message "Phase 1: Sweeping PBO Power/Current Limits (PPT/TDC/EDC) and Boost Ceiling (FMax)."

    Reset-SmuCo -Config $cfg | Out-Null
    $baseFmax = [int]$State.hardware.initialFmaxMhz
    $targetTemp = [double]$cfg.Safety.pboSweepTargetTempC
    $hardTemp = [double]$cfg.Safety.maxTempC
    $scalar = [int]$cfg.PboSweep.scalar
    $sweepSec = [int]$cfg.Profile.pboSweepBenchSec

    $results = [System.Collections.Generic.List[object]]::new()
    foreach ($existing in @($State.pboSweepRuns)) { $results.Add($existing) }

    $testedNames = @($results | ForEach-Object { $_.name })

    foreach ($cand in $cfg.PboSweep.limitCandidates) {
        if ($testedNames -contains $cand.name) { continue }

        Write-RunEvent -Config $cfg -Phase 'Phase1_PboEnvelope' -EventType 'PBO_PROBE' `
            -Message "Testing PBO limit candidate '$($cand.name)' (PPT=$($cand.ppt), TDC=$($cand.tdc), EDC=$($cand.edc), FMax=$baseFmax)..."

        Begin-GuardedTest -State $State -Phase 'Phase1_PboEnvelope' -TestName "PBO-$($cand.name)"
        if ($null -ne $cand.ppt -or $null -ne $cand.tdc -or $null -ne $cand.edc) {
            Set-SmuPbo -Config $cfg -Ppt $cand.ppt -Tdc $cand.tdc -Edc $cand.edc -Tctl ([int]$hardTemp) -Scalar $scalar | Out-Null
        }

        # Short thermal soak + sustained y-cruncher 250m Multi benchmark (~7s)
        $allCores = @(0..([int]$State.hardware.physicalCores - 1))
        $soak = Invoke-YCruncherStress -Config $cfg -TargetCores $allCores -DurationSec $sweepSec `
            -BinaryProfile Kizuna -Tests @('BKT', 'VT3') -MemoryMB 512 -Phase 'Phase1_PboEnvelope' -CoMapStr 'all:0'
        $bench = if ($soak.Passed) { Invoke-YCruncherBench -Config $cfg -Digits 250m } else { [PSCustomObject]@{ Ok = $false; ComputeTimeSec = 999.0; PeakTempC = $soak.PeakTempC } }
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
    $validTemp = @($results | Where-Object { $_.ok -and $_.thermalOk } | Sort-Object { [double]$_.computeTimeSec })
    $validAny = @($results | Where-Object { $_.ok } | Sort-Object { [double]$_.computeTimeSec })
    $winner = if ($validTemp.Count -gt 0) { $validTemp[0] } elseif ($validAny.Count -gt 0) { $validAny[0] } else { $null }

    if ($null -eq $winner) {
        $nonThermalFails = @($results | Where-Object { (-not $_.ok) -and ([string](Get-Prop $_ 'reason' '') -notmatch 'Thermal|THERMAL_LIMIT|Tctl reached') })
        if ($nonThermalFails.Count -gt 0) {
            Stop-RunForBaselineInstability -State $State -Phase 'Phase1_PboEnvelope' `
                -Reason "Every PBO candidate failed at stock CO=0 (first error: $(Get-Prop $nonThermalFails[0] 'reason' 'unknown'))"
        }
        $State['pboEnvelope'] = [ordered]@{
            selectedName = 'BIOS_Current'
            ppt          = $null
            tdc          = $null
            edc          = $null
            fmaxMhz      = $baseFmax
            scalar       = $scalar
        }
    }
    else {
        # Optional FMax step check if winner ran hot or BIOS Boost Override is active (> 4750 MHz)
        $bestFmax = $baseFmax
        if ($baseFmax -gt 4750 -and (-not $winner.thermalOk)) {
            foreach ($drop in @($cfg.PboSweep.testFmaxStepsDownMhz | Where-Object { $_ -gt 0 })) {
                $tryFmax = $baseFmax - [int]$drop
                Set-SmuPbo -Config $cfg -Ppt $winner.ppt -Tdc $winner.tdc -Edc $winner.edc -Fmax $tryFmax -Scalar $scalar | Out-Null
                $b = Invoke-YCruncherBench -Config $cfg -Digits 250m
                if ($b.Ok -and $b.PeakTempC -le $targetTemp) {
                    $bestFmax = $tryFmax
                    break
                }
            }
        }
        $State['pboEnvelope'] = [ordered]@{
            selectedName = $winner.name
            ppt          = $winner.ppt
            tdc          = $winner.tdc
            edc          = $winner.edc
            fmaxMhz      = $bestFmax
            scalar       = $scalar
        }
    }

    Apply-ActivePboEnvelope -State $State
    Write-RunEvent -Config $cfg -Phase 'Phase1_PboEnvelope' -EventType 'PHASE_DONE' -Level 'SUCCESS' `
        -Message "Selected PBO Envelope: $($State.pboEnvelope.selectedName) (PPT=$($State.pboEnvelope.ppt), TDC=$($State.pboEnvelope.tdc), EDC=$($State.pboEnvelope.edc), FMax=$($State.pboEnvelope.fmaxMhz) MHz)"

    $State['currentPhase'] = 'Phase2_BinarySearch'
    Save-State -State $State
    Export-FinalArtifacts -Config $cfg -State $State | Out-Null
}

function Invoke-FastSensitivityBattery {
    param(
        [Parameter(Mandatory)][hashtable]$State,
        [Parameter(Mandatory)][int]$Core,
        [Parameter(Mandatory)][int]$Offset
    )
    $tpc = [int]$State.hardware.threadsPerCore
    $pc = [int]$State.hardware.physicalCores
    $coStr = "isolated:${Core}:${Offset}"

    # 1. y-cruncher Kizuna (BKT + BBP + VT3)
    $r1 = Invoke-YCruncherStress -Config $cfg -TargetCores @($Core) `
        -DurationSec ([int]$cfg.Profile.binarySearchYcruncherSec) `
        -BinaryProfile Kizuna -Tests @('BKT', 'BBP', 'VT3') -MemoryMB 384 `
        -ThreadsPerCore $tpc -PhysicalCores $pc -Phase 'Phase2_BinarySearch' -CoMapStr $coStr
    if (-not $r1.Passed) { return $r1 }

    # 2. Prime95 SSE_Huge (Peak single-core boost)
    $r2 = Invoke-Prime95Stress -Config $cfg -TargetCores @($Core) `
        -DurationSec ([int]$cfg.Profile.binarySearchPrime95Sec) `
        -Preset SSE_Huge -ThreadsPerCore $tpc -PhysicalCores $pc `
        -Phase 'Phase2_BinarySearch' -CoMapStr $coStr
    if (-not $r2.Passed) { return $r2 }

    # 3. Low-load C-state / transient pulse
    $r3 = Invoke-PulseStress -Config $cfg -TargetCore $Core `
        -DurationSec ([int]$cfg.Profile.binarySearchPulseSec) `
        -ThreadsPerCore $tpc -PhysicalCores $pc -Phase 'Phase2_BinarySearch' -CoMapStr $coStr
    return $r3
}

function Invoke-Phase2BinarySearch {
    param([Parameter(Mandatory)][hashtable]$State)
    Write-RunEvent -Config $cfg -Phase 'Phase2_BinarySearch' -EventType 'PHASE_START' `
        -Message "Phase 2: Isolated per-core binary search to bracket rough stability frontier."

    Apply-ActivePboEnvelope -State $State
    $physCores = [int]$State.hardware.physicalCores
    $gran = [Math]::Max(1, [int]$cfg.Profile.binarySearchStepGranularity)
    $coMin = [int]$State.hardware.coMin
    $initProbe = [int](Get-Prop $cfg.Safety 'binarySearchInitialProbe' -15)
    $maxStep = [Math]::Max(2, [int](Get-Prop $cfg.Safety 'binarySearchMaxStep' 10))

    for ($k = 0; $k -lt $physCores; $k++) {
        $cs = $State.cores["$k"]
        if ($cs.bsDone) { continue }

        Write-RunEvent -Config $cfg -Phase 'Phase2_BinarySearch' -EventType 'CORE_START' `
            -Message "Binary searching Core $k (bounds: fail=$($cs.bsFailBound), pass=$($cs.bsPassBound), coMin=$coMin, maxStep=$maxStep)..."

        while (([int]$cs.bsPassBound - [int]$cs.bsFailBound) -gt $gran) {
            # Conservative first probe (-15) and capped downward jumps (<= maxStep) until first failure brackets the cliff
            if (-not $cs.bsInitialized) {
                $probe = [Math]::Max($coMin, $initProbe)
                $cs['bsInitialized'] = $true
            }
            else {
                $mid = [int][Math]::Floor(([int]$cs.bsFailBound + [int]$cs.bsPassBound) / 2.0)
                if ([int]$cs.bsFailBound -lt $coMin -and $mid -lt ([int]$cs.bsPassBound - $maxStep)) {
                    $probe = [Math]::Max($coMin, [int]$cs.bsPassBound - $maxStep)
                }
                else {
                    $probe = $mid
                }
            }
            # Avoid re-testing boundary
            if ($probe -le [int]$cs.bsFailBound) { $probe = [int]$cs.bsFailBound + 1 }
            if ($probe -ge [int]$cs.bsPassBound) { break }

            Write-RunEvent -Config $cfg -Phase 'Phase2_BinarySearch' -EventType 'PROBE' `
                -Message "Core $k isolated probe at CO=$probe (bracket ($($cs.bsFailBound), $($cs.bsPassBound)])..."

            Begin-GuardedTest -State $State -Phase 'Phase2_BinarySearch' -TestName "BS-Core$k-CO$probe" `
                -TargetCore $k -CandidateOffset $probe
            Set-SmuCoIsolate -Config $cfg -Core $k -Offset $probe | Out-Null

            $res = Invoke-FastSensitivityBattery -State $State -Core $k -Offset $probe
            Reset-SmuCo -Config $cfg | Out-Null
            End-GuardedTest -State $State

            if ($res.Passed -and $res.MinStretchRatio -gt 0 -and $res.MinStretchRatio -lt 0.92) {
                Record-FailureAndBackoff -State $State -Phase 'Phase2_BinarySearch' `
                    -Reason "Severe clock stretching detected in Phase 2 (ratio=$($res.MinStretchRatio) < 0.92)" `
                    -ErrorType 'CLOCK_STRETCH' -TargetCore $k -CandidateOffset $probe -AttributedCore $k
            }
            elseif ($res.Passed) {
                $cs['bsPassBound'] = $probe
                $cs['consecutiveCrashes'] = 0
                Write-RunEvent -Config $cfg -Phase 'Phase2_BinarySearch' -EventType 'PROBE_PASS' -Level 'SUCCESS' `
                    -Message "Core $k PASSED CO=$probe (peakTemp=$($res.PeakTempC)C, stretch=$($res.MinStretchRatio))."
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
        Save-State -State $State
        Write-RunEvent -Config $cfg -Phase 'Phase2_BinarySearch' -EventType 'CORE_DONE' -Level 'SUCCESS' `
            -Message "Core $k rough stability frontier = $($cs.roughLimit)."
        Export-FinalArtifacts -Config $cfg -State $State | Out-Null
    }

    $State['currentPhase'] = 'Phase3_ClockStretchMap'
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

    for ($k = 0; $k -lt $physCores; $k++) {
        $cs = $State.cores["$k"]
        if ($cs.perfCurveDone) { continue }

        $rough = [int]$cs.roughLimit
        # Build sweep points from 0 down to roughLimit
        $points = [System.Collections.Generic.List[int]]::new()
        $points.Add(0)
        for ($v = -$step; $v -gt $rough; $v -= $step) { $points.Add($v) }
        if ($rough -lt 0 -and (-not $points.Contains($rough + 2)) -and ($rough + 2) -lt 0) { $points.Add($rough + 2) }
        if (-not $points.Contains($rough)) { $points.Add($rough) }
        $orderedPts = @($points | Sort-Object -Descending)

        $curve = [System.Collections.Generic.List[object]]::new()
        foreach ($existing in @($cs.perfCurve)) { $curve.Add($existing) }
        $doneCo = @($curve | ForEach-Object { [int]$_.co })

        foreach ($co in $orderedPts) {
            if ($doneCo -contains $co) { continue }
            Begin-GuardedTest -State $State -Phase 'Phase3_ClockStretchMap' -TestName "StretchMap-Core$k-CO$co" `
                -TargetCore $k -CandidateOffset $co
            Set-SmuCoIsolate -Config $cfg -Core $k -Offset $co | Out-Null

            $mb = Invoke-PerCoreMicroBench -Config $cfg -Core $k -DurationSec $benchSec
            Reset-SmuCo -Config $cfg | Out-Null
            End-GuardedTest -State $State

            if (-not $mb.Ok) {
                Record-FailureAndBackoff -State $State -Phase 'Phase3_ClockStretchMap' `
                    -Reason "MicroBench checksum failure at CO=$co" -ErrorType 'CALC_ERROR' `
                    -TargetCore $k -CandidateOffset $co -AttributedCore $k
                break
            }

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

        # Analyze peak-performance knee (exclude points with clock stretching or throughput drop)
        $sortedCurve = @($cs.perfCurve | Sort-Object { [int]$_.co } -Descending) # 0 down to most negative
        $bestScore = 0.0
        $kneeCo = $rough
        foreach ($pt in $sortedCurve) {
            $sc = [double]$pt.scoreOpsPerSec
            $sr = [double]$pt.stretchRatio
            $isStretched = ($sr -gt 0 -and $sr -lt $minRatio)
            $isRegressed = ($bestScore -gt 0 -and (($bestScore - $sc) / $bestScore * 100.0) -gt $dropPct)

            if ($isStretched -or $isRegressed) {
                Write-RunEvent -Config $cfg -Phase 'Phase3_ClockStretchMap' -EventType 'CLOCK_STRETCH_DETECTED' -Level 'WARN' `
                    -Message "Core $k clock stretching / throughput drop detected at CO=$($pt.co) (ratio=$sr, score=$sc vs peak $bestScore). Capping knee at CO=$kneeCo!"
                break
            }
            if ($sc -ge $bestScore) {
                $bestScore = $sc
            }
            $kneeCo = [int]$pt.co
        }

        $cs['perfKnee'] = $kneeCo
        $cs['perfCurveDone'] = $true
        # Starting point for Phase 4 Deep Gauntlet is the safer (higher/less-negative) of roughLimit & perfKnee
        $cs['deepCandidate'] = [Math]::Max([int]$cs.roughLimit, $kneeCo)
        Save-State -State $State

        Write-RunEvent -Config $cfg -Phase 'Phase3_ClockStretchMap' -EventType 'CORE_KNEE' -Level 'SUCCESS' `
            -Message "Core $k perfKnee=$($cs.perfKnee), roughLimit=$($cs.roughLimit) -> Phase 4 start=$($cs.deepCandidate)"
        Export-FinalArtifacts -Config $cfg -State $State | Out-Null
    }

    $State['currentPhase'] = 'Phase4_DeepIsolated'
    Save-State -State $State
}

function Invoke-Phase4DeepIsolated {
    param([Parameter(Mandatory)][hashtable]$State)
    Write-RunEvent -Config $cfg -Phase 'Phase4_DeepIsolated' -EventType 'PHASE_START' `
        -Message "Phase 4: Deep isolated per-core 5-stage stability gauntlet (1-unit precision)."

    Apply-ActivePboEnvelope -State $State
    $physCores = [int]$State.hardware.physicalCores
    $tpc = [int]$State.hardware.threadsPerCore

    if ($Simulate -and $SimInjectPhase4CeilingFail) {
        (Get-SmuSimulationState).TrueCrashLimits[0] = ([int]$State.hardware.coMax + 5)
    }

    $stages = @(
        @{ Name = 'yCruncher-Kagari-AVX2';   Kind = 'YC'; Bin = 'Kagari'; Tests = @('BKT', 'BBP', 'N63', 'VT3'); Sec = [int]$cfg.Profile.deepYcruncherKagariSec },
        @{ Name = 'yCruncher-Kizuna-AVX512'; Kind = 'YC'; Bin = 'Kizuna'; Tests = @('BKT', 'SFTv4', 'SNT', 'SVT', 'VT3'); Sec = [int]$cfg.Profile.deepYcruncherKizunaSec },
        @{ Name = 'Prime95-SSE-Huge';        Kind = 'P95'; Preset = 'SSE_Huge'; Sec = [int]$cfg.Profile.deepPrime95SseSec },
        @{ Name = 'Prime95-AVX2-Small';      Kind = 'P95'; Preset = 'AVX2_Small'; Sec = [int]$cfg.Profile.deepPrime95Avx2Sec },
        @{ Name = 'Transient-CState-Pulse';  Kind = 'Pulse'; Sec = [int]$cfg.Profile.deepPulseSec }
    )

    for ($k = 0; $k -lt $physCores; $k++) {
        $cs = $State.cores["$k"]
        if ($cs.deepDone) { continue }
        if ($null -eq $cs.deepCandidate) {
            $cs['deepCandidate'] = [Math]::Max([int]($cs.roughLimit ?? 0), [int]($cs.perfKnee ?? 0))
        }

        while (-not $cs.deepDone) {
            $cand = [int]$cs.deepCandidate
            $stageIdx = [int]$cs.deepStageIdx
            if ($stageIdx -ge $stages.Count) {
                $cs['deepIsolatedLimit'] = $cand
                $cs['combinedCandidate'] = $cand
                $cs['deepDone'] = $true
                Save-State -State $State
                Write-RunEvent -Config $cfg -Phase 'Phase4_DeepIsolated' -EventType 'CORE_VERIFIED' -Level 'SUCCESS' `
                    -Message "Core $k PASSED full 5-stage deep isolated gauntlet at CO=$cand!"
                Export-FinalArtifacts -Config $cfg -State $State | Out-Null
                break
            }

            $st = $stages[$stageIdx]
            $coStr = "isolated:${k}:${cand}"
            Write-RunEvent -Config $cfg -Phase 'Phase4_DeepIsolated' -EventType 'GAUNTLET_STAGE' `
                -Message "Core $k CO=$cand — Stage $($stageIdx + 1)/$($stages.Count): $($st.Name) ($($st.Sec)s)..."

            Begin-GuardedTest -State $State -Phase 'Phase4_DeepIsolated' -TestName "Deep-Core$k-CO$cand-$($st.Name)" `
                -TargetCore $k -CandidateOffset $cand
            Set-SmuCoIsolate -Config $cfg -Core $k -Offset $cand | Out-Null

            $res = switch ($st.Kind) {
                'YC'    { Invoke-YCruncherStress -Config $cfg -TargetCores @($k) -DurationSec $st.Sec -BinaryProfile $st.Bin -Tests $st.Tests -MemoryMB 512 -ThreadsPerCore $tpc -PhysicalCores $physCores -Phase 'Phase4_DeepIsolated' -CoMapStr $coStr }
                'P95'   { Invoke-Prime95Stress -Config $cfg -TargetCores @($k) -DurationSec $st.Sec -Preset $st.Preset -ThreadsPerCore $tpc -PhysicalCores $physCores -Phase 'Phase4_DeepIsolated' -CoMapStr $coStr }
                'Pulse' { Invoke-PulseStress -Config $cfg -TargetCore $k -DurationSec $st.Sec -ThreadsPerCore $tpc -PhysicalCores $physCores -Phase 'Phase4_DeepIsolated' -CoMapStr $coStr }
            }

            Reset-SmuCo -Config $cfg | Out-Null
            End-GuardedTest -State $State

            if ($res.Passed) {
                $cs['deepStageIdx'] = $stageIdx + 1
                $cs['consecutiveCrashes'] = 0
                Write-RunEvent -Config $cfg -Phase 'Phase4_DeepIsolated' -EventType 'STAGE_PASS' -Level 'SUCCESS' `
                    -Message "Core $k CO=$cand PASSED $($st.Name) (peak=$($res.PeakTempC)C, eff=$($res.AvgEffectiveMhz)MHz)."
                Save-State -State $State
            }
            else {
                Record-FailureAndBackoff -State $State -Phase 'Phase4_DeepIsolated' `
                    -Reason $res.Reason -ErrorType $res.Status -TargetCore $k -CandidateOffset $cand `
                    -AttributedCore $res.OffendingCore
            }
        }
    }

    $State['currentPhase'] = 'Phase5_CombinedValidation'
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

function Invoke-Phase5CombinedValidation {
    param([Parameter(Mandatory)][hashtable]$State)
    Write-RunEvent -Config $cfg -Phase 'Phase5_CombinedValidation' -EventType 'PHASE_START' `
        -Message "Phase 5: Validating ALL cores combined simultaneously (shared rail vDroop, partial-load, & rotation)."

    Apply-ActivePboEnvelope -State $State
    $physCores = [int]$State.hardware.physicalCores
    $tpc = [int]$State.hardware.threadsPerCore
    $allCores = @(0..($physCores - 1))

    # Ensure combinedCandidate initialized
    for ($i = 0; $i -lt $physCores; $i++) {
        if ($null -eq $State.cores["$i"].combinedCandidate) {
            $State.cores["$i"]['combinedCandidate'] = [int]($State.cores["$i"].deepIsolatedLimit ?? 0)
        }
    }

    while (-not $State.combined.done) {
        $map = Get-CombinedOffsetMap -State $State
        $coStr = Format-CoMapString -Map $map
        $stage = [int]$State.combined.stageIdx

        if ($stage -eq 0) {
            Write-RunEvent -Config $cfg -Phase 'Phase5_CombinedValidation' -EventType 'COMBINED_STAGE' `
                -Message "Stage 1/4: All-Core y-cruncher Kizuna [$coStr] ($($cfg.Profile.combinedAllCoreYcruncherSec)s)..."
            Begin-GuardedTest -State $State -Phase 'Phase5_CombinedValidation' -TestName 'Combined-AllCore-yCruncher' -OffsetMap $map
            Set-SmuCoMap -Config $cfg -OffsetMap $map | Out-Null
            $res = Invoke-YCruncherStress -Config $cfg -TargetCores $allCores `
                -DurationSec ([int]$cfg.Profile.combinedAllCoreYcruncherSec) `
                -BinaryProfile Kizuna -Tests @('BKT', 'N63', 'VT3', 'SNT') -MemoryMB 1536 `
                -ThreadsPerCore $tpc -PhysicalCores $physCores -Phase 'Phase5_CombinedValidation' `
                -CoMapStr $coStr -IsCombined $true
            Reset-SmuCo -Config $cfg | Out-Null
            End-GuardedTest -State $State
        }
        elseif ($stage -eq 1) {
            Write-RunEvent -Config $cfg -Phase 'Phase5_CombinedValidation' -EventType 'COMBINED_STAGE' `
                -Message "Stage 2/4: All-Core Prime95 Blend [$coStr] ($($cfg.Profile.combinedAllCorePrime95Sec)s)..."
            Begin-GuardedTest -State $State -Phase 'Phase5_CombinedValidation' -TestName 'Combined-AllCore-Prime95' -OffsetMap $map
            Set-SmuCoMap -Config $cfg -OffsetMap $map | Out-Null
            $res = Invoke-Prime95Stress -Config $cfg -TargetCores $allCores `
                -DurationSec ([int]$cfg.Profile.combinedAllCorePrime95Sec) `
                -Preset Blend_AllCore -ThreadsPerCore $tpc -PhysicalCores $physCores `
                -Phase 'Phase5_CombinedValidation' -CoMapStr $coStr -IsCombined $true
            Reset-SmuCo -Config $cfg | Out-Null
            End-GuardedTest -State $State
        }
        elseif ($stage -eq 2) {
            # Partial-load V/F mid-curve sweeps: 2 cores (4T), 3 cores (6T), 4 cores (8T)
            $subsets = @(
                @(0, 1),
                @(0, 2, 4),
                @(1, 3, 5),
                @(0, 1, 2, 3)
            ) | ForEach-Object { ,@($_ | Where-Object { $_ -lt $physCores }) }

            $res = [PSCustomObject]@{ Passed = $true; Status = 'PASS'; Reason = ''; OffendingCore = -1 }
            foreach ($sub in $subsets) {
                if ($sub.Count -eq 0) { continue }
                Write-RunEvent -Config $cfg -Phase 'Phase5_CombinedValidation' -EventType 'COMBINED_PARTIAL' `
                    -Message "Stage 3/4: Partial-load ($($sub.Count) cores: $($sub -join ',')) y-cruncher Kagari [$coStr]..."
                Begin-GuardedTest -State $State -Phase 'Phase5_CombinedValidation' -TestName "Combined-Partial-$($sub -join '_')" -OffsetMap $map
                Set-SmuCoMap -Config $cfg -OffsetMap $map | Out-Null
                $res = Invoke-YCruncherStress -Config $cfg -TargetCores $sub `
                    -DurationSec ([int]$cfg.Profile.combinedPartialLoadSecEach) `
                    -BinaryProfile Kagari -Tests @('BKT', 'BBP', 'VT3') -MemoryMB 768 `
                    -ThreadsPerCore $tpc -PhysicalCores $physCores -Phase 'Phase5_CombinedValidation' `
                    -CoMapStr $coStr -IsCombined $true
                Reset-SmuCo -Config $cfg | Out-Null
                End-GuardedTest -State $State
                if (-not $res.Passed) { break }
            }
        }
        elseif ($stage -eq 3) {
            # Per-core rotation WITH all 6 COs active simultaneously!
            $res = [PSCustomObject]@{ Passed = $true; Status = 'PASS'; Reason = ''; OffendingCore = -1 }
            $startCore = [int]$State.combined.rotateCoreIdx
            for ($k = $startCore; $k -lt $physCores; $k++) {
                Write-RunEvent -Config $cfg -Phase 'Phase5_CombinedValidation' -EventType 'COMBINED_ROTATE' `
                    -Message "Stage 4/4: Combined rotation on Core $k (all COs active: $coStr)..."
                Begin-GuardedTest -State $State -Phase 'Phase5_CombinedValidation' -TestName "Combined-Rotate-Core$k" `
                    -TargetCore $k -CandidateOffset $map["$k"] -OffsetMap $map
                Set-SmuCoMap -Config $cfg -OffsetMap $map | Out-Null
                $res = Invoke-Prime95Stress -Config $cfg -TargetCores @($k) `
                    -DurationSec ([int]$cfg.Profile.combinedPerCoreCycleSec) `
                    -Preset SSE_Huge -ThreadsPerCore $tpc -PhysicalCores $physCores `
                    -Phase 'Phase5_CombinedValidation' -CoMapStr $coStr -IsCombined $true
                Reset-SmuCo -Config $cfg | Out-Null
                End-GuardedTest -State $State
                if (-not $res.Passed) {
                    if ($res.OffendingCore -lt 0) { $res.OffendingCore = $k }
                    break
                }
                $State.combined['rotateCoreIdx'] = $k + 1
                Save-State -State $State
            }
        }
        else {
            # All 4 combined stages passed! Lock combinedLimit and compute Enthusiast (+buffer) finalRecommendedCo
            $buf = [int]$cfg.Safety.safetyBufferCo
            $coMax = [int]$State.hardware.coMax
            for ($i = 0; $i -lt $physCores; $i++) {
                $cs = $State.cores["$i"]
                $cs['combinedLimit'] = [int]$cs.combinedCandidate
                $cs['finalRecommendedCo'] = [Math]::Min($coMax, [int]$cs.combinedLimit + $buf)
            }
            $State.combined['done'] = $true
            Save-State -State $State
            Write-RunEvent -Config $cfg -Phase 'Phase5_CombinedValidation' -EventType 'PHASE_DONE' -Level 'SUCCESS' `
                -Message "Phase 5 PASSED! Combined verified limits locked; applying +$buf safety buffer for Phase 6 long soak."
            Export-FinalArtifacts -Config $cfg -State $State | Out-Null
            break
        }

        if ($res.Passed) {
            $State.combined['stageIdx'] = $stage + 1
            Save-State -State $State
        }
        else {
            $attr = if ($res.OffendingCore -ge 0) { $res.OffendingCore } else { -1 }
            $candOff = if ($attr -ge 0) { $map["$attr"] } else { $null }
            Record-FailureAndBackoff -State $State -Phase 'Phase5_CombinedValidation' `
                -Reason $res.Reason -ErrorType $res.Status -TargetCore $(if ($attr -ge 0) { $attr } else { $null }) `
                -CandidateOffset $candOff -AttributedCore $attr
        }
    }

    $State['currentPhase'] = 'Phase6_LongSoak'
    Save-State -State $State
}

function Invoke-Phase6LongSoak {
    param([Parameter(Mandatory)][hashtable]$State)
    $targetSec = [double]$cfg.Profile.soakTotalHours * 3600.0
    Write-RunEvent -Config $cfg -Phase 'Phase6_LongSoak' -EventType 'PHASE_START' `
        -Message "Phase 6: Multi-day stability soak ($([Math]::Round($cfg.Profile.soakTotalHours,1))h target — C-state pulse + rotating core + thermal cycling)."

    Apply-ActivePboEnvelope -State $State
    $physCores = [int]$State.hardware.physicalCores
    $tpc = [int]$State.hardware.threadsPerCore
    $allCores = @(0..($physCores - 1))

    # Safety cap for simulation speed (still runs full soak cycle logic!)
    $simLoops = 0

    while ([double]$State.soak.cleanSecondsElapsed -lt $targetSec) {
        $map = Get-CombinedOffsetMap -State $State -UseFinal
        $coStr = Format-CoMapString -Map $map
        $cyc = [int]$State.soak.cycleIdx
        $blockType = $cyc % 3

        $blockNominalSec = 0
        $res = $null

        if ($blockType -eq 0) {
            # Block A: Low-load / idle C-state boost-drop pulse across all cores
            $blockNominalSec = [int]$cfg.Profile.soakPulseBlockSec
            Write-RunEvent -Config $cfg -Phase 'Phase6_LongSoak' -EventType 'SOAK_PULSE' `
                -Message "Soak Cycle $cyc (A: C-State/Idle Pulse, ${blockNominalSec}s) [$coStr]..."
            Begin-GuardedTest -State $State -Phase 'Phase6_LongSoak' -TestName "Soak-Pulse-Cyc$cyc" -OffsetMap $map
            Set-SmuCoMap -Config $cfg -OffsetMap $map | Out-Null
            $res = Invoke-PulseStress -Config $cfg -TargetCore -1 -DurationSec $blockNominalSec `
                -ThreadsPerCore $tpc -PhysicalCores $physCores -Phase 'Phase6_LongSoak' `
                -CoMapStr $coStr -IsCombined $true
            Reset-SmuCo -Config $cfg | Out-Null
            End-GuardedTest -State $State
        }
        elseif ($blockType -eq 1) {
            # Block B: Rotating single-core Prime95 SSE_Huge (picks core round-robin)
            $rotCore = [int]([Math]::Floor($cyc / 3) % $physCores)
            $blockNominalSec = [int]$cfg.Profile.soakRotateCoreSec
            Write-RunEvent -Config $cfg -Phase 'Phase6_LongSoak' -EventType 'SOAK_ROTATE' `
                -Message "Soak Cycle $cyc (B: Rotating Core $rotCore Prime95 SSE, ${blockNominalSec}s) [$coStr]..."
            Begin-GuardedTest -State $State -Phase 'Phase6_LongSoak' -TestName "Soak-Rotate-Core$rotCore-Cyc$cyc" `
                -TargetCore $rotCore -CandidateOffset $map["$rotCore"] -OffsetMap $map
            Set-SmuCoMap -Config $cfg -OffsetMap $map | Out-Null
            $res = Invoke-Prime95Stress -Config $cfg -TargetCores @($rotCore) -DurationSec $blockNominalSec `
                -Preset SSE_Huge -ThreadsPerCore $tpc -PhysicalCores $physCores `
                -Phase 'Phase6_LongSoak' -CoMapStr $coStr -IsCombined $true
            Reset-SmuCo -Config $cfg | Out-Null
            End-GuardedTest -State $State
            if (-not $res.Passed -and $res.OffendingCore -lt 0) { $res.OffendingCore = $rotCore }
        }
        else {
            # Block C: Thermal cycling (Hot all-core y-cruncher -> Cold idle cool-down)
            $hotSec = [int]$cfg.Profile.soakThermalCycleHotSec
            $idleSec = [int]$cfg.Profile.soakThermalCycleIdleSec
            $blockNominalSec = $hotSec + $idleSec
            Write-RunEvent -Config $cfg -Phase 'Phase6_LongSoak' -EventType 'SOAK_THERMAL_CYCLE' `
                -Message "Soak Cycle $cyc (C: Thermal Cycle ${hotSec}s hot + ${idleSec}s cool-down) [$coStr]..."
            Begin-GuardedTest -State $State -Phase 'Phase6_LongSoak' -TestName "Soak-ThermalCycle-Cyc$cyc" -OffsetMap $map
            Set-SmuCoMap -Config $cfg -OffsetMap $map | Out-Null
            $res = Invoke-YCruncherStress -Config $cfg -TargetCores $allCores -DurationSec $hotSec `
                -BinaryProfile Kizuna -Tests @('BKT', 'N63', 'VT3') -MemoryMB 1536 `
                -ThreadsPerCore $tpc -PhysicalCores $physCores -Phase 'Phase6_LongSoak' `
                -CoMapStr $coStr -IsCombined $true
            if ($res.Passed -and (-not $Simulate)) {
                # True cold idle with full undervolt still active! Watch WHEA during idle!
                $idleStart = [DateTime]::UtcNow
                Start-Sleep -Seconds $idleSec
                $idleWhea = @(Get-WheaEventsSince -SinceUtc $idleStart -ThreadsPerCore $tpc -PhysicalCores $physCores | Where-Object { $null -ne $_ })
                if ($idleWhea.Count -gt 0) {
                    $res.Passed = $false
                    $res.Status = 'WHEA_ERROR'
                    $res.OffendingCore = $idleWhea[0].LogicalCore
                    $res.Reason = "Idle cool-down WHEA Event ID $($idleWhea[0].EventId) on Core $($idleWhea[0].LogicalCore)"
                }
            }
            Reset-SmuCo -Config $cfg | Out-Null
            End-GuardedTest -State $State
        }

        if ($res.Passed) {
            $credited = if ($Simulate) { [double]$blockNominalSec } else { [double]$blockNominalSec }
            $State.soak['cleanSecondsElapsed'] = [double]$State.soak.cleanSecondsElapsed + $credited
            $State.soak['cycleIdx'] = $cyc + 1
            Save-State -State $State
            Export-FinalArtifacts -Config $cfg -State $State | Out-Null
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
    Save-State -State $State
    Write-RunEvent -Config $cfg -Phase 'Phase6_LongSoak' -EventType 'PHASE_DONE' -Level 'SUCCESS' `
        -Message "Phase 6 Soak COMPLETE ($([Math]::Round($State.soak.cleanSecondsElapsed / 3600.0, 2))h clean)!"
}

function Invoke-Phase7FinalReport {
    param([Parameter(Mandatory)][hashtable]$State)
    Write-RunEvent -Config $cfg -Phase 'Phase7_FinalBenchmarkAndReport' -EventType 'PHASE_START' `
        -Message "Phase 7: Running final performance verification benchmarks & generating final report."

    Apply-ActivePboEnvelope -State $State
    $finalMap = Get-CombinedOffsetMap -State $State -UseFinal
    Set-SmuCoMap -Config $cfg -OffsetMap $finalMap | Out-Null

    $State['finalBench'] = Invoke-BenchmarkSuite -State $State `
        -CbRepeats ([int]$cfg.Profile.finalCinebenchRepeats) `
        -MicroBenchSec ([int]$cfg.Profile.baselineMicroBenchSec) `
        -Label "Final Optimized ($(Format-CoMapString -Map $finalMap))"

    $State['status'] = 'COMPLETED'
    $State['completedUtc'] = [DateTime]::UtcNow.ToString('O')
    Save-State -State $State

    $artifacts = Export-FinalArtifacts -Config $cfg -State $State

    # Cleanly disable startup Scheduled Task if it exists (non-fatal)
    if (-not $Simulate) {
        try {
            $task = Get-ScheduledTask -TaskName 'UndervoltFinder-Resume' -ErrorAction SilentlyContinue
            if ($task) {
                Disable-ScheduledTask -TaskName 'UndervoltFinder-Resume' -ErrorAction SilentlyContinue | Out-Null
                Write-RunEvent -Config $cfg -Phase 'Phase7_FinalBenchmarkAndReport' -EventType 'TASK_DISABLED' `
                    -Message "Disabled startup resume Scheduled Task 'UndervoltFinder-Resume'."
            }
        } catch {}
    }

    Write-RunEvent -Config $cfg -Phase 'Phase7_FinalBenchmarkAndReport' -EventType 'COMPLETED' -Level 'SUCCESS' `
        -Message "ALL 7 PHASES COMPLETE! Final Report: $($artifacts.MarkdownReport) | Dashboard: $($artifacts.HtmlDashboard)"
}

# ==============================================================================
# MAIN ENTRYPOINT
# ==============================================================================

Wait-BootGraceCountdown

try {
    Enable-UnattendedSleepGuard

    $stateFile = $cfg.Paths.StateFile
    if ($Fresh -and (Test-Path $stateFile)) {
        $archive = "$stateFile.bak.$([DateTime]::UtcNow.ToString('yyyyMMdd-HHmmss'))"
        Move-Item -Path $stateFile -Destination $archive -Force
        Write-RunEvent -Config $cfg -EventType 'STATE_ARCHIVED' -Message "Archived previous state to $archive"
    }

    $loadedExisting = Test-Path $stateFile
    [hashtable]$state = if ($loadedExisting) {
        $tmpState = (Get-Content -Path $stateFile -Raw | ConvertFrom-Json -AsHashtable)
        if ($tmpState.status -like 'ABORTED*') {
            $abortedArchive = "$stateFile.aborted.$([DateTime]::UtcNow.ToString('yyyyMMdd-HHmmss'))"
            Move-Item -Path $stateFile -Destination $abortedArchive -Force
            Write-RunEvent -Config $cfg -EventType 'STATE_ARCHIVED' -Level 'WARN' `
                -Message "Archived previous aborted state ($($tmpState.status)) to $abortedArchive; starting fresh run."
            $hwInfo = Get-SmuInfoWithRetry
            $init = New-InitialState -HwInfo $hwInfo
            Save-State -State $init
            Write-RunEvent -Config $cfg -EventType 'STATE_CREATED' -Level 'SUCCESS' `
                -Message "Initialized new run for $($hwInfo.cpu.name) ($($hwInfo.topology.physicalCores)C/$($hwInfo.topology.logicalThreads)T, Profile=$($cfg.ProfileName))"
            $init
        }
        else {
            Write-RunEvent -Config $cfg -EventType 'STATE_LOADED' -Message "Loaded existing state from $stateFile"
            $tmpState
        }
    } else {
        $hwInfo = Get-SmuInfoWithRetry
        $init = New-InitialState -HwInfo $hwInfo
        Save-State -State $init
        Write-RunEvent -Config $cfg -EventType 'STATE_CREATED' -Level 'SUCCESS' `
            -Message "Initialized new run for $($hwInfo.cpu.name) ($($hwInfo.topology.physicalCores)C/$($hwInfo.topology.logicalThreads)T, Profile=$($cfg.ProfileName))"
        $init
    }

    if ($state.status -eq 'COMPLETED') {
        Write-RunEvent -Config $cfg -EventType 'ALREADY_COMPLETED' -Level 'SUCCESS' `
            -Message "This run is already COMPLETED. Pass -Fresh to start a new run, or open reports/FINAL_REPORT.md."
        Export-FinalArtifacts -Config $cfg -State $state | Out-Null
        exit 0
    }

    # Ensure crash-resume Scheduled Task is armed for current user & folder, and verify AutoLogon + BIOS state
    Ensure-ResumeScheduledTask
    Invoke-LivePreFlightChecks -State $state

    # Check for & recover from any crash/reboot that interrupted the previous test!
    Resolve-InterruptedTest -State $state

    # Run phase state machine until COMPLETED
    while ($state.status -ne 'COMPLETED') {
        Enable-UnattendedSleepGuard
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
    Write-RunEvent -Config $cfg -EventType 'FATAL_ERROR' -Level 'ERROR' `
        -Message "Unhandled exception in Start-OverclockFinder.ps1: $($_.Exception.Message)"
    throw
}
finally {
    Disable-UnattendedSleepGuard
}

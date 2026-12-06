#Requires -Version 7.0
<#
.SYNOPSIS
    Automated verification suite for undervolt-finder (no Administrator privileges required).
    Validates PowerShell syntax, SmuCtl CLI, watchdog math, full 7-phase simulated optimization,
    two-process crash-reboot recovery, clock-stretching knee capping, and HTML/Markdown report generation.
#>
[CmdletBinding()]
param(
    [switch]$SkipLiveBench
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
. (Join-Path $repoRoot 'scripts\lib\Config.ps1')
. (Join-Path $repoRoot 'scripts\lib\SmuBridge.ps1')
. (Join-Path $repoRoot 'scripts\lib\Watchdog.ps1')
. (Join-Path $repoRoot 'scripts\lib\StressRunners.ps1')
. (Join-Path $repoRoot 'scripts\lib\ReportGenerator.ps1')

$script:Passed = 0
$script:Failed = 0

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if ($Condition) {
        $script:Passed++
        Write-Host "  [PASS] $Message" -ForegroundColor Green
    }
    else {
        $script:Failed++
        Write-Host "  [FAIL] $Message" -ForegroundColor Red
    }
}

Write-Host "=== 1. PowerShell AST Syntax Validation ===" -ForegroundColor Cyan
$psFiles = Get-ChildItem -Path (Join-Path $repoRoot 'scripts'), (Join-Path $repoRoot 'tests') -Filter '*.ps1' -Recurse
foreach ($f in $psFiles) {
    $tokens = $null
    $errs = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$tokens, [ref]$errs)
    Assert-True ($errs.Count -eq 0) "Valid PowerShell syntax: $($f.Name)"
}

Write-Host "`n=== 2. Config, Affinity & Watchdog Unit Tests ===" -ForegroundColor Cyan
$cfg = Get-UndervoltConfig -ProfileName Quick
Assert-True ($cfg.Safety.safetyBufferCo -eq 1) "Enthusiast safetyBufferCo == 1"
Assert-True ($cfg.Safety.maxTempC -eq 92.0) "Enthusiast maxTempC == 92.0C"
Assert-True ($cfg.Safety.coMin -eq -40) "Safe enthusiast coMin == -40"
Assert-True ($cfg.Safety.binarySearchInitialProbe -eq -15) "Conservative binarySearchInitialProbe == -15"
Assert-True ($cfg.Safety.binarySearchMaxStep -eq 10) "Gradual binarySearchMaxStep == 10"
Assert-True ((Get-AffinityMaskForCores -Cores @(0) -ThreadsPerCore 2 -UseSmt $true) -eq 3) "Core 0 SMT affinity == 0x3"
Assert-True ((Get-AffinityMaskForCores -Cores @(1) -ThreadsPerCore 2 -UseSmt $true) -eq 12) "Core 1 SMT affinity == 0xC"
Assert-True ((Get-AffinityMaskForCores -Cores @(5) -ThreadsPerCore 2 -UseSmt $true) -eq 3072) "Core 5 SMT affinity == 0xC00"
Assert-True ((Get-AffinityMaskForCores -Cores @(2) -ThreadsPerCore 2 -UseSmt $false) -eq 16) "Core 2 1T affinity == 0x10"
Assert-True ((Convert-ApicIdToLogicalCore -ApicId 0 -ThreadsPerCore 2 -PhysicalCores 6) -eq 0) "APIC 0 -> Core 0"
Assert-True ((Convert-ApicIdToLogicalCore -ApicId 11 -ThreadsPerCore 2 -PhysicalCores 6) -eq 5) "APIC 11 -> Core 5"

# Verify y-cruncher error pattern catches real-world BBP Checksum Mismatch / AlgorithmFailedException logs
$ycErrSample = "Exception Encountered: AlgorithmFailedException`nChecksum Mismatch`nError(s) encountered on logical core 1.`nStressTestFailedException"
$ycRunnerSrc = Get-Content -Path (Join-Path $repoRoot 'scripts\lib\StressRunners.ps1') -Raw
$ycPatternMatch = [regex]::Match($ycRunnerSrc, "\`$errorPatterns\s*=\s*'([^']+)'")
Assert-True ($ycPatternMatch.Success -and ($ycErrSample -match $ycPatternMatch.Groups[1].Value)) "y-cruncher error regex catches AlgorithmFailedException / Checksum Mismatch"

# StrictMode regression check: Get-Prop safely handles missing/null JSON properties (e.g. omitted stretchRatio)
$sparseObj = ('{"logicalCore":0,"reportedClockMhz":4200}' | ConvertFrom-Json)
Assert-True ((Get-Prop $sparseObj 'stretchRatio' 1.0) -eq 1.0) "Get-Prop handles omitted stretchRatio safely under StrictMode"
Assert-True ((Get-Prop $sparseObj 'reportedClockMhz' 0.0) -eq 4200) "Get-Prop reads present JSON property accurately"

$tmpAtomic = Join-Path ([System.IO.Path]::GetTempPath()) "uf_test_atomic_$PID.json"
Save-JsonAtomic -Path $tmpAtomic -Data @{ hello = 'world'; n = 42 }
$loadedAtomic = Get-Content -Path $tmpAtomic -Raw | ConvertFrom-Json
Assert-True ($loadedAtomic.hello -eq 'world' -and $loadedAtomic.n -eq 42) "Save-JsonAtomic roundtrip succeeds"
Remove-Item $tmpAtomic -Force -ErrorAction SilentlyContinue

Write-Host "`n=== 3. SmuCtl CLI Binary Tests ===" -ForegroundColor Cyan
Assert-True (Test-Path $cfg.Paths.SmuCtlExe) "SmuCtl.exe exists at $($cfg.Paths.SmuCtlExe)"

$helpOut = & $cfg.Paths.SmuCtlExe --help 2>&1 | Out-String
Assert-True ($LASTEXITCODE -eq 0 -and $helpOut -match 'isolate-co') "SmuCtl --help exits 0 and lists commands"

$benchJson = (& $cfg.Paths.SmuCtlExe bench --core 0 --duration-sec 2 2>&1 | Out-String) | ConvertFrom-Json
Assert-True ($LASTEXITCODE -eq 0 -and $benchJson.ok -and $benchJson.checksumValid -and $benchJson.scoreOpsPerSec -gt 50) "SmuCtl bench passes with valid checksum ($($benchJson.scoreOpsPerSec) ops/s)"

$pulseJson = (& $cfg.Paths.SmuCtlExe pulse --core 0 --duration-sec 5 2>&1 | Out-String) | ConvertFrom-Json
Assert-True ($LASTEXITCODE -eq 0 -and $pulseJson.ok -and $pulseJson.burstsCompleted -ge 5 -and $pulseJson.errorCount -eq 0) "SmuCtl pulse completes $($pulseJson.burstsCompleted) transient bursts cleanly"

Write-Host "`n=== 4. End-to-End 7-Phase Simulated Run + Two-Process Crash-Reboot Recovery (Isolated) ===" -ForegroundColor Cyan
$simRuntimeDir = Join-Path ([System.IO.Path]::GetTempPath()) "undervolt-finder-test-$PID"
if (Test-Path $simRuntimeDir) { Remove-Item $simRuntimeDir -Recurse -Force -ErrorAction SilentlyContinue }
$simStateFile = Join-Path $simRuntimeDir 'state\state.json'
$simEventsLog = Join-Path $simRuntimeDir 'logs\events.jsonl'
$simReportsDir = Join-Path $simRuntimeDir 'reports'
$orch = Join-Path $repoRoot 'scripts\Start-OverclockFinder.ps1'

# Snapshot live repo events.jsonl before E2E tests to assert zero pollution!
$repoEventsPath = $cfg.Paths.EventsLog
$repoEventsExistedBefore = Test-Path $repoEventsPath
$repoEventsLenBefore = if ($repoEventsExistedBefore) { (Get-Item $repoEventsPath).Length } else { -1 }

try {
    # Process 1: Start fresh, inject simulated hard reboot right inside Phase 4 Deep Gauntlet!
    & pwsh -NoProfile -ExecutionPolicy Bypass -File $orch -Profile Quick -Fresh -Simulate `
        -SimInjectRebootPhase 'Phase4_DeepIsolated' -RuntimeRootOverride $simRuntimeDir | Out-Null
    $p1Exit = $LASTEXITCODE
    Assert-True ($p1Exit -eq 99) "Process 1 exited with simulated hard-reboot code 99 (actual=$p1Exit)"

    $midState = Get-Content -Path $simStateFile -Raw | ConvertFrom-Json -AsHashtable
    Assert-True ($null -ne $midState.activeTest -and $midState.activeTest.simulatedReboot -eq $true) "Crash state atomically persisted activeTest before reboot"

    # Process 2: Simulate Windows startup resume -> should recover crash, back off, and finish all 7 phases!
    & pwsh -NoProfile -ExecutionPolicy Bypass -File $orch -Profile Quick -Simulate `
        -RuntimeRootOverride $simRuntimeDir | Out-Null
    $p2Exit = $LASTEXITCODE
    Assert-True ($p2Exit -eq 0) "Process 2 resumed cleanly after simulated crash and exited 0 (actual=$p2Exit)"

    $finalState = Get-Content -Path $simStateFile -Raw | ConvertFrom-Json -AsHashtable
    Assert-True ($finalState.status -eq 'COMPLETED') "State machine reached status == COMPLETED"
    Assert-True ($finalState.currentPhase -eq 'Phase7_FinalBenchmarkAndReport') "Final phase == Phase7_FinalBenchmarkAndReport"
    Assert-True (@($finalState.crashHistory).Count -ge 1) "Crash forensics recorded recovered hard reboot(s) (count=$(@($finalState.crashHistory).Count))"
    Assert-True ($null -ne $finalState.pboEnvelope -and $finalState.pboEnvelope.ppt -gt 0) "Phase 1 selected optimal PBO envelope ($($finalState.pboEnvelope.selectedName))"

    # Verify gradual binary search stepping on Core 2 (first probe -15, no downward jump > 10)
    $core2Probes = @(Get-Content -Path $simEventsLog | ForEach-Object { $_ | ConvertFrom-Json } |
        Where-Object { $_.phase -eq 'Phase2_BinarySearch' -and $_.eventType -eq 'PROBE' -and $_.message -match '^Core 2 isolated probe at CO=(-?\d+)' } |
        ForEach-Object { [int]$Matches[1] })
    $gradualOk = ($core2Probes.Count -ge 2 -and $core2Probes[0] -eq -15)
    for ($pi = 1; $pi -lt $core2Probes.Count; $pi++) {
        $drop = $core2Probes[$pi - 1] - $core2Probes[$pi]
        if ($drop -gt 10) { $gradualOk = $false }
    }
    Assert-True $gradualOk "Phase 2 gradual stepping capped downward jumps <= 10 (Core 2 probes: $($core2Probes -join ', '))"

    # Verify clock-stretching knee protection on Core 2 (trueCrash=-38, stretchKnee=-32, combinedPenalty=+2)
    $core2 = $finalState.cores.'2'
    Assert-True ([int]$core2.perfKnee -ge -32) "Core 2 clock-stretch knee capped above stretch cliff (knee=$($core2.perfKnee), trueKnee=-32)"
    Assert-True ([int]$core2.finalRecommendedCo -gt [int]$core2.combinedLimit) "Core 2 finalRecommendedCo ($($core2.finalRecommendedCo)) applies +1 Enthusiast safety buffer over combinedLimit ($($core2.combinedLimit))"

    # Verify benchmark improvement vs baseline
    $cbDelta = [double]$finalState.finalBench.cinebenchMulti.avgScore - [double]$finalState.baseline.cinebenchMulti.avgScore
    Assert-True ($cbDelta -gt 0) "Final Cinebench Multi-Core improved over baseline (+$([Math]::Round($cbDelta,1)) pts)"

    # Verify generated reports exist inside isolated temp dir and contain expected content
    $mdPath = Join-Path $simReportsDir 'FINAL_REPORT.md'
    $htmlPath = Join-Path $simReportsDir 'dashboard.html'
    $applyPath = Join-Path $simReportsDir 'Apply-FinalOverclock.ps1'
    $ccPath = Join-Path $simReportsDir 'CoreCycler-Export.ini'

    Assert-True ((Test-Path $mdPath) -and (Get-Content $mdPath -Raw) -match 'ROG STRIX X870E-E') "Generated isolated reports\FINAL_REPORT.md with ASUS BIOS guide"
    Assert-True ((Test-Path $htmlPath) -and (Get-Content $htmlPath -Raw) -match 'renderCoChart') "Generated isolated offline reports\dashboard.html"
    Assert-True ((Test-Path $applyPath) -and (Get-Content $applyPath -Raw) -match 'set-co --map') "Generated isolated reports\Apply-FinalOverclock.ps1"
    Assert-True ((Test-Path $ccPath) -and (Get-Content $ccPath -Raw) -match 'startValues') "Generated isolated reports\CoreCycler-Export.ini"

    # Verify ZERO pollution of live repo logs\events.jsonl
    $repoEventsExistedAfter = Test-Path $repoEventsPath
    $repoEventsLenAfter = if ($repoEventsExistedAfter) { (Get-Item $repoEventsPath).Length } else { -1 }
    Assert-True ($repoEventsExistedBefore -eq $repoEventsExistedAfter -and $repoEventsLenBefore -eq $repoEventsLenAfter) "Test suite left repo logs\events.jsonl completely untouched (RuntimeRootOverride isolation)"
}
finally {
    Remove-Item $simRuntimeDir -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host "`n=== 4b. Baseline RAM Gate & coMax (+5) Ceiling Infinite-Loop Guard Tests ===" -ForegroundColor Cyan
$simAbortDir1 = Join-Path ([System.IO.Path]::GetTempPath()) "undervolt-finder-abort-ram-$PID"
$simAbortDir2 = Join-Path ([System.IO.Path]::GetTempPath()) "undervolt-finder-abort-ceil-$PID"
try {
    # Test 1: Phase 0 Stock CO=0 RAM/IMC stability gate aborts cleanly with exit code 2
    & pwsh -NoProfile -ExecutionPolicy Bypass -File $orch -Profile Quick -Fresh -Simulate `
        -SimInjectBaselineFail -RuntimeRootOverride $simAbortDir1 | Out-Null
    $a1Exit = $LASTEXITCODE
    Assert-True ($a1Exit -eq 2) "Phase 0 Stock RAM/IMC gate failure exited with code 2 (actual=$a1Exit)"
    $a1State = Get-Content -Path (Join-Path $simAbortDir1 'state\state.json') -Raw | ConvertFrom-Json -AsHashtable
    Assert-True ($a1State.status -eq 'ABORTED_BASELINE_UNSTABLE') "Phase 0 RAM gate set status == ABORTED_BASELINE_UNSTABLE"
    Assert-True ((Get-Content (Join-Path $simAbortDir1 'reports\FINAL_REPORT.md') -Raw) -match 'RUN ABORTED') "FINAL_REPORT.md surfaces baseline instability CAUTION banner"
    Assert-True ((Get-Content (Join-Path $simAbortDir1 'reports\dashboard.html') -Raw) -match 'abortBanner') "dashboard.html includes baseline instability alert banner"

    # Test 2: Phase 4 coMax (+5) ceiling guard stops immediately on first CO=5 failure instead of looping forever
    & pwsh -NoProfile -ExecutionPolicy Bypass -File $orch -Profile Quick -Fresh -Simulate `
        -SimInjectPhase4CeilingFail -RuntimeRootOverride $simAbortDir2 | Out-Null
    $a2Exit = $LASTEXITCODE
    Assert-True ($a2Exit -eq 2) "Phase 4 coMax (+5) ceiling failure exited with code 2 (actual=$a2Exit)"
    $a2State = Get-Content -Path (Join-Path $simAbortDir2 'state\state.json') -Raw | ConvertFrom-Json -AsHashtable
    Assert-True ($a2State.status -eq 'ABORTED_BASELINE_UNSTABLE') "Phase 4 ceiling guard set status == ABORTED_BASELINE_UNSTABLE"
    Assert-True ([int]$a2State.cores.'0'.deepCandidate -eq 5) "Core 0 reached coMax (+5) before aborting (actual=$($a2State.cores.'0'.deepCandidate))"
    $co5Fails = @($a2State.crashHistory | Where-Object { $_.phase -eq 'Phase4_DeepIsolated' -and $_.core -eq 0 -and $_.offset -eq 5 }).Count
    Assert-True ($co5Fails -eq 1) "Core 0 failed at CO=+5 exactly once with zero infinite loop (count=$co5Fails)"
}
finally {
    Remove-Item $simAbortDir1, $simAbortDir2 -Recurse -Force -ErrorAction SilentlyContinue
}

if (-not $SkipLiveBench) {
    Write-Host "`n=== 5. Live Real-Hardware y-cruncher Single-Core Benchmark Check ===" -ForegroundColor Cyan
    $liveYc = Invoke-YCruncherBench -Config $cfg -Digits 25m -SingleCore -Core 0
    Assert-True ($liveYc.Ok -and $liveYc.ComputeTimeSec -gt 0.5) "Live y-cruncher 25m 1T benchmark succeeded ($($liveYc.ComputeTimeSec)s)"
}

Write-Host "`n=========================================================" -ForegroundColor Cyan
Write-Host "  TEST SUMMARY: $($script:Passed) PASSED, $($script:Failed) FAILED" -ForegroundColor $(if ($script:Failed -eq 0) { 'Green' } else { 'Red' })
Write-Host "=========================================================" -ForegroundColor Cyan

if ($script:Failed -gt 0) { exit 1 }
exit 0

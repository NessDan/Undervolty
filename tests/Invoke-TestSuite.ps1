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
Assert-True ((Get-AffinityMaskForCores -Cores @(0) -ThreadsPerCore 2 -UseSmt $true) -eq 3) "Core 0 SMT affinity == 0x3"
Assert-True ((Get-AffinityMaskForCores -Cores @(1) -ThreadsPerCore 2 -UseSmt $true) -eq 12) "Core 1 SMT affinity == 0xC"
Assert-True ((Get-AffinityMaskForCores -Cores @(5) -ThreadsPerCore 2 -UseSmt $true) -eq 3072) "Core 5 SMT affinity == 0xC00"
Assert-True ((Get-AffinityMaskForCores -Cores @(2) -ThreadsPerCore 2 -UseSmt $false) -eq 16) "Core 2 1T affinity == 0x10"
Assert-True ((Convert-ApicIdToLogicalCore -ApicId 0 -ThreadsPerCore 2 -PhysicalCores 6) -eq 0) "APIC 0 -> Core 0"
Assert-True ((Convert-ApicIdToLogicalCore -ApicId 11 -ThreadsPerCore 2 -PhysicalCores 6) -eq 5) "APIC 11 -> Core 5"

# StrictMode regression check: Get-Prop safely handles missing/null JSON properties (e.g. omitted stretchRatio)
$sparseObj = ('{"logicalCore":0,"reportedClockMhz":4200}' | ConvertFrom-Json)
Assert-True ((Get-Prop $sparseObj 'stretchRatio' 1.0) -eq 1.0) "Get-Prop handles omitted stretchRatio safely under StrictMode"
Assert-True ((Get-Prop $sparseObj 'reportedClockMhz' 0.0) -eq 4200) "Get-Prop reads present JSON property accurately"

$tmpAtomic = Join-Path $cfg.Paths.WorkDir 'test_atomic.json'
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

Write-Host "`n=== 4. End-to-End 7-Phase Simulated Run + Two-Process Crash-Reboot Recovery ===" -ForegroundColor Cyan
$simStateFile = Join-Path $cfg.Paths.WorkDir 'sim_e2e_state.json'
Remove-Item $simStateFile -Force -ErrorAction SilentlyContinue
$orch = Join-Path $repoRoot 'scripts\Start-OverclockFinder.ps1'

# Process 1: Start fresh, inject simulated hard reboot right inside Phase 4 Deep Gauntlet!
& pwsh -NoProfile -ExecutionPolicy Bypass -File $orch -Profile Quick -Fresh -Simulate `
    -SimInjectRebootPhase 'Phase4_DeepIsolated' -StatePathOverride $simStateFile | Out-Null
$p1Exit = $LASTEXITCODE
Assert-True ($p1Exit -eq 99) "Process 1 exited with simulated hard-reboot code 99 (actual=$p1Exit)"

$midState = Get-Content -Path $simStateFile -Raw | ConvertFrom-Json -AsHashtable
Assert-True ($null -ne $midState.activeTest -and $midState.activeTest.simulatedReboot -eq $true) "Crash state atomically persisted activeTest before reboot"

# Process 2: Simulate Windows startup resume -> should recover crash, back off, and finish all 7 phases!
& pwsh -NoProfile -ExecutionPolicy Bypass -File $orch -Profile Quick -Simulate `
    -StatePathOverride $simStateFile | Out-Null
$p2Exit = $LASTEXITCODE
Assert-True ($p2Exit -eq 0) "Process 2 resumed cleanly after simulated crash and exited 0 (actual=$p2Exit)"

$finalState = Get-Content -Path $simStateFile -Raw | ConvertFrom-Json -AsHashtable
Assert-True ($finalState.status -eq 'COMPLETED') "State machine reached status == COMPLETED"
Assert-True ($finalState.currentPhase -eq 'Phase7_FinalBenchmarkAndReport') "Final phase == Phase7_FinalBenchmarkAndReport"
Assert-True (@($finalState.crashHistory).Count -ge 1) "Crash forensics recorded recovered hard reboot(s) (count=$(@($finalState.crashHistory).Count))"
Assert-True ($null -ne $finalState.pboEnvelope -and $finalState.pboEnvelope.ppt -gt 0) "Phase 1 selected optimal PBO envelope ($($finalState.pboEnvelope.selectedName))"

# Verify clock-stretching knee protection on Core 2 (trueCrash=-38, stretchKnee=-32, combinedPenalty=+2)
$core2 = $finalState.cores.'2'
Assert-True ([int]$core2.perfKnee -ge -32) "Core 2 clock-stretch knee capped above stretch cliff (knee=$($core2.perfKnee), trueKnee=-32)"
Assert-True ([int]$core2.finalRecommendedCo -gt [int]$core2.combinedLimit) "Core 2 finalRecommendedCo ($($core2.finalRecommendedCo)) applies +1 Enthusiast safety buffer over combinedLimit ($($core2.combinedLimit))"

# Verify benchmark improvement vs baseline
$cbDelta = [double]$finalState.finalBench.cinebenchMulti.avgScore - [double]$finalState.baseline.cinebenchMulti.avgScore
Assert-True ($cbDelta -gt 0) "Final Cinebench Multi-Core improved over baseline (+$([Math]::Round($cbDelta,1)) pts)"

# Verify generated reports exist and contain expected content
$mdPath = Join-Path $cfg.Paths.ReportsDir 'FINAL_REPORT.md'
$htmlPath = Join-Path $cfg.Paths.ReportsDir 'dashboard.html'
$applyPath = Join-Path $cfg.Paths.ReportsDir 'Apply-FinalOverclock.ps1'
$ccPath = Join-Path $cfg.Paths.ReportsDir 'CoreCycler-Export.ini'

Assert-True ((Test-Path $mdPath) -and (Get-Content $mdPath -Raw) -match 'ROG STRIX X870E-E') "Generated reports\FINAL_REPORT.md with ASUS BIOS guide"
Assert-True ((Test-Path $htmlPath) -and (Get-Content $htmlPath -Raw) -match 'renderCoChart') "Generated interactive offline reports\dashboard.html"
Assert-True ((Test-Path $applyPath) -and (Get-Content $applyPath -Raw) -match 'set-co --map') "Generated reports\Apply-FinalOverclock.ps1"
Assert-True ((Test-Path $ccPath) -and (Get-Content $ccPath -Raw) -match 'startValues') "Generated reports\CoreCycler-Export.ini"

# Clean up test scratch files (leave reports intact or clean test state)
Remove-Item $simStateFile -Force -ErrorAction SilentlyContinue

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
